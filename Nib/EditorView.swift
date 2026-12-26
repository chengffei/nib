import SwiftUI
import UniformTypeIdentifiers
import WebKit

enum EditorMode: String, CaseIterable {
    case read, edit, source
}

/// One per document window: the SwiftUI toolbar, the file watcher and the editor in the web view communicate through it.
/// A window's sidebar, beyond the shared setting.
@MainActor
final class WindowSidebar: ObservableObject {
    /// The sidebar is set to show but this window folded it away because it became too narrow (see WindowContent).
    @Published var folded = false
}

@MainActor
final class EditorController: ObservableObject {
    @Published var mode: EditorMode = .read
    /// Statistics for the whole text and for the selection (nil when nothing is selected), computed by the web page and reported back.
    @Published var stats = TextStats()
    @Published var selectionStats: TextStats?
    /// Outline: the list of headings and which one is currently being read (-1 if none).
    @Published var outline: [OutlineItem] = []
    @Published var outlineCurrent = -1
    /// Whether the two title-bar panels are open (while open, the title-bar tools do not hide).
    @Published var showOutline = false
    @Published var showWordCount = false
    /// Quick Open / Search in Workspace panel shown over this window (nil when closed).
    @Published var finder: FinderKind?
    /// The sidebar of the window the document shows in, shared by its tabs.
    var sidebar = WindowSidebar()
    var sidebarFolded: Bool {
        get { sidebar.folded }
        set {
            // The menus follow the controller (ActiveEditor).
            objectWillChange.send()
            sidebar.folded = newValue
        }
    }
    /// What this window actually shows: the shared setting, unless folded here.
    var sidebarVisible: Bool { AppSettings.shared.showSidebar && !sidebarFolded }
    /// The menu command and title-bar button: in a folded window they bring the sidebar back instead of turning the setting off.
    func toggleSidebar() {
        if sidebarFolded {
            sidebarFolded = false
            AppSettings.shared.showSidebar = true
        } else {
            AppSettings.shared.showSidebar.toggle()
        }
    }
    /// The editor has loaded the current text (reset while waking from hibernation).
    var ready = false
    weak var webView: EditorWebView?
    private var watcher: FileWatcher?
    /// Published so that menu items depending on the file type refresh after a rename.
    @Published private var watchedURL: URL?
    private var plainTextDefaulted: URL?
    deinit { NibApp.log("controller deinit") }
    /// Names this document to its window's engine (nib.show); the page's messages carry it back.
    let docID = UUID().uuidString
    /// The engine last showing this document, which still holds it parked: a switch back need not send the text.
    weak var parkedIn: EditorWebView?
    /// The text the engine last had for this document (sent or reported), kept across editor views so a switch back can
    /// tell whether anything changed while parked.
    var syncedText = ""
    /// Caret or selection in the editor, for Claude Code's editor connection (IDEServer).
    var selection: EditorSelection?
    /// Comments on the document not sent yet (CommentSender). The page has them once it reported ready.
    var comments: [DocumentComment] = []
    var commentsRestored = false
    private static let registry = NSHashTable<EditorController>.weakObjects()
    static var all: [EditorController] { registry.allObjects }
    init() { Self.registry.add(self) }
    var fileURL: URL? { watchedURL }

    func setMode(_ newMode: EditorMode) {
        guard newMode != mode else { return }
        mode = newMode
        run("nib.setMode('\(newMode.rawValue)')")
    }

    /// A plain-text file opens in source mode. Applied once per file, so switching modes afterwards sticks (also across hibernation).
    func applyPlainTextDefault(loaded: Bool? = nil) {
        guard loaded ?? ready, let url = watchedURL, url.isPlainText, plainTextDefaulted != url else { return }
        plainTextDefaulted = url
        setMode(.source)
    }

    func run(_ script: String) {
        NibApp.log("command \(script)")
        webView?.evaluateJavaScript(script)
    }

    /// Watch the file on disk: after another program rewrites it, reload in place if there are no unsaved changes.
    func watch(_ url: URL?) {
        guard url != watchedURL else { return }
        let wasPlainText = watchedURL?.isPlainText == true
        // Renamed, moved or saved for the first time: unsent comments go with the document.
        if !comments.isEmpty, let url {
            if let old = watchedURL { CommentSender.file.set([], for: old.path) }
            CommentSender.file.set(comments, for: url.path)
        }
        watchedURL = url
        // A plain-text file that becomes Markdown (Convert to Markdown, or a rename) leaves source mode to show the rendering.
        if wasPlainText, let url, !url.isPlainText, mode == .source { setMode(.edit) }
        applyPlainTextDefault()
        if let url {
            Reveal.register(self, for: url)
            if ready { Reveal.deliver(to: self, url: url) }
        }
        watcher = url.map { url in FileWatcher(url: url) { [weak self] in self?.reloadFromDisk(url) } }
    }

    private func reloadFromDisk(_ url: URL) {
        guard let document = NSDocumentController.shared.document(for: url), let type = document.fileType else { return }
        guard !document.isDocumentEdited else {
            NibApp.log("disk changed, skipped: unsaved edits")
            return
        }
        // In the gap while the writer deletes and recreates the file it does not exist; wait until it is created.
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let onDisk = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        // Nib's own saves also trigger the watcher; if the modification date matches what the document recorded, do nothing.
        if let onDisk, let known = document.fileModificationDate, abs(onDisk.timeIntervalSince(known)) < 0.001 { return }
        do {
            try document.revert(toContentsOf: url, ofType: type)
            NibApp.log("reloaded from disk")
        } catch {
            NibApp.log("reload failed \(error.localizedDescription)")
        }
    }
}

/// Editing area: CodeMirror 6 running in a WKWebView (Nib/Editor, bundled from Web/).
/// The document's source of truth is still the single `text` string; the web page only displays and edits, and changes are passed back as they are.
struct EditorView: NSViewRepresentable {
    @Binding var text: String
    /// Directory containing the document; relative image paths and links resolve against it. nil for an unsaved new document.
    let baseDirectory: String?
    let controller: EditorController

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, controller: controller) }

    func makeNSView(context: Context) -> EditorHost {
        NibApp.log("makeNSView len=\(text.utf16.count)")
        let coordinator = context.coordinator
        coordinator.lastBase = baseDirectory
        let host = EditorHost(coordinator: coordinator)
        coordinator.host = host
        // The engine is the window's: borrowed once the host is in it (viewDidMoveToWindow).
        return host
    }

    static func dismantleNSView(_ host: EditorHost, coordinator: Coordinator) {
        host.detach()
    }

    func updateNSView(_ host: EditorHost, context: Context) {
        let coordinator = context.coordinator
        coordinator.text = $text
        if baseDirectory != coordinator.lastBase {
            coordinator.lastBase = baseDirectory
            host.webView?.send("nib.setImageSizes(sizes); nib.setBaseDir(base)",
                               ["sizes": ImageSizes.scan(text, base: baseDirectory), "base": baseDirectory ?? NSNull()])
        }
        // Only external changes (disk reload, Versions rollback) are pushed to the web page; the user's own typing is not pushed back, otherwise the cursor would be reset.
        guard text != coordinator.lastText else { return }
        // A sleeping tab has no web engine; on waking it loads the latest text directly.
        guard let webView = host.webView else { return }
        NibApp.log("push external len=\(text.utf16.count)")
        coordinator.lastText = text
        webView.send("nib.setImageSizes(sizes); nib.setText(text)", ["sizes": ImageSizes.scan(text, base: baseDirectory), "text": text])
    }

    @MainActor
    final class Coordinator {
        var text: Binding<String>
        let controller: EditorController
        var lastText: String {
            get { controller.syncedText }
            set { controller.syncedText = newValue }
        }
        var lastBase: String?
        weak var host: EditorHost?
        var docID: String { controller.docID }

        init(text: Binding<String>, controller: EditorController) {
            self.text = text
            self.controller = controller
        }

        func handle(_ type: String, _ body: [String: Any]) {
            switch type {
            case "change":
                guard let newText = body["text"] as? String else { return }
                lastText = newText
                // Writing back the same text would still mark the document edited.
                if newText != text.wrappedValue { text.wrappedValue = newText }
            case "mode":
                if let mode = (body["mode"] as? String).flatMap(EditorMode.init) { controller.mode = mode }
            case "ready":
                if let mode = (body["mode"] as? String).flatMap(EditorMode.init) { controller.mode = mode }
                NibApp.log("ready")
                if !controller.commentsRestored, let url = controller.fileURL {
                    controller.commentsRestored = true
                    let kept = CommentSender.file.all()[url.path] ?? []
                    if controller.comments.isEmpty, !kept.isEmpty {
                        controller.comments = kept
                        host?.webView?.send("nib.restoreComments(items)", ["items": kept.map(\.body)])
                    }
                }
                controller.applyPlainTextDefault(loaded: true)
                controller.ready = true
                GitStatus.shared.refresh()
                if let url = controller.fileURL { Reveal.deliver(to: controller, url: url) }
                // For debugging: the script in NIB_EVAL runs once after the first document is ready, to test a real window without stealing the keyboard.
                // For debugging: NIB_FINDER=files|text opens the search panel (query from NIB_QUERY); NIB_REVEAL=path:line:query opens a search hit.
                if NibApp.debug, let env = NibApp.finderOnce {
                    NibApp.finderOnce = nil
                    let parts = env.split(separator: ":", maxSplits: 2).map(String.init)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak controller] in
                        if parts.count == 3 { Reveal.open(URL(fileURLWithPath: parts[0]), query: parts[2], line: Int(parts[1]) ?? 1) }
                        else { controller?.finder = env == "text" ? .text : .files }
                    }
                }
                // For debugging: NIB_ACTION=paste sends Paste through the responder chain, as the menu does.
                if NibApp.debug, let action = ProcessInfo.processInfo.environment["NIB_ACTION"], NibApp.actionOnce {
                    NibApp.actionOnce = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        if action == "paste" { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) }
                        if action.hasPrefix("pdf:") || action.hasPrefix("html:") {
                            let parts = action.split(separator: ":", maxSplits: 1).map(String.init)
                            Exporter.run(parts[0] == "pdf" ? .pdf : .html, controller: self.controller, window: self.host?.window,
                                         target: URL(fileURLWithPath: parts[1]))
                        }
                        if action.hasPrefix("closeReopen:") {
                            let path = String(action.dropFirst("closeReopen:".count))
                            (NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && NSDocumentController.shared.document(for: $0) != nil })?.performClose(nil)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                NibApp.log("policy after close \(NSApp.activationPolicy().rawValue)")
                                NibApp.log("reopen start")
                                NSDocumentController.shared.openDocument(withContentsOf: URL(fileURLWithPath: path), display: true) { _, _, _ in }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    NibApp.log("policy after reopen \(NSApp.activationPolicy().rawValue) active=\(NSApp.isActive)")
                                }
                            }
                        }
                        // NIB_ACTION=save: File › Save on the document shown (12-21, for checking saves are byte-exact).
                        if action == "save" { ActiveEditor.shared.document?.save(nil) }
                        if action == "close" {
                            (NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && NSDocumentController.shared.document(for: $0) != nil })?.performClose(nil)
                        }
                        // NIB_ACTION=terminal:<command> opens the terminal and runs the command (debug launches skip terminal restore).
                        if action.hasPrefix("terminal:"), let window = self.host?.window {
                            window.setFrame(NSRect(x: 80, y: 80, width: 1200, height: 760), display: true)
                            TerminalStore.shared.toggle(window)
                            let session = TerminalStore.shared.currentSession(for: window)
                            session.view.sendText(String(action.dropFirst("terminal:".count)))
                            session.view.pressReturn()
                            // NIB_SESSIONS=<seconds>: open the sessions list (Terminal › Resume Session…) after that long.
                            if let after = ProcessInfo.processInfo.environment["NIB_SESSIONS"].flatMap(Double.init) {
                                DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                                    NotificationCenter.default.post(name: SessionList.openRequested, object: window)
                                }
                            }
                            // NIB_CHAT=<seconds>[|message|message…]: show the chat after that long and send the messages, 12 s apart;
                            // "image:<path>" adds an image to the next one, "stop" presses Stop, "pick:<n>" answers a question, "run:<command>" is a footer button, "type:<text>" is not sent, "mode" is ⇧Tab, "menu" logs the question, "answer" goes to the terminal and presses Return, "shot:<path>"
                            // writes the page and the box as <path>.png and <path>-box.png (works with the display off).
                            if let spec = ProcessInfo.processInfo.environment["NIB_CHAT"]?.components(separatedBy: "|"), let after = Double(spec[0]) {
                                DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                                    TerminalStore.shared.showChat(true, in: session)
                                    NibApp.log("chat shown \(session.showsChat)")
                                    for (index, text) in spec.dropFirst().enumerated() {
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 1 + Double(index) * 12) {
                                            let model = session.chat.model
                                            if text == "stop" { model.stop(); return }
                                            if text == "answer" {
                                                model.answerInTerminal()
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { session.view.pressReturn() }
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { NibApp.log("chat back after answer \(session.showsChat)") }
                                                return
                                            }
                                            if text.hasPrefix("pick:") { model.menu.flatMap { menu in menu.options.first { "\($0.number)" == text.dropFirst(5) } }.map(model.answer); return }
                                            if text.hasPrefix("run:") { model.run(String(text.dropFirst(4))); return }
                                            if text.hasPrefix("type:") { model.insert(String(text.dropFirst(5))); return }
                                            if text.hasPrefix("model:") { model.choose(model: String(text.dropFirst(6))); return }
                                            if text.hasPrefix("effort:") { model.choose(effort: String(text.dropFirst(7))); return }
                                            if text.hasPrefix("voice:") { model.dictate(file: text == "voice:" ? nil : URL(fileURLWithPath: String(text.dropFirst(6)))); return }
                                            if text == "send" { model.send(); return }
                                            if text.hasPrefix("files:") { model.add(text.dropFirst(6).split(separator: ",").map { URL(fileURLWithPath: String($0)) }); return }
                                            if text.hasPrefix("cd:") { model.use(URL(fileURLWithPath: String(text.dropFirst(3))), adding: false); return }
                                            if text.hasPrefix("add:") { model.use(URL(fileURLWithPath: String(text.dropFirst(4))), adding: true); return }
                                            if text == "drag" { model.dragged(over: true); return }
                                            if text.hasPrefix("side:") { if !model.side.isOpen { model.side.open(about: nil) }; model.side.text = String(text.dropFirst(5)); model.side.ask(); return }
                                            if text == "beside" { model.clickedBeside(); return }
                                            if text == "mode" { model.nextMode(); return }
                                            if text == "menu" { NibApp.log("chat menu \(String(describing: model.menu)) mode \(model.mode ?? "-")\n\(session.view.readText(lastLines: 60) ?? "")"); return }
                                            if text.hasPrefix("shot:") { model.snapshot(to: String(text.dropFirst(5))); return }
                                            var text = text
                                            if text.hasPrefix("image:"), let space = text.firstIndex(of: " ") {
                                                model.files = [URL(fileURLWithPath: String(text[..<space].dropFirst(6)))]
                                                text = String(text[text.index(after: space)...])
                                            }
                                            model.insert(text)
                                            model.send()
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                                                NibApp.log("chat sent \(text.prefix(20)): left \(model.textView.string.count) notReady \(model.notReady) chat \(session.showsChat) \(session.agent.map { "\($0.phase)" } ?? "-")")
                                            }
                                        }
                                    }
                                }
                            }
                            // NIB_TODAY=<seconds>: open today's to-dos after that long; NIB_TODAY_TITLEBAR=1 hides the terminal first.
                            if let after = ProcessInfo.processInfo.environment["NIB_TODAY"].flatMap(Double.init) {
                                DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                                    if ProcessInfo.processInfo.environment["NIB_TODAY_TITLEBAR"] != nil { TerminalStore.shared.hide(window) }
                                    TodayStore.shared.openWindow = window
                                }
                            }
                            // NIB_PASTE=1: Paste into the terminal a second later, as ⌘V does.
                            if ProcessInfo.processInfo.environment["NIB_PASTE"] != nil {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) }
                            }
                            // NIB_MAXIMIZE=1: maximize the terminal (this writes the setting; put it back after).
                            if ProcessInfo.processInfo.environment["NIB_MAXIMIZE"] != nil, !TerminalSize.isMaximized(AppSettings.shared) {
                                TerminalSize.toggleMaximized(AppSettings.shared)
                            }
                            // NIB_KEYS=t,n: press ⌘ plus these keys in the terminal two seconds later, through the event queue.
                            if let keys = ProcessInfo.processInfo.environment["NIB_KEYS"] {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                    for key in keys.split(separator: ",") {
                                        let code: UInt16 = key == "t" ? 17 : key == "n" ? 45 : 0
                                        if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                                                        windowNumber: window.windowNumber, context: nil, characters: String(key),
                                                                        charactersIgnoringModifiers: String(key), isARepeat: false, keyCode: code) {
                                            NSApp.postEvent(event, atStart: false)
                                        }
                                    }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                                        NibApp.log("keys test: terminal tabs \(TerminalStore.shared.tabs(of: window).count), documents \(NSDocumentController.shared.documents.count)")
                                    }
                                }
                            }
                            // NIB_RENAME=terminal|document: click the selected terminal tab (as a single click does) or start renaming the document tab.
                            if let target = ProcessInfo.processInfo.environment["NIB_RENAME"] {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                    if target == "terminal", let session = TerminalStore.shared.selected(in: window) {
                                        TerminalStore.shared.click(session, in: window)
                                    } else {
                                        TerminalStore.shared.hide(window)
                                        WindowTabs.shared.renaming = WindowTabs.shared.selectedDocument(in: window)
                                    }
                                }
                            }
                            // NIB_CLICK=column,row[,seconds]: a plain click on that terminal cell, three seconds later if not given (QuickView).
                            if let cell = ProcessInfo.processInfo.environment["NIB_CLICK"]?.split(separator: ",").compactMap({ Double($0) }), cell.count >= 2 {
                                DispatchQueue.main.asyncAfter(deadline: .now() + (cell.count > 2 ? cell[2] : 3)) {
                                    let view = session.view
                                    let point = view.convert(NSPoint(x: (cell[0] + 0.5) * view.cellSize.width,
                                                                     y: view.bounds.height - (cell[1] + 0.5) * view.cellSize.height), to: nil)
                                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                                        if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                                            type == .leftMouseDown ? view.mouseDown(with: event) : view.mouseUp(with: event)
                                        }
                                    }
                                }
                            }
                            // NIB_TABS=n: n terminal tabs in all, to look at the tab bar.
                            for _ in 1..<max(1, Int(ProcessInfo.processInfo.environment["NIB_TABS"] ?? "") ?? 1) { TerminalStore.shared.newTab(in: window) }
                            // NIB_TERMCMD=command: show each terminal tab in turn (0.6 s apart) and run the command in it, as a
                            // session that was used would be; then back to the first. For measuring what every tab costs.
                            if let command = ProcessInfo.processInfo.environment["NIB_TERMCMD"] {
                                let count = TerminalStore.shared.tabs(of: window).count
                                for index in 0..<count {
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6 * Double(index + 1)) {
                                        TerminalStore.shared.select(number: index + 1, in: window)
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                            let view = TerminalStore.shared.currentSession(for: window).view
                                            view.sendText(command)
                                            view.pressReturn()
                                        }
                                    }
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6 * Double(count + 2)) {
                                    TerminalStore.shared.select(number: 1, in: window)
                                    NibApp.log("termcmd done")
                                }
                            }
                        }
                        if action == "plain" { NSApp.sendAction(#selector(NSTextView.pasteAsPlainText(_:)), to: nil, from: nil) }
                    }
                }
                if let script = NibApp.evalOnce {
                    NibApp.evalOnce = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak controller] in controller?.run(script) }
                }
                // For debugging: NIB_TABSEQ=1,2,3,4 switches document tabs by number, one every 0.7 s, starting 1.5 s after the first document is ready.
                if NibApp.debug, let sequence = NibApp.tabSequenceOnce {
                    NibApp.tabSequenceOnce = nil
                    for (index, number) in sequence.split(separator: ",").compactMap({ Int($0) }).enumerated() {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 + 0.7 * Double(index)) { WindowTabs.shared.select(number: number) }
                    }
                }
                // No spare is made here any more (12-21): every tab of a window shows in that window's engine, so a spare
                // waited 10 minutes as a second web process (38 MB) for a quick view or a new window. Those make their
                // own when needed, and a quick view's engine stays as the spare after it closes (EditorPool.recycle).
            case "open":
                if let link = body["url"] as? String { Self.open(link, base: lastBase) }
            case "outline":
                let items = body["items"] as? [[String: Any]] ?? []
                controller.outline = items.enumerated().map { index, item in
                    OutlineItem(index: index, level: item["level"] as? Int ?? 1, text: item["text"] as? String ?? "")
                }
            case "outlineCurrent":
                controller.outlineCurrent = body["index"] as? Int ?? -1
            case "stats":
                controller.stats = TextStats(body)
                controller.selectionStats = (body["selection"] as? [String: Any]).map(TextStats.init)
            case "selection":
                let selection = EditorSelection(startLine: body["startLine"] as? Int ?? 0, startCharacter: body["startCharacter"] as? Int ?? 0,
                                                endLine: body["endLine"] as? Int ?? 0, endCharacter: body["endCharacter"] as? Int ?? 0,
                                                text: body["text"] as? String ?? "")
                controller.selection = selection
                IDEServer.shared.selectionChanged(selection, in: controller)
            case "comments":
                controller.comments = (body["items"] as? [[String: Any]] ?? []).compactMap(DocumentComment.init)
                if let url = controller.fileURL { CommentSender.file.set(controller.comments, for: url.path) }
            case "commentsSend":
                CommentSender.send((body["items"] as? [[String: Any]] ?? []).compactMap(CommentMessage.Item.init),
                                   from: controller, window: host?.window)
            case "log":
                NibApp.log("js \(body["text"] as? String ?? "")")
            default:
                break
            }
        }

        /// ⌘V with an image on the clipboard: store it next to the document and insert a link. False means paste normally.
        func pasteImage() -> Bool {
            guard controller.mode != .read else { return false }
            do {
                guard let markdown = try ImagePaste.markdown(from: .general, documentURL: controller.fileURL, text: text.wrappedValue)
                else { return false }
                NibApp.log("paste image \(markdown)")
                host?.webView?.send("nib.insertText(text)", ["text": markdown])
            } catch {
                if let window = host?.window { NSAlert(error: error).beginSheetModal(for: window) } else { NSApp.presentError(error) }
            }
            return true
        }

        /// Image files (or a picture) dropped on the document (12-15): stored like a pasted image and linked where they landed.
        /// False means the drop is not Nib's to handle.
        func dropImages(from pasteboard: NSPasteboard, at point: CGPoint) -> Bool {
            guard controller.mode != .read else { return false }
            do {
                guard let markdown = try ImagePaste.markdown(from: pasteboard, documentURL: controller.fileURL, text: text.wrappedValue)
                else { return false }
                NibApp.log("drop image \(markdown)")
                host?.webView?.send("nib.insertTextAt(text, x, y)", ["text": markdown, "x": point.x, "y": point.y])
            } catch {
                if let window = host?.window { NSAlert(error: error).beginSheetModal(for: window) } else { NSApp.presentError(error) }
            }
            return true
        }

        /// Hand URLs to the browser; relative links to other md files open in a new tab; for other files only viewable types are let through, the rest are revealed in Finder.
        static func open(_ link: String, base: String?) {
            if let url = URL(string: link), let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
                NSWorkspace.shared.open(url)
                return
            }
            var path = link
            if path.lowercased().hasPrefix("file://") { path = URL(string: link)?.path ?? "" }
            if let hash = path.firstIndex(of: "#") { path = String(path[..<hash]) }
            path = path.removingPercentEncoding ?? path
            guard !path.isEmpty else { return }
            let file: URL
            if path.hasPrefix("/") {
                file = URL(fileURLWithPath: path)
            } else if path.hasPrefix("~") {
                file = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
            } else if let base {
                file = URL(fileURLWithPath: base).appendingPathComponent(path)
            } else {
                return
            }
            let target = file.standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory) else {
                NibApp.log("link target missing \(target.path)")
                NSSound.beep()
                return
            }
            NibApp.log("open link \(target.path)")
            let type = UTType(filenameExtension: target.pathExtension)
            if ["md", "markdown", "mdown", "txt"].contains(target.pathExtension.lowercased()) {
                NSDocumentController.shared.openDocument(withContentsOf: target, display: true) { _, _, _ in }
            } else if isDirectory.boolValue || type?.conforms(to: .image) == true || type?.conforms(to: .pdf) == true
                        || type?.conforms(to: .html) == true {
                NSWorkspace.shared.open(target)
            } else {
                // Never open scripts, programs and similar things that execute on a click on the user's behalf.
                NSWorkspace.shared.activateFileViewerSelecting([target])
            }
        }
    }
}

/// Keeps an empty editor view with an already loaded engine ready. When a document opens it is taken and filled, saving the time of loading an engine each time.
/// The spare is a web process of its own (40 to 70 MB): kept for ten minutes after it was last needed, then let go, and
/// made again when the next document opens (12-14). A burst of opening pays nothing; a Nib left alone pays once.
@MainActor
final class EditorPool {
    static let shared = EditorPool()
    private var spare: EditorWebView?
    static let keepFor: TimeInterval = 600
    private var release: DispatchWorkItem?

    func prewarm() {
        if spare == nil { spare = EditorWebView.make() }
        scheduleRelease()
    }

    func take() -> EditorWebView {
        release?.cancel()
        let webView = spare ?? EditorWebView.make()
        spare = nil
        return webView
    }

    private func scheduleRelease() {
        release?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.spare != nil else { return }
                self.spare = nil
                NibApp.log("spare engine released")
            }
        }
        release = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keepFor, execute: work)
    }

    /// A closed tab's engine becomes the spare (emptied first) and the old spare is dropped. A web view that has been
    /// in a window can stay referenced by AppKit after the window closes, which kept its web process (and the
    /// document) alive; recycling it keeps the count at one spare however many tabs are closed.
    func recycle(_ webView: EditorWebView) {
        webView.target = nil
        webView.onMessage = nil
        webView.forgetAll()
        webView.send("nib.load(text, base, top)", ["text": "", "base": NSNull(), "top": 0])
        spare = webView
        scheduleRelease()
    }
}

/// Receives messages from the web page. A separate object so that WKUserContentController does not strongly retain the web view itself.
private final class MessageRouter: NSObject, WKScriptMessageHandler {
    weak var view: EditorWebView?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        view?.receive(type, body)
    }
}

final class EditorWebView: WKWebView {
    /// All live engines; they must be notified one by one when settings change.
    static let all = NSHashTable<EditorWebView>.weakObjects()
    var target: EditorView.Coordinator?
    /// Shared engine: the tabs that have shown in it, by the id their messages carry.
    private var docs: [String: WeakCoordinator] = [:]
    private struct WeakCoordinator { weak var value: EditorView.Coordinator? }
    func register(_ coordinator: EditorView.Coordinator) { docs[coordinator.docID] = WeakCoordinator(value: coordinator) }
    func forget(_ id: String) { docs[id] = nil }
    func forgetAll() { docs = [:] }
    /// Takes the page's messages when the engine shows no document (QuickView).
    var onMessage: ((String, [String: Any]) -> Void)?
    private var booted = false
    private var queue: [(String, [String: Any])] = []

    deinit { NibApp.log("webview deinit") }

    /// Right-click in the document: with a claude connected (IDEServer), the first item hands the selection to it.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        if target != nil {
            let comment = NSMenuItem(title: String(localized: "Comment on Selection"), action: #selector(commentOnSelection), keyEquivalent: "")
            comment.target = self
            menu.insertItem(comment, at: 0)
            menu.insertItem(.separator(), at: 1)
        }
        guard IDEServer.shared.hasClients else { return }
        let item = NSMenuItem(title: String(localized: "Send Selection to Claude"), action: #selector(sendSelectionToClaude), keyEquivalent: "")
        item.target = self
        menu.insertItem(item, at: 0)
        if target == nil { menu.insertItem(.separator(), at: 1) }
    }

    @objc private func commentOnSelection() { send("nib.comment()", [:]) }

    @objc private func sendSelectionToClaude() {
        IDEServer.shared.sendSelectionToClaude(from: window)
    }

    // Image files dragged in (from Finder, a browser, Clip) are stored and linked (12-15); WebKit would navigate to the file.
    private static func hasImages(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if urls.contains(where: { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }) { return true }
        let types = sender.draggingPasteboard.types ?? []
        return urls.isEmpty && !types.contains(.string) && (types.contains(.png) || types.contains(.tiff))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        Self.hasImages(sender) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        Self.hasImages(sender) ? .copy : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard Self.hasImages(sender) else { return super.performDragOperation(sender) }
        guard let target else { return false }
        let point = convert(sender.draggingLocation, from: nil)
        return target.dropImages(from: sender.draggingPasteboard, at: CGPoint(x: point.x, y: isFlipped ? point.y : bounds.height - point.y))
    }

    static func make() -> EditorWebView {
        NibApp.log("webview create")
        let router = MessageRouter()
        let config = WKWebViewConfiguration()
        config.userContentController.add(router, name: "nib")
        // Settings are injected before page scripts run, so the engine starts with the right font and theme and does not flash the default style first.
        if let data = try? JSONSerialization.data(withJSONObject: AppSettings.shared.javascriptPayload),
           let json = String(data: data, encoding: .utf8) {
            config.userContentController.addUserScript(
                WKUserScript(source: "window.__nibSettings = \(json);", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        if NibApp.debug {
            config.userContentController.addUserScript(
                WKUserScript(source: "window.__nibDebug = true;", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        config.setURLSchemeHandler(ImageSchemeHandler(), forURLScheme: "nib-file")
        let webView = EditorWebView(frame: NSRect(x: 0, y: 0, width: 860, height: 900), configuration: config)
        router.view = webView
        all.add(webView)
        // Transparent background: the SwiftUI layer provides the background colour, so dark mode does not flash white first.
        webView.setValue(false, forKey: "drawsBackground")
        if let directory = Bundle.main.resourceURL?.appendingPathComponent("Editor") {
            webView.loadFileURL(directory.appendingPathComponent("index.html"), allowingReadAccessTo: directory)
        }
        return webView
    }

    /// Call a function in the web page. If the engine has not finished loading, queue the call and replay in order once loaded.
    func send(_ script: String, _ arguments: [String: Any]) {
        guard booted else {
            queue.append((script, arguments))
            return
        }
        callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page)
    }

    /// WKWebView implements paste: without declaring it, so this replaces it at the Objective-C level and calls the original for normal pastes.
    @objc func paste(_ sender: Any?) {
        if target?.pasteImage() == true { return }
        Self.callWebKit(#selector(NSText.paste(_:)), on: self, sender)
    }

    /// Paste and Match Style: plain text only, never converted from HTML (the escape hatch for the HTML-to-markdown paste).
    @objc func pasteAsPlainText(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        send("nib.insertPlain(text)", ["text": text])
    }

    private static func callWebKit(_ selector: Selector, on view: WKWebView, _ sender: Any?) {
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        typealias Command = @convention(c) (AnyObject, Selector, Any?) -> Void
        unsafeBitCast(method_getImplementation(method), to: Command.self)(view, selector, sender)
    }

    fileprivate func receive(_ type: String, _ body: [String: Any]) {
        if type == "boot" {
            NibApp.log("webview booted, page took \(body["ms"] as? Int ?? -1) ms")
            booted = true
            let waiting = queue
            queue = []
            for (script, arguments) in waiting { send(script, arguments) }
            return
        }
        if let onMessage { onMessage(type, body); return }
        if let id = body["doc"] as? String {
            docs[id]?.value?.handle(type, body)
            return
        }
        target?.handle(type, body)
    }
}

/// SwiftUI holds this container, one per document shown. The engine is the window's (TabGroup.tabsEngine): every tab of
/// the window borrows it in turn, and the page keeps the others parked (nib.show), so a tab in the background costs its
/// text and editor state, not a web process (12-21).
final class EditorHost: NSView {
    let coordinator: EditorView.Coordinator
    private(set) var webView: EditorWebView?

    init(coordinator: EditorView.Coordinator) {
        self.coordinator = coordinator
        super.init(frame: NSRect(x: 0, y: 0, width: 860, height: 900))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { NibApp.log("host deinit") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { attach() }
    }

    /// Move the window's engine in and show this document in it. The text is sent only if the engine does not hold it already.
    func attach() {
        guard webView == nil, let window, let group = WindowTabs.shared.group(for: window) else { return }
        let started = Date()
        let engine = group.tabsEngine()
        if let other = engine.superview as? EditorHost, other !== self { other.detach() }
        engine.frame = bounds
        engine.autoresizingMask = [.width, .height]
        addSubview(engine)
        engine.target = coordinator
        engine.register(coordinator)
        webView = engine
        let controller = coordinator.controller
        controller.webView = engine
        controller.ready = false
        let text = coordinator.text.wrappedValue
        let known = controller.parkedIn === engine && text == coordinator.lastText
        coordinator.lastText = text
        var arguments: [String: Any] = ["id": controller.docID, "base": coordinator.lastBase ?? NSNull(), "text": NSNull()]
        var script = "nib.show(id, text, base)"
        if !known {
            arguments["text"] = text
            arguments["sizes"] = ImageSizes.scan(text, base: coordinator.lastBase)
            script = "nib.setImageSizes(sizes); " + script
        }
        engine.send(script, arguments)
        controller.parkedIn = engine
        window.makeFirstResponder(engine)
        NibApp.log("show \(known ? "parked" : "text") \(Int(Date().timeIntervalSince(started) * 1000)) ms")
    }

    /// Another document takes the engine, or this one goes off screen.
    func detach() {
        guard let engine = webView else { return }
        if engine.superview === self { engine.removeFromSuperview() }
        webView = nil
        if coordinator.controller.webView === engine { coordinator.controller.webView = nil }
        coordinator.controller.ready = false
    }
}

/// Serves local images to <img> in the web page. Only image types are allowed; any other file is refused.
final class ImageSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let file = URL(fileURLWithPath: url.path)
        // Images only: fonts were let through for CSS themes, which are gone (12-10).
        guard let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .image),
              let data = try? Data(contentsOf: file, options: .mappedIfSafe)
        else {
            // Reply with an empty 404 rather than an error, so the <img> error event fires in the web page and shows "image cannot be displayed".
            NibApp.log("image refused \(file.path)")
            if let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil) {
                task.didReceive(response)
            }
            task.didFinish()
            return
        }
        let response = URLResponse(url: url, mimeType: type.preferredMIMEType ?? "application/octet-stream",
                                   expectedContentLength: data.count, textEncodingName: nil)
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// Watch a file for being rewritten. Atomic writes replace the file itself, so after a rename or delete event the same path must be watched again.
@MainActor
final class FileWatcher {
    private let url: URL
    private let onChange: () -> Void
    nonisolated(unsafe) private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
        arm(retries: 0)
    }

    deinit { source?.cancel() }

    private func arm(retries: Int) {
        source?.cancel()
        source = nil
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else {
            // In the gap while the writer deletes and recreates the file it does not exist; wait a moment and retry.
            guard retries > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.arm(retries: retries - 1) }
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .extend, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let current = self.source else { return }
                let replaced = !current.data.isDisjoint(with: [.rename, .delete])
                if replaced { self.arm(retries: 30) }
                self.schedule()
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
        // Before re-watching, the new file may already be fully written, so check once more.
        if retries > 0 { schedule() }
    }

    /// Writers often finish in several steps; collect for 80 ms before notifying once.
    private func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onChange() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }
}
