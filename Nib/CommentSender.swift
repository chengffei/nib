import AppKit

/// Sends a document's comments to the agent in the terminal: typed into its input, not submitted, so more can be added
/// before Return.
@MainActor
enum CommentSender {
    static let file = CommentFile(url: Agents.supportFolder.appendingPathComponent("comments.json"))

    static func send(_ items: [CommentMessage.Item], from controller: EditorController, window: NSWindow?) {
        guard !items.isEmpty, let window else { return }
        guard let url = controller.fileURL, let document = NSDocumentController.shared.document(for: url) else {
            alert(String(localized: "Save the document first"), String(localized: "Claude reads the file on disk."), in: window)
            return
        }
        // The agent reads and rewrites the file: edits not saved would be missing from it, and keep its changes from showing.
        guard !document.isDocumentEdited else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Save the document first")
            alert.informativeText = String(localized: "Claude reads the file on disk.")
            alert.addButton(withTitle: String(localized: "Save and Send"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.beginSheetModal(for: window) { response in
                guard response == .alertFirstButtonReturn, let type = document.fileType else { return }
                document.save(to: url, ofType: type, for: .saveOperation) { error in
                    MainActor.assumeIsolated {
                        if let error { NSAlert(error: error).beginSheetModal(for: window) } else { deliver(items, url, controller, window) }
                    }
                }
            }
            return
        }
        deliver(items, url, controller, window)
    }

    private static func deliver(_ items: [CommentMessage.Item], _ url: URL, _ controller: EditorController, _ window: NSWindow) {
        guard let session = session(for: url, in: window) else {
            alert(String(localized: "Claude is not running"),
                  String(localized: "Start claude in the terminal, then send again. Your comments are kept."), in: window)
            return
        }
        TerminalStore.shared.reveal(session)
        // At a permission question the text would answer it.
        guard session.agent?.phase != .needsApproval else {
            alert(String(localized: "Claude is waiting for your answer"),
                  String(localized: "Answer it in the terminal, then send again. Your comments are kept."), in: session.shownView.window ?? window)
            return
        }
        let path = CommentMessage.path(url.path, from: TerminalStore.currentDirectory(of: session))
        let text = CommentMessage.text(path: path, items: items)
        if session.showsChat { session.chat.model.insert(text) } else { session.view.sendText(text) }
        controller.webView?.send("nib.clearComments()", [:])
        NibApp.log("comments sent \(items.count)")
    }

    /// The agent to send to: the tab shown in this window, another of its tabs, then one elsewhere working in a folder that holds the file.
    private static func session(for url: URL, in window: NSWindow) -> TerminalSession? {
        let store = TerminalStore.shared
        func runsAgent(_ session: TerminalSession) -> Bool {
            session.view.hasStarted && (session.runsClaude || (session.agent?.alive == true && session.runningProgram != nil))
        }
        if let shown = store.selected(in: window), runsAgent(shown) { return shown }
        if let other = store.tabs(of: window).first(where: runsAgent) { return other }
        return store.allSessions.first { session in
            guard runsAgent(session), let folder = TerminalStore.currentDirectory(of: session) else { return false }
            return url.path.hasPrefix(folder + "/")
        }
    }

    private static func alert(_ title: String, _ detail: String, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.beginSheetModal(for: window)
    }
}
