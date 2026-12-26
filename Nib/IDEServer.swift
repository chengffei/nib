import AppKit
import Network
import Security

/// Where the caret or selection is in a document, as Claude Code's editor connection counts it: lines from 0,
/// characters in UTF-16 code units, the end just past the last selected character.
struct EditorSelection: Equatable {
    var startLine: Int
    var startCharacter: Int
    var endLine: Int
    var endCharacter: Int
    var text: String
    var isEmpty: Bool { text.isEmpty }
}

/// Nib as an editor Claude Code connects to (what `/ide` connects to in VS Code and JetBrains), so a `claude` running in
/// a Nib terminal knows which document is shown and what is selected, and can be handed a selection as an @-mention.
///
/// The protocol is not formally specified; this follows the reverse-engineered description in coder/claudecode.nvim
/// (PROTOCOL.md), checked against Claude Code 2.1.3xx: a WebSocket on 127.0.0.1 with a random port, a token in
/// ~/.claude/ide/<port>.lock, JSON-RPC 2.0 shaped as MCP. Terminals get CLAUDE_CODE_SSE_PORT so claude connects by itself.
/// Only reading tools are offered; diffs (openDiff) are answered "not supported" so Claude Code shows them in the terminal.
@MainActor
final class IDEServer {
    static let shared = IDEServer()

    private var listener: NWListener?
    private(set) var port: UInt16?
    private let token: String = {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }()
    private var clients: [ObjectIdentifier: IDEClient] = [:]
    /// The latest selection, and the document it is in.
    private var latest: (url: URL, selection: EditorSelection)?

    private static var lockFolder: URL {
        let base = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        return base.appendingPathComponent("ide", isDirectory: true)
    }
    private var lockFile: URL? { port.map { Self.lockFolder.appendingPathComponent("\($0).lock") } }

    /// Environment for a new terminal: claude started in it connects to Nib by itself.
    var terminalEnvironment: [String: String] {
        guard let port else { return [:] }
        return ["CLAUDE_CODE_SSE_PORT": String(port), "ENABLE_IDE_INTEGRATION": "true", "FORCE_CODE_TERMINAL": "true"]
    }

    // MARK: Listening

    /// At launch: one listener on the loopback interface, a few kilobytes. Nothing connects until a claude does.
    func start() {
        guard listener == nil else { return }
        do {
            let websocket = NWProtocolWebSocket.Options()
            websocket.autoReplyPing = true
            let token = self.token
            websocket.setClientRequestHandler(DispatchQueue.main) { _, headers in
                // The token from the lock file, and no Origin header: a web page cannot open this socket.
                let auth = headers.first { $0.name.lowercased() == "x-claude-code-ide-authorization" }?.value
                let fromBrowser = headers.contains { $0.name.lowercased() == "origin" }
                let ok = auth == token && !fromBrowser
                return NWProtocolWebSocket.Response(status: ok ? .accept : .reject, subprotocol: nil, additionalHeaders: nil)
            }
            let parameters = NWParameters.tcp
            parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters)
            listener.stateUpdateHandler = { state in
                MainActor.assumeIsolated {
                    switch state {
                    case .ready: IDEServer.shared.listening()
                    case .failed(let error): NibApp.log("ide: listener failed \(error)")
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { connection in
                MainActor.assumeIsolated { IDEServer.shared.accept(connection) }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            NibApp.log("ide: cannot listen \(error)")
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated { IDEServer.shared.windowBecameKey(window) }
        }
    }

    private func listening() {
        guard let port = listener?.port?.rawValue else { return }
        self.port = port
        writeLock()
        NibApp.log("ide: listening on \(port)")
    }

    /// The lock file Claude Code looks for: written atomically, readable by this user only.
    func writeLock() {
        guard let lockFile else { return }
        let folders = AppSettings.shared.workspaceFolders
        let lock: [String: Any] = ["pid": Int(getpid()), "workspaceFolders": folders.isEmpty ? [NSHomeDirectory()] : folders,
                                   "ideName": "Nib", "transport": "ws", "authToken": token]
        do {
            try FileManager.default.createDirectory(at: Self.lockFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONSerialization.data(withJSONObject: lock)
            try data.write(to: lockFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockFile.path)
        } catch {
            NibApp.log("ide: lock file \(error)")
        }
    }

    /// At quit: Claude Code must not find a lock for an editor that is gone.
    func stop() {
        if let lockFile { try? FileManager.default.removeItem(at: lockFile) }
        listener?.cancel()
        clients.values.forEach { $0.connection.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        let client = IDEClient(connection: connection)
        clients[ObjectIdentifier(client)] = client
        connection.stateUpdateHandler = { [weak client] state in
            MainActor.assumeIsolated {
                guard let client else { return }
                switch state {
                case .failed, .cancelled: IDEServer.shared.clients[ObjectIdentifier(client)] = nil
                default: break
                }
            }
        }
        connection.start(queue: .main)
        receive(client)
    }

    private func receive(_ client: IDEClient) {
        client.connection.receiveMessage { [weak self, weak client] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, let client else { return }
                if let data, !data.isEmpty { self.handle(data, from: client) }
                if error == nil { self.receive(client) }
            }
        }
    }

    // MARK: JSON-RPC

    private func handle(_ data: Data, from client: IDEClient) {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = message["method"] as? String else { return }
        let id = message["id"]
        let params = message["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            reply(client, id, result: ["protocolVersion": "2024-11-05",
                                       "capabilities": ["tools": ["listChanged": true], "prompts": ["listChanged": true], "logging": [:]],
                                       "serverInfo": ["name": "Nib", "version": version]])
        case "notifications/initialized":
            // Tell the new claude what is shown right away.
            if let latest { send(client, selectionNotification(latest.url, latest.selection)) }
        case "ide_connected":
            client.pid = (params["pid"] as? NSNumber)?.int32Value
        case "tools/list":
            reply(client, id, result: ["tools": Self.tools])
        case "prompts/list":
            reply(client, id, result: ["prompts": []])
        case "resources/list":
            reply(client, id, result: ["resources": []])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            if let text = call(name, arguments) {
                reply(client, id, result: ["content": [["type": "text", "text": text]]])
            } else {
                reply(client, id, error: (-32601, "\(name) is not supported by Nib"))
            }
        default:
            if id != nil { reply(client, id, error: (-32601, "Method not found")) }
        }
    }

    private static let tools: [[String: Any]] = {
        func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
            ["name": name, "description": description,
             "inputSchema": ["type": "object", "properties": properties, "required": required]]
        }
        let path: [String: Any] = ["filePath": ["type": "string"]]
        return [
            tool("getCurrentSelection", "Get the current text selection in Nib"),
            tool("getLatestSelection", "Get the most recent text selection in Nib"),
            tool("getOpenEditors", "List the documents open in Nib"),
            tool("getWorkspaceFolders", "List the workspace folders in Nib"),
            tool("openFile", "Open a file in Nib", ["filePath": ["type": "string"], "makeFrontmost": ["type": "boolean"]], required: ["filePath"]),
            tool("checkDocumentDirty", "Whether a document has unsaved changes", path, required: ["filePath"]),
            tool("saveDocument", "Save a document", path, required: ["filePath"]),
            tool("getDiagnostics", "Diagnostics (Nib has none)", ["uri": ["type": "string"]]),
            tool("close_tab", "Close a tab", ["tab_name": ["type": "string"]]),
            tool("closeAllDiffTabs", "Close diff tabs"),
        ]
    }()

    /// A tool's text result; nil for tools Nib does not offer (openDiff: Claude Code then shows the diff in the terminal).
    private func call(_ name: String, _ arguments: [String: Any]) -> String? {
        switch name {
        case "getCurrentSelection", "getLatestSelection":
            guard let latest else { return json(["success": false, "message": "No document is shown in Nib"]) }
            let s = latest.selection
            return json(["success": true, "text": s.text, "filePath": latest.url.path,
                         "selection": ["start": ["line": s.startLine, "character": s.startCharacter],
                                       "end": ["line": s.endLine, "character": s.endCharacter], "isEmpty": s.isEmpty]])
        case "getOpenEditors":
            let active = latest?.url
            let tabs: [[String: Any]] = NSDocumentController.shared.documents.compactMap { document in
                guard let url = document.fileURL else { return nil }
                return ["uri": url.absoluteString, "isActive": url == active, "label": url.lastPathComponent,
                        "languageId": url.pathExtension.lowercased() == "txt" ? "plaintext" : "markdown", "isDirty": document.isDocumentEdited]
            }
            return json(["tabs": tabs])
        case "getWorkspaceFolders":
            let folders = AppSettings.shared.workspaceFolders.map { path -> [String: Any] in
                ["name": (path as NSString).lastPathComponent, "uri": URL(fileURLWithPath: path).absoluteString, "path": path]
            }
            return json(["success": true, "folders": folders, "rootPath": AppSettings.shared.workspaceFolders.first ?? ""])
        case "openFile":
            guard let path = arguments["filePath"] as? String else { return json(["success": false, "message": "filePath is required"]) }
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
            return "Opened file: \(url.path)"
        case "checkDocumentDirty":
            let path = arguments["filePath"] as? String ?? ""
            let document = NSDocumentController.shared.documents.first { $0.fileURL?.path == path }
            return json(["success": document != nil, "filePath": path, "isDirty": document?.isDocumentEdited ?? false, "isUntitled": false])
        case "saveDocument":
            let path = arguments["filePath"] as? String ?? ""
            guard let document = NSDocumentController.shared.documents.first(where: { $0.fileURL?.path == path }) else {
                return json(["success": false, "filePath": path, "saved": false, "message": "Document not open"])
            }
            document.save(nil)
            return json(["success": true, "filePath": path, "saved": true, "message": "Saved"])
        case "getDiagnostics":
            return json([] as [Any])
        case "close_tab":
            return "TAB_CLOSED"
        case "closeAllDiffTabs":
            return "CLOSED_0_DIFF_TABS"
        default:
            return nil
        }
    }

    private func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private func reply(_ client: IDEClient, _ id: Any?, result: Any) {
        guard let id else { return }
        send(client, ["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func reply(_ client: IDEClient, _ id: Any?, error: (Int, String)) {
        guard let id else { return }
        send(client, ["jsonrpc": "2.0", "id": id, "error": ["code": error.0, "message": error.1]])
    }

    private func send(_ client: IDEClient, _ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "message", metadata: [metadata])
        client.connection.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    // MARK: Editor → Claude

    private func selectionNotification(_ url: URL, _ s: EditorSelection) -> [String: Any] {
        ["jsonrpc": "2.0", "method": "selection_changed",
         "params": ["text": s.text, "filePath": url.path, "fileUrl": url.absoluteString,
                    "selection": ["start": ["line": s.startLine, "character": s.startCharacter],
                                  "end": ["line": s.endLine, "character": s.endCharacter], "isEmpty": s.isEmpty]]]
    }

    /// The caret or selection moved in the document of the key window (the editor already waits for it to settle).
    func selectionChanged(_ selection: EditorSelection, in controller: EditorController) {
        guard let url = controller.fileURL, let window = controller.webView?.window, window.isKeyWindow else { return }
        latest = (url, selection)
        broadcastSelection()
    }

    /// Another document window came to the front: its document and selection become the current ones.
    private func windowBecameKey(_ window: NSWindow) {
        guard let controller = EditorController.all.first(where: { $0.webView?.window === window }),
              let url = controller.fileURL else { return }
        latest = (url, controller.selection ?? EditorSelection(startLine: 0, startCharacter: 0, endLine: 0, endCharacter: 0, text: ""))
        broadcastSelection()
    }

    private func broadcastSelection() {
        guard let latest, !clients.isEmpty else { return }
        let message = selectionNotification(latest.url, latest.selection)
        for client in clients.values { send(client, message) }
    }

    /// ⌥⌘K: hand the selection (or the caret's line) to the claude in this window's terminal, as `@file#L12-20` in its input.
    /// The terminal comes up with the keyboard so the request can be typed after it.
    func sendSelectionToClaude(from window: NSWindow?) {
        guard let window, let controller = EditorController.all.first(where: { $0.webView?.window === window }),
              let url = controller.fileURL else { NSSound.beep(); return }
        let s = controller.selection ?? EditorSelection(startLine: 0, startCharacter: 0, endLine: 0, endCharacter: 0, text: "")
        // The mention's end line is inclusive: a selection ending at the start of a line does not take that line.
        let end = (s.endCharacter == 0 && s.endLine > s.startLine) ? s.endLine - 1 : s.endLine
        let store = TerminalStore.shared
        let session = store.selected(in: window)
        if let session, session.showsChat {
            store.show(window)
            let path = CommentMessage.path(url.path, from: TerminalStore.currentDirectory(of: session))
            session.chat.model.insert("@\(path)#L\(s.startLine + 1)" + (end > s.startLine ? "-\(end + 1)" : "") + " ")
            return
        }
        let pid = session?.view.foregroundProcessIdentifier
        guard let client = clients.values.first(where: { $0.pid != nil && $0.pid == pid })
                ?? clients.values.max(by: { $0.connected < $1.connected }) else {
            NSSound.beep()
            return
        }
        send(client, ["jsonrpc": "2.0", "method": "at_mentioned",
                      "params": ["filePath": url.path, "lineStart": s.startLine, "lineEnd": end]])
        if !store.isOpen(window) { store.toggle(window) } else if let session { session.focus(in: window) }
    }

    /// Whether any claude is connected (for enabling the command).
    var hasClients: Bool { !clients.isEmpty }
}

/// One connected claude.
@MainActor
final class IDEClient {
    let connection: NWConnection
    let connected = Date()
    /// The claude process, from its ide_connected message: matched against a terminal tab's foreground process.
    var pid: Int32?
    init(connection: NWConnection) { self.connection = connection }
}
