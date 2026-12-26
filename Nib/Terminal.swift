import Darwin
import GhosttyTerminal
import SwiftUI

/// Where the terminal tile sits in the window.
enum TerminalPosition: String, CaseIterable, Identifiable {
    case left, right, bottom
    var id: String { rawValue }
    var label: LocalizedStringKey {
        switch self {
        case .left: "Left"
        case .right: "Right"
        case .bottom: "Bottom"
        }
    }
}

/// Where a new terminal tab starts (Settings › Terminal, 12-15).
enum TerminalStart: String, CaseIterable, Identifiable {
    case workspace, document, home, folder
    var id: String { rawValue }
    var label: LocalizedStringKey {
        switch self {
        case .workspace: "Document’s workspace folder"
        case .document: "Document’s folder"
        case .home: "Home folder"
        case .folder: "A fixed folder"
        }
    }
}

/// One shell, shown as a tab in a terminal tile. The view is libghostty drawing with Metal in this process
/// (Packages/GhosttyTerminal); the shell is the user's login shell.
@MainActor
final class TerminalSession: Identifiable {
    /// Also the shell's NIB_TERMINAL_ID: Claude Code hooks report under it (AgentStatus), and it survives a restart (TerminalRestore).
    let id: UUID
    let view: GhosttyTerminalView
    let workingDirectory: String
    /// A name the user gave the tab; nil shows what runs in it.
    var tabName = TabName()
    var customName: String? { tabName.text }
    /// Window title set by the shell or the program in it.
    var title: String?
    /// The program asked for attention (bell, or a desktop notification such as Claude Code finishing) while its tab was not being looked at.
    var needsAttention = false

    /// What Claude Code reported about the session in this tab (nil when no Claude Code runs or the hooks are not installed).
    var agent: AgentState?
    /// The session a restored tab was told to resume, until its agent reports. A tab starts when it is first shown: one not
    /// looked at since launch has no agent yet, and was saved without its session at the next quit (12-16).
    var resuming: (id: String, kind: AgentKind)?
    /// The agent session this tab stands for: the live one, else the one it will resume or is resuming. A tab that started
    /// and sits at its prompt failed to resume, and stands for none.
    var agentSession: (id: String, kind: AgentKind)? {
        if let agent, agent.alive { return (agent.sessionID, agent.kind) }
        guard let resuming, !view.hasStarted || runningProgram != nil else { return nil }
        return resuming
    }
    /// The title the agent gave its session (AgentAdapter.lastTitle), and the session it belongs to. The sessions list keeps it.
    var aiTitle: (session: String, title: String)? {
        didSet { if let aiTitle { SessionList.shared.titled(aiTitle.session, aiTitle.title) } }
    }
    /// Shown as a conversation instead of the terminal (ChatView), while Claude Code runs here.
    var showsChat = false
    private(set) lazy var chat = ChatPane(session: self)
    /// Whether the chat was ever shown: asking `chat` makes it.
    private(set) var hasChat = false
    /// What stands in the tile for this tab.
    var shownView: NSView {
        guard showsChat else { return view }
        hasChat = true
        return chat
    }

    /// The keyboard to this tab: its shell, or the chat's input.
    func focus(in window: NSWindow?) {
        if showsChat { chat.model.textView.focus() } else { window?.makeFirstResponder(view) }
    }

    /// Typed in this tab since Claude Code last finished: the copy button at the end of the answer goes away.
    var typedSinceAnswer = false

    init(workingDirectory: String, id: UUID = UUID()) {
        self.id = id
        self.workingDirectory = workingDirectory
        // Claude Code hooks report under NIB_TERMINAL_ID; CLAUDE_CODE_SSE_PORT connects claude to Nib (IDEServer).
        let environment = ["NIB_TERMINAL_ID": id.uuidString, "TERM_PROGRAM": "Nib"].merging(IDEServer.shared.terminalEnvironment) { a, _ in a }
        view = GhosttyTerminalView(launch: .init(command: nil, workingDirectory: workingDirectory, environment: environment),
                                   theme: TerminalStore.theme(), startWhenSized: true)
    }

    /// Shells (and login, which starts them) count as idle; anything else in the foreground is a running program.
    private static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "login", "-zsh", "-bash", "-fish"]

    /// Name of the program running in the foreground (Claude Code shows as "claude"), nil while the shell waits at its prompt.
    var runningProgram: String? {
        guard !view.processHasExited, let pid = view.foregroundProcessIdentifier else { return nil }
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let name = String(cString: buffer)
        return Self.shells.contains(name) ? nil : name
    }

    /// Claude Code runs here and reports to Nib: its session can be shown as a chat.
    var canChat: Bool { agent?.alive == true && agent?.kind == .claude }

    /// Claude Code runs in the foreground (its process is named after its version, "2.1.340").
    var runsClaude: Bool {
        guard let program = runningProgram else { return false }
        return agent?.alive == true || program == "claude" || program.range(of: #"^\d+\.\d+"#, options: .regularExpression) != nil
    }

    /// ⌘V with an image and no text on the clipboard. Claude Code reads the clipboard itself on ⌃V and attaches the image,
    /// as in Terminal.app; anything else gets the path of a PNG copy, as a dropped file would.
    func pasteImage(from pasteboard: NSPasteboard) -> Bool {
        guard pasteboard.canReadObject(forClasses: [NSImage.self], options: nil) else { return false }
        if runsClaude { return view.write(Data([0x16])) }
        guard let file = Self.saveImage(from: pasteboard) else { return false }
        view.pasteText(GhosttyTerminalView.shellEscaped(file.path))
        return true
    }

    /// A PNG copy of the image on the clipboard.
    static func saveImage(from pasteboard: NSPasteboard) -> URL? {
        guard let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
        let folder = Self.pastedImages
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let format = DateFormatter()
        format.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = format.string(from: Date())
        let file = folder.appendingPathComponent("image-\(stamp).png")
        return (try? png.write(to: file)) != nil ? file : nil
    }

    /// Pasted images kept for the programs that read them; cleared after a week.
    nonisolated static let pastedImages = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Nib/Pasted Images", isDirectory: true)

    nonisolated static func clearOldPastedImages() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-7 * 86_400)
        for url in (try? fm.contentsOfDirectory(at: pastedImages, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// The tab's label: the user's name, else the title Claude Code gave the session running here (12-10, as Otty does),
    /// else the running program, else the folder the shell started in.
    var displayName: String {
        if let customName, !customName.isEmpty { return customName }
        if let agent, agent.alive, let aiTitle, aiTitle.session == agent.sessionID, runningProgram != nil { return aiTitle.title }
        if let program = runningProgram {
            return runsClaude ? "claude" : program
        }
        let folder = (workingDirectory as NSString).lastPathComponent
        return workingDirectory == NSHomeDirectory() ? "~" : folder
    }

    /// Ends the shell and whatever runs in it. Claude Code ignores SIGHUP, so leftovers get SIGTERM, then SIGKILL after the grace period.
    func end(synchronously: Bool = false) {
        view.removeFromSuperview()
        view.terminate(reapingAfter: 2, synchronously: synchronously)
    }
}

/// The terminal tabs of one owner (a document tab group or a terminal window).
@MainActor
final class TerminalTabs {
    var sessions: [TerminalSession] = []
    var selected = 0
    var current: TerminalSession? { sessions.indices.contains(selected) ? sessions[selected] : nil }
}

/// Terminals live apart from documents. Each document tab group has one terminal tile with any number of terminal tabs;
/// the tile moves into whichever document tab is shown. When the group's last document closes, its terminals stay:
/// a terminal window takes the group's place, and the next document opened from it takes them back.
/// Nothing here runs until a terminal is first opened.
@MainActor
final class TerminalStore: ObservableObject {
    static let shared = TerminalStore()

    /// Owners whose terminal tile is shown.
    @Published private(set) var openOwners: Set<ObjectIdentifier> = [] {
        didSet { if openOwners.isEmpty != oldValue.isEmpty { watchLabels(openOwners.isEmpty == false) } }
    }
    /// A tab is labelled by the program running in it, which changes without any event: while a terminal is shown, the
    /// labels are read once a second and the bars redrawn only when one changed (12-14: the bar was rebuilt every second
    /// by a TimelineView, whether anything changed or not).
    private var labelTimer: DispatchSourceTimer?
    private var labelKey = ""

    private func watchLabels(_ on: Bool) {
        labelTimer?.cancel()
        labelTimer = nil
        guard on else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { MainActor.assumeIsolated { TerminalStore.shared.refreshLabels() } }
        timer.resume()
        labelTimer = timer
    }

    private func refreshLabels() {
        let key = owners.values.flatMap(\.sessions).map { "\($0.id)=\($0.displayName)" }.joined(separator: "\n")
        guard key != labelKey else { return }
        labelKey = key
        revision &+= 1
    }
    /// The owner whose terminal has the keyboard, for the focus outline.
    @Published private(set) var focusedOwner: ObjectIdentifier?
    /// Bumped on any change to tabs (added, closed, selected, renamed, attention); views read the tabs through the store.
    @Published private(set) var revision = 0
    /// The tab whose name is being edited in place.
    @Published var renaming: UUID?
    private var owners: [ObjectIdentifier: TerminalTabs] = [:]
    /// Owners whose terminal should take the keyboard when it is next placed on screen.
    private var focusPending: Set<ObjectIdentifier> = []
    /// Quitting: closing documents on the way out must not turn them into terminal windows.
    var quitting = false

    private init() {
        watchKeyWindows()
        NotificationCenter.default.addObserver(forName: WindowTabs.groupClosed, object: nil, queue: .main) { note in
            guard let id = note.object as? ObjectIdentifier else { return }
            let frame = note.userInfo?["frame"] as? NSRect
            let tree = note.userInfo?["tree"] as? FileTree
            MainActor.assumeIsolated { TerminalStore.shared.groupClosed(id, frame: frame, tree: tree) }
        }
    }

    /// The owner for a window: its tab group, or the terminal window itself.
    static func owner(of window: NSWindow?) -> ObjectIdentifier? {
        guard let window else { return nil }
        if let window = window as? TerminalWindow { return window.successor ?? ObjectIdentifier(window) }
        return WindowTabs.shared.groupID(of: window) ?? ObjectIdentifier(window)
    }

    /// Every change to the tabs: redraw, and save them for the next launch (TerminalRestore, debounced).
    func changed() {
        revision &+= 1
        TerminalRestore.scheduleSave()
    }

    // MARK: Reading

    func isOpen(_ window: NSWindow?) -> Bool {
        guard let id = Self.owner(of: window) else { return false }
        return openOwners.contains(id)
    }

    func isFocused(_ window: NSWindow?) -> Bool {
        guard let id = Self.owner(of: window) else { return false }
        return focusedOwner == id
    }

    func tabs(of window: NSWindow?) -> [TerminalSession] {
        Self.owner(of: window).flatMap { owners[$0]?.sessions } ?? []
    }

    func selected(in window: NSWindow?) -> TerminalSession? {
        Self.owner(of: window).flatMap { owners[$0]?.current }
    }

    /// Whether the terminal placed on screen now should take the keyboard (asked once per opening).
    func takeFocusRequest(_ window: NSWindow) -> Bool {
        guard let id = Self.owner(of: window) else { return false }
        return focusPending.remove(id) != nil
    }

    /// Running programs in every terminal, for the quit confirmation.
    var runningPrograms: [String] { owners.values.flatMap(\.sessions).compactMap(\.runningProgram) }

    func runningPrograms(in window: NSWindow) -> [String] {
        tabs(of: window).compactMap(\.runningProgram)
    }

    /// Whether the terminal of this window has the keyboard: the terminal commands (new tab, close tab, switch) then act on it.
    static func terminalHasKeyboard(_ window: NSWindow?) -> Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        if responder is GhosttyTerminalView { return true }
        // Anything in the chat: its box, its page (a web view hands the keyboard to a view inside it), the side chat's field.
        var view = responder.superview
        while let next = view, !(next is ChatPane) { view = next.superview }
        return view != nil
    }

    /// Shows a tab running Claude Code as a conversation, or as the terminal it runs in.
    func showChat(_ on: Bool, in session: TerminalSession) {
        guard session.showsChat != on, !on || session.canChat, let id = owner(of: session) else { return }
        session.showsChat = on
        if on, session.hasChat { session.chat.model.answered() }
        if owners[id]?.current === session { focusPending.insert(id) }
        changed()
    }

    func toggleChat(in window: NSWindow?) {
        guard let session = selected(in: window), session.showsChat || session.canChat else { NSSound.beep(); return }
        // As left last time: the next session of Claude Code opens the same way.
        UserDefaults.standard.set(!session.showsChat, forKey: "chatView")
        showChat(!session.showsChat, in: session)
    }

    // MARK: Showing

    /// ⌃`: closed → open it and type there; open but the document has the keyboard → type in the terminal; typing in the terminal → hide it.
    /// Hiding keeps the shells running; they stop drawing while hidden.
    func toggle(_ window: NSWindow?) {
        guard let window, let id = Self.owner(of: window) else { return }
        if !openOwners.contains(id) {
            focusPending.insert(id)
            openOwners.insert(id)
        } else if let session = owners[id]?.current, !Self.terminalHasKeyboard(window) {
            session.focus(in: window)
        } else {
            hide(window)
        }
    }

    /// Shows the terminal if it is hidden, and types in it; nothing when it is already shown.
    func show(_ window: NSWindow?) {
        guard let window, let id = Self.owner(of: window), !openOwners.contains(id) else { return }
        focusPending.insert(id)
        openOwners.insert(id)
    }

    func hide(_ window: NSWindow?) {
        // The workspace window (no document) hides its terminal too (12-11: ⌃` did nothing there): its shells keep running,
        // and the empty document area offers to bring it back.
        guard let window, let id = Self.owner(of: window) else { return }
        openOwners.remove(id)
        // Back to the document, so typing goes on where it was.
        if let editor = window.contentView?.firstDescendant(of: EditorWebView.self) { window.makeFirstResponder(editor) } else { window.makeFirstResponder(nil) }
    }

    /// The tab on screen, with a first one started if there is none yet.
    func currentSession(for window: NSWindow) -> TerminalSession {
        let id = Self.owner(of: window) ?? ObjectIdentifier(window)
        if let session = owners[id]?.current { return session }
        let session = addSession(to: id, workingDirectory: Self.workingDirectory(for: window))
        // Called while a view updates: tell the tab bar after this update, not during it.
        DispatchQueue.main.async { self.changed() }
        return session
    }

    // MARK: Tabs

    /// New terminal tab, shown and typed in. Opens the tile if it was hidden.
    func newTab(in window: NSWindow?) {
        guard let window, let id = Self.owner(of: window) else { return }
        let directory = owners[id]?.current.flatMap { Self.currentDirectory(of: $0) } ?? Self.workingDirectory(for: window)
        _ = addSession(to: id, workingDirectory: directory)
        focusPending.insert(id)
        openOwners.insert(id)
        changed()
    }

    /// A new tab started in this folder, in the window's terminal (shown if hidden) or in a new terminal window when there
    /// is no window: the sessions list resumes a session here (SessionList).
    func openTab(in window: NSWindow?, directory: String) -> TerminalSession? {
        let target: NSWindow
        if let window, Self.owner(of: window) != nil { target = window } else { target = TerminalWindow.make(frame: nil); target.makeKeyAndOrderFront(nil) }
        guard let id = Self.owner(of: target) else { return nil }
        let session = addSession(to: id, workingDirectory: directory)
        focusPending.insert(id)
        openOwners.insert(id)
        changed()
        return session
    }

    /// The tab where an agent session runs now, by the agent's session id.
    func session(running sessionID: String) -> TerminalSession? {
        owners.values.lazy.flatMap(\.sessions).first { $0.agentSession?.id == sessionID }
    }

    var allSessions: [TerminalSession] { owners.values.flatMap(\.sessions) }

    /// The agent sessions alive in some tab, or about to be resumed in one.
    var liveSessionIDs: [String] {
        owners.values.flatMap(\.sessions).compactMap { $0.agentSession?.id }
    }

    func select(_ session: TerminalSession, in window: NSWindow?) {
        guard let id = Self.owner(of: window), let tabs = owners[id], let index = tabs.sessions.firstIndex(where: { $0 === session }) else { return }
        tabs.selected = index
        session.needsAttention = false
        focusPending.insert(id)
        changed()
    }

    /// Next (+1) or previous (-1) tab, wrapping around.
    func selectAdjacent(_ offset: Int, in window: NSWindow?) {
        guard let id = Self.owner(of: window), let tabs = owners[id], tabs.sessions.count > 1 else { return }
        let count = tabs.sessions.count
        select(tabs.sessions[(tabs.selected + offset + count) % count], in: window)
    }

    /// ⌘1 to ⌘8 by position, ⌘9 the last tab, as for document tabs (CommandHint.number).
    func select(number: Int, in window: NSWindow?) {
        guard let id = Self.owner(of: window), let tabs = owners[id], !tabs.sessions.isEmpty else { return }
        let index = number == 9 ? tabs.sessions.count - 1 : number - 1
        guard tabs.sessions.indices.contains(index) else { return }
        select(tabs.sessions[index], in: window)
        tabs.sessions[index].focus(in: window)
    }

    /// Dragging a tab along the bar: it takes this position, and the selected tab stays selected.
    func move(_ session: TerminalSession, to index: Int, in window: NSWindow?) {
        guard let id = Self.owner(of: window), let tabs = owners[id],
              let from = tabs.sessions.firstIndex(where: { $0 === session }) else { return }
        let to = min(max(index, 0), tabs.sessions.count - 1)
        guard from != to else { return }
        let current = tabs.current
        tabs.sessions.insert(tabs.sessions.remove(at: from), at: to)
        if let current, let selected = tabs.sessions.firstIndex(where: { $0 === current }) { tabs.selected = selected }
        changed()
    }

    /// A block was copied from the keyboard: the copy button shows its check mark. Object: the session.
    static let blockCopied = Notification.Name("NibAnswerBlockCopied")

    /// Copies the last quote or code block of the last answer in the window's selected tab. Beeps when there is none, rather
    /// than copying something else.
    func copyLastBlock(in window: NSWindow?) {
        guard let session = selected(in: window) else { NSSound.beep(); return }
        lastAnswer(of: session) { text in
            guard let block = text.flatMap({ AnswerBlock.blocks(in: $0).last }) else { NSSound.beep(); return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(block.text, forType: .string)
            NotificationCenter.default.post(name: Self.blockCopied, object: session)
        }
    }

    /// Claude Code's last answer in this tab, read from its transcript off the main thread: a long session's file runs to
    /// tens of megabytes.
    func lastAnswer(of session: TerminalSession, done: @escaping @MainActor (String?) -> Void) {
        guard let agent = session.agent else { done(nil); return }
        let adapter = Agents.adapter(agent.kind)
        DispatchQueue.global(qos: .userInitiated).async {
            let text = adapter.transcriptFile(sessionID: agent.sessionID, reported: agent.transcript)
                .flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
                .flatMap(adapter.lastAnswer)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(text) } }
        }
    }

    /// A key typed into a terminal (no ⌘): the copy button over the last answer is put away until the next answer.
    func typed(in window: NSWindow?) {
        guard let session = selected(in: window), !session.typedSinceAnswer,
              session.agent?.phase == .finished || session.agent?.phase == .waiting else { return }
        session.typedSinceAnswer = true
        changed()
    }

    private var pendingRename: DispatchWorkItem?
    private var keySince: [ObjectIdentifier: Date] = [:]

    /// A click on a terminal tab, as Finder treats a click on a file name: an unselected tab is selected; the selected one,
    /// clicked once in a window that was already in front, turns into a rename box after a double-click interval with no
    /// second click. A double-click, another click, or the window going to the back cancels it.
    func click(_ session: TerminalSession, in window: NSWindow?) {
        pendingRename?.cancel()
        pendingRename = nil
        guard let window else { return }
        let clicks = NSApp.currentEvent.clickCountIfMouse
        guard session === selected(in: window) else {
            if clicks == 1 { select(session, in: window) }
            return
        }
        session.focus(in: window)
        let since = keySince[ObjectIdentifier(window)] ?? .distantPast
        guard clicks == 1, renaming == nil, window.isKeyWindow, Date().timeIntervalSince(since) > 0.3 else { return }
        let work = DispatchWorkItem { [weak self, weak session, weak window] in
            guard let self, let session, let window, window.isKeyWindow else { return }
            self.renaming = session.id
        }
        pendingRename = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }

    /// When each window last came to the front: the click that brings it there does not rename.
    private func watchKeyWindows() {
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated { TerminalStore.shared.keySince[ObjectIdentifier(window)] = Date() }
        }
    }

    func rename(_ session: TerminalSession, to name: String) {
        SessionList.shared.renameTab(session, to: name)
        changed()
    }

    /// Close a tab, asking first in a sheet while a program still runs in it.
    func close(_ session: TerminalSession, in window: NSWindow?) {
        guard let window else { return }
        if let program = session.runningProgram {
            TerminalGuard.askInSheet(window, message: TerminalGuard.runningMessage([program])) { [weak self] in
                self?.remove(session)
            }
        } else {
            remove(session)
        }
    }

    func closeOthers(keeping session: TerminalSession, in window: NSWindow?) {
        guard let window else { return }
        let others = tabs(of: window).filter { $0 !== session }
        let running = others.compactMap(\.runningProgram)
        let action = { [weak self] in
            guard let self else { return }
            for other in others { self.remove(other) }
            self.select(session, in: window)
        }
        if running.isEmpty { action() } else { TerminalGuard.askInSheet(window, message: TerminalGuard.runningMessage(running), then: action) }
    }

    private func addSession(to id: ObjectIdentifier, workingDirectory: String, sessionID: UUID = UUID()) -> TerminalSession {
        let tabs = owners[id] ?? TerminalTabs()
        owners[id] = tabs
        let session = TerminalSession(workingDirectory: workingDirectory, id: sessionID)
        if owners.values.allSatisfy({ $0.sessions.isEmpty }) { DispatchQueue.global(qos: .utility).async { TerminalSession.clearOldPastedImages() } }
        session.view.onExit = { [weak self, weak session] _ in
            guard let self, let session else { return }
            self.remove(session)
        }
        // The title is only the tab's tooltip, read on the bar's 1 s refresh. Claude Code animates a spinner in it many times a
        // second while it works, and each change used to bump the revision: every window's tiles, tab bars and bells redrew (12-10).
        session.view.onTitle = { [weak self, weak session] title in
            guard let session else { return }
            session.title = title
            // Agents that name the session only in the title (Codex): kept like a transcript title, so the name stays while
            // the title says something else for a moment (an approval asked).
            if let agent = session.agent, agent.alive, let name = Agents.adapter(agent.kind).sessionTitle(fromTerminalTitle: title),
               session.aiTitle?.session != agent.sessionID || session.aiTitle?.title != name {
                session.aiTitle = (agent.sessionID, name)
            }
            self?.settleIfIdle(session)
        }
        session.view.onFocusChange = { [weak self, weak session] focused in
            guard let self, let session, let owner = self.owner(of: session) else { return }
            if focused {
                self.focusedOwner = owner
                if session.needsAttention { session.needsAttention = false; self.changed() }
            } else if self.focusedOwner == owner {
                self.focusedOwner = nil
            }
        }
        let attention = { [weak self, weak session] in
            guard let self, let session, !(self.isVisibleAndFocused(session)) else { return }
            session.needsAttention = true
            self.changed()
        }
        session.view.onPasteWithoutText = { [weak session] pasteboard in session?.pasteImage(from: pasteboard) ?? false }
        session.view.onPlainClick = { [weak session] click in session.flatMap { QuickView.action(for: click, in: $0) } }
        session.view.onBell = { attention() }
        session.view.onNotification = { _, _ in attention() }
        tabs.sessions.append(session)
        tabs.selected = tabs.sessions.count - 1
        NibApp.log("terminal: session started (\(tabs.sessions.count) in owner)")
        return session
    }

    private func owner(of session: TerminalSession) -> ObjectIdentifier? {
        owners.first { $0.value.sessions.contains { $0 === session } }?.key
    }

    private func isVisibleAndFocused(_ session: TerminalSession) -> Bool {
        guard let window = session.shownView.window else { return false }
        return window.isKeyWindow && Self.terminalHasKeyboard(window)
    }

    /// A tab goes (closed, or its shell exited). The last tab of a document group hides the tile; the last of a terminal window closes it.
    private func remove(_ session: TerminalSession) {
        guard let id = owner(of: session), let tabs = owners[id], let index = tabs.sessions.firstIndex(where: { $0 === session }) else { return }
        let hadKeyboard = Self.terminalHasKeyboard(session.shownView.window)
        if session.hasChat { session.chat.removeFromSuperview() }
        tabs.sessions.remove(at: index)
        session.end()
        AgentStatus.forget(session.id)
        if tabs.sessions.isEmpty {
            owners[id] = nil
            openOwners.remove(id)
            if focusedOwner == id { focusedOwner = nil }
            // A terminal window with a workspace stays as the workspace window; without one there is nothing left to show.
            if AppSettings.shared.workspaceFolders.isEmpty,
               let window = TerminalWindow.all.first(where: { ObjectIdentifier($0) == id }) { window.closeWithoutAsking() }
        } else {
            tabs.selected = min(index, tabs.sessions.count - 1)
            if hadKeyboard { focusPending.insert(id) }
        }
        changed()
    }

    // MARK: Owners

    /// Hand all terminals to a new owner: from a closing document group to a terminal window, or from a terminal window to the group of the document opened in it.
    func transfer(from old: ObjectIdentifier, to new: ObjectIdentifier) {
        guard let tabs = owners.removeValue(forKey: old) else { return }
        owners[new] = tabs
        if openOwners.remove(old) != nil { openOwners.insert(new) }
        if focusedOwner == old { focusedOwner = new }
        focusPending.insert(new)
        changed()
    }

    /// A document group closed its last tab. Live terminals are kept in a terminal window at the same place.
    /// With no terminal but a workspace, the window stays as the workspace window: the workspace is the user's folders and
    /// stays on screen whatever is open, as VS Code keeps its explorer when the last editor closes (12-10).
    private func groupClosed(_ id: ObjectIdentifier, frame: NSRect?, tree: FileTree?) {
        guard let tabs = owners[id], !tabs.sessions.isEmpty else {
            openOwners.remove(id)
            if !quitting, !WindowTabs.shared.quitting, !AppSettings.shared.workspaceFolders.isEmpty {
                TerminalWindow.make(frame: frame, tree: tree).makeKeyAndOrderFront(nil)
            }
            return
        }
        if quitting {
            owners[id] = nil
            openOwners.remove(id)
            tabs.sessions.forEach { $0.end() }
            return
        }
        let window = TerminalWindow.make(frame: frame, tree: tree)
        transfer(from: id, to: ObjectIdentifier(window))
        openOwners.insert(ObjectIdentifier(window))
        window.makeKeyAndOrderFront(nil)
    }

    /// The terminal window is closing (after its own confirmation): its shells go with it.
    func windowClosed(_ window: TerminalWindow) {
        let id = ObjectIdentifier(window)
        openOwners.remove(id)
        if focusedOwner == id { focusedOwner = nil }
        owners.removeValue(forKey: id)?.sessions.forEach { $0.end() }
        changed()
    }

    /// Terminal › New Terminal Window.
    func newWindow() {
        let window = TerminalWindow.make(frame: nil)
        let id = ObjectIdentifier(window)
        openOwners.insert(id)
        focusPending.insert(id)
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: Saving and restoring

    /// The tabs as saved for the next launch: per owner, in the order the owners were made, the window shown first.
    func snapshot() -> [TerminalRestore.Owner] {
        let ordered = owners.keys.sorted { a, b in a == focusedOwner && b != focusedOwner }
        return ordered.compactMap { id in
            guard let tabs = owners[id], !tabs.sessions.isEmpty else { return nil }
            return TerminalRestore.Owner(
                open: openOwners.contains(id),
                selected: tabs.selected,
                tabs: tabs.sessions.map { session in
                    TerminalRestore.Tab(id: session.id, name: session.tabName.text, nameSession: session.tabName.session,
                                        directory: Self.currentDirectory(of: session) ?? session.workingDirectory,
                                        claudeSession: session.agentSession?.id,
                                        agent: session.agentSession?.kind)
                })
        }
    }

    /// Bring saved tabs back: the first owner into this document window's group (or a terminal window when there is none),
    /// the others into terminal windows. A tab whose Claude Code session was alive resumes it.
    /// All saved tabs go into one window (12-10): the frontmost document window, else one terminal window. Documents are
    /// not reopened at launch unless window restoration is on, so each group saved beyond the first used to come back as
    /// a terminal window of its own, beside the Untitled document macOS opens: two windows where one was expected.
    func restore(_ saved: [TerminalRestore.Owner], into window: NSWindow?) {
        let owners = saved.filter { !$0.tabs.isEmpty }
        guard let first = owners.first else { return }
        let target: NSWindow
        if let window { target = window } else { target = TerminalWindow.make(frame: nil); target.makeKeyAndOrderFront(nil) }
        guard let id = Self.owner(of: target) else { return }
        for tab in owners.flatMap(\.tabs) {
            let directory = FileManager.default.fileExists(atPath: tab.directory) ? tab.directory : NSHomeDirectory()
            let session = addSession(to: id, workingDirectory: directory, sessionID: tab.id)
            session.tabName = TabName(text: tab.name, session: tab.nameSession)
            if let resumed = tab.claudeSession { session.resuming = (resumed, tab.agent ?? .claude) }
            SessionList.shared.restored(session)
            if let resumed = tab.claudeSession, let command = Agents.adapter(tab.agent ?? .claude).resumeCommand(sessionID: resumed) {
                session.view.sendText(command)
                session.view.pressReturn()
            }
        }
        self.owners[id]?.selected = min(first.selected, first.tabs.count - 1)
        if owners.contains(where: \.open) || target is TerminalWindow { openOwners.insert(id) }
        changed()
    }

    /// A hook reported on the Claude Code session running in a tab (AgentStatus).
    func agentChanged(_ terminalID: UUID, _ state: AgentState) {
        guard let session = owners.values.lazy.flatMap(\.sessions).first(where: { $0.id == terminalID }) else { return }
        SessionList.shared.agentChanged(session, from: session.agent, to: state)
        // "Waiting for input" a minute after an answer (idle_prompt) does not replace "finished": the inbox keeps saying
        // what happened last, with its background tasks.
        if state.phase == .waiting, state.alive, let previous = session.agent, previous.phase == .finished || previous.phase == .failed,
           previous.sessionID == state.sessionID { return }
        let before = (session.agent, session.needsAttention)
        // A new answer, or a session (re)started at its prompt (Nib relaunched, claude --resume): the copy button comes back.
        if state.phase == .finished, before.0?.phase != .finished { session.typedSinceAnswer = false }
        if state.phase == .waiting, before.0?.sessionID != state.sessionID { session.typedSinceAnswer = false }
        session.agent = state
        session.resuming = nil
        followChat(session, from: before.0)
        AgentDetails.shared.set(session.id, state.detail)
        // Claude Code writes and rewrites the title as the conversation goes: look again when a turn starts or ends.
        if state.alive, before.0?.sessionID != state.sessionID || before.0?.phase != state.phase { refreshTitle(of: session) }
        defer {
            // PostToolUse arrives after every tool call with nothing new to show: redraw only when something shown changed.
            if !Self.sameShown(before.0, state) || before.1 != session.needsAttention { changed() }
        }
        // Needs approval, finished or failed while you look elsewhere: unread in the inbox (cleared when the tab gets the keyboard).
        switch state.phase {
        case .needsApproval, .finished, .failed: if !isVisibleAndFocused(session) { session.needsAttention = true }
        case .working: session.needsAttention = false; settleIfIdle(session)
        case .waiting: break
        }
    }

    /// The chat goes with Claude Code: back to the shell once it exits (/clear ends one session and starts the next), and
    /// back to the chat when what was asked in the terminal is answered.
    private func followChat(_ session: TerminalSession, from before: AgentState?) {
        if !session.showsChat, before?.alive != true, session.canChat, UserDefaults.standard.bool(forKey: "chatView") { showChat(true, in: session) }
        if session.showsChat, session.agent?.alive == false {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak session] in
                guard let session, session.agent?.alive == false else { return }
                self?.showChat(false, in: session)
            }
        }
        if !session.showsChat, session.hasChat, session.chat.model.returnsAfterAnswer, before?.phase == .needsApproval,
           session.agent?.phase != .needsApproval { showChat(true, in: session) }
    }

    /// A turn the user interrupted (Esc) reports nothing through the hooks: the tab kept turning "working" for good (12-11).
    /// The agent's terminal title says it is back at its prompt; if it still says so a moment later (not a blink between
    /// two steps), the turn is over and the session waits for input.
    private func settleIfIdle(_ session: TerminalSession) {
        guard Self.idleWhileWorking(session), let id = session.agent?.sessionID else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak session] in
            guard let self, let session, Self.idleWhileWorking(session), var state = session.agent, state.sessionID == id else { return }
            state.phase = .waiting
            state.updated = Date()
            session.agent = state
            AgentDetails.shared.set(session.id, nil)
            self.changed()
        }
    }

    private static func idleWhileWorking(_ session: TerminalSession) -> Bool {
        guard let agent = session.agent, agent.alive, agent.phase == .working, let title = session.title else { return false }
        return Agents.adapter(agent.kind).isIdleTitle(title)
    }

    /// Reads the session's latest title off the main thread and relabels the tab if it changed; and its last answer, for
    /// the inbox, when the agent reported none (a session resumed at launch).
    private func refreshTitle(of session: TerminalSession) {
        guard let agent = session.agent else { return }
        let id = agent.sessionID, reported = agent.transcript, adapter = Agents.adapter(agent.kind), phase = agent.phase
        let wantsAnswer = agent.detail == nil && (phase == .waiting || phase == .finished)
        DispatchQueue.global(qos: .utility).async {
            let transcript = adapter.transcriptFile(sessionID: id, reported: reported)
                .flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
            let title = transcript.flatMap(adapter.lastTitle)
            let answer = wantsAnswer ? transcript.flatMap(adapter.lastAnswer).flatMap(AgentDetail.plain) : nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let answer, session.agent?.sessionID == id, session.agent?.phase == phase, AgentDetails.shared.lines[session.id] == nil {
                        AgentDetails.shared.set(session.id, answer)
                    }
                    guard let title, session.agent?.sessionID == id,
                          session.aiTitle?.session != id || session.aiTitle?.title != title else { return }
                    session.aiTitle = (id, title)
                    TerminalStore.shared.changed()
                }
            }
        }
    }

    /// What the tab bar and the inbox show of a state; the time stamp alone does not count.
    private static func sameShown(_ a: AgentState?, _ b: AgentState) -> Bool {
        guard let a else { return false }
        return a.kind == b.kind && a.sessionID == b.sessionID && a.phase == b.phase && a.alive == b.alive && a.approval == b.approval
            && a.backgroundTasks == b.backgroundTasks && a.transcript == b.transcript
    }

    // MARK: Inbox

    /// One terminal tab running Claude Code, as the inbox lists it.
    struct InboxItem: Identifiable {
        let session: TerminalSession
        let state: AgentState
        let id: UUID
        let unread: Bool
    }

    /// Every tab where Claude Code has run, across windows, most recent first.
    var inbox: [InboxItem] {
        owners.values.flatMap(\.sessions).compactMap { session in
            session.agent.map { InboxItem(session: session, state: $0, id: session.id,
                                           unread: session.needsAttention || $0.phase == .needsApproval) }
        }
        .sorted { $0.state.updated > $1.state.updated }
    }

    /// Tabs waiting for you: approval asked, or finished or failed unread. The bell's badge.
    var inboxCount: Int { inbox.filter(\.unread).count }

    /// Go to a tab from the inbox: its window and document tab to the front, the terminal shown, the tab selected and typed in.
    func reveal(_ session: TerminalSession) {
        guard let id = owner(of: session) else { return }
        // Not through NSApp.windows and owner(of:): a terminal window whose place a document group took answers with that
        // group's id, and brought back it covered the document with a blank terminal (12-23).
        let window = TerminalWindow.all.first { ObjectIdentifier($0) == id }
            ?? WindowTabs.shared.groups.first { ObjectIdentifier($0) == id }?.window
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        openOwners.insert(id)
        select(session, in: window)
    }


    /// App quit: end every shell before the process goes, waiting here (an async reap would never run).
    func endAll() {
        for session in owners.values.flatMap(\.sessions) { session.end(synchronously: true) }
        owners.removeAll()
    }

    /// Colours and font follow Nib's theme and appearance; called when either changes.
    func refreshTheme() {
        let all = owners.values.flatMap(\.sessions)
        guard !all.isEmpty else { return }
        let theme = Self.theme()
        for session in all {
            session.view.setTheme(theme)
            if session.hasChat { session.chat.model.applySettings() }
        }
    }

    /// A new tab starts where the current tab's shell is now (its foreground process's directory), else where that tab started.
    static func currentDirectory(of session: TerminalSession) -> String? {
        guard let pid = session.view.foregroundProcessIdentifier else { return session.workingDirectory }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return session.workingDirectory }
        let path = withUnsafePointer(to: info.pvi_cdir.vip_path) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
        return path.isEmpty ? session.workingDirectory : path
    }

    /// Where a new tab starts, by Settings › Terminal. Default: the workspace folder that holds the document, else the
    /// document's folder, else the first workspace folder, else home. A fixed folder that no longer exists falls back to that.
    static func workingDirectory(for window: NSWindow) -> String {
        let settings = AppSettings.shared
        let folders = settings.workspaceFolders
        let file = WindowTabs.shared.selectedDocument(in: window)?.fileURL
        switch settings.terminalStart {
        case .home: return NSHomeDirectory()
        case .folder where FileManager.default.fileExists(atPath: settings.terminalStartFolder): return settings.terminalStartFolder
        case .document where file != nil: return file!.deletingLastPathComponent().path
        default: break
        }
        if let file {
            let path = file.path
            if let root = folders.filter({ path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }).max(by: { $0.count < $1.count }) { return root }
            return file.deletingLastPathComponent().path
        }
        return folders.first ?? NSHomeDirectory()
    }

    // MARK: - Theme

    static func theme() -> GhosttyTheme {
        let settings = AppSettings.shared
        var background = settings.chromeColor
        var foreground = NSColor.textColor
        var dark = false
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            background = background.usingColorSpace(.sRGB) ?? background
            foreground = foreground.usingColorSpace(.sRGB) ?? foreground
        }
        dark = background.luminance < 0.4
        var colors = dark ? darkPalette : lightPalette
        colors["background"] = background.hex
        // Otty's own colours (Ayu Light #5c6166, Nord #f1f6ff), measured from its config (12-10): the darker grey and the
        // thickening made the same Menlo 14 read heavier, and so larger, than in Otty.
        colors["foreground"] = dark ? "#f1f6ff" : "#5c6166"
        colors["cursor"] = (NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue).hex
        // Padding comes from the tile (TerminalTile), not from Ghostty: a surface keeps the padding it was created with.
        // Scrollback per tab from Settings (12-14): Ghostty's default of 10 MB a tab added up with a few tabs of agent output.
        let scrollback = Int(settings.terminalScrollback * 1_000_000)
        return GhosttyTheme(colors: colors, extraConfig: fontConfig() + ["cursor-style = block", "cursor-style-blink = false", "scrollback-limit = \(scrollback)",
                                                                     // Images a program draws (kitty graphics): Ghostty keeps up to 320 MB per screen by default.
                                                                     "image-storage-limit = 32000000"])
    }

    /// The terminal font, matched to Otty's (12-09, side by side): Menlo at 14 pt, 20% more line height, macOS's own
    /// blending, light thickening; Chinese from the system fallback, which Ghostty sizes to the Latin letters, so Chinese
    /// characters keep a little air between them as they do in Otty. Before: bundled JetBrains Mono with cells 8% narrower
    /// to pack Chinese tight, which read rougher and unlike Otty. Family and size come from Settings › Terminal (12-10); Menlo stays as the fallback.
    /// `font-family = ""` first clears the list (every font-family line adds a fallback).
    private static func fontConfig() -> [String] {
        let settings = AppSettings.shared
        let size = Int(min(max(settings.terminalFontSize, AppSettings.terminalFontSizeRange.lowerBound), AppSettings.terminalFontSizeRange.upperBound))
        // font-style picks the family's face for regular text by its style name (Settings › Terminal › Weight, 12-16).
        // Only a face the family has: an unknown style name would make Ghostty pass the family over.
        let hasFace = AppSettings.terminalWeights(of: settings.terminalFont).contains { $0.style == settings.terminalFontWeight }
        let weight = settings.terminalFontWeight.isEmpty || !hasFace ? [] : ["font-style = \"\(settings.terminalFontWeight)\""]
        return ["font-family = \"\"", "font-family = \"\(settings.terminalFont)\"", "font-family = Menlo"] + weight +
               ["font-size = \(size)", "adjust-cell-height = 20%", "alpha-blending = native",
                // Light thickening kept (12-10): without it, with Otty's lighter grey, the text read too thin.
                // Ghostty draws thinner than Terminal.app; full strength (255) read heavy and blurred, 50 evens the strokes out.
                "font-thicken = true", "font-thicken-strength = 50",
                // Chinese in PingFang SC. Left to the system, Menlo's fallback picked a font with Japanese glyph forms
                // and punctuation set in the middle of the cell (12-09). A codepoint map keeps Ghostty's fallback sizing.
                "font-codepoint-map = \(cjkRanges)=PingFang SC"]
    }

    /// CJK ideographs (with extension A and compatibility), CJK punctuation, full-width forms.
    private static let cjkRanges = "U+3000-U+303F,U+3400-U+4DBF,U+4E00-U+9FFF,U+F900-U+FAFF,U+FF00-U+FFEF"

    /// Nord (Otty's dark theme here).
    private static let darkPalette: [String: String] = [
        "selectionBackground": "#434c5e",
        "black": "#3b4252", "red": "#bf616a", "green": "#a3be8c", "yellow": "#ebcb8b",
        "blue": "#81a1c1", "magenta": "#b48ead", "cyan": "#88c0d0", "white": "#e5e9f0",
        "brightBlack": "#4c566a", "brightRed": "#bf616a", "brightGreen": "#a3be8c", "brightYellow": "#ebcb8b",
        "brightBlue": "#81a1c1", "brightMagenta": "#b48ead", "brightCyan": "#8fbcbb", "brightWhite": "#eceff4",
    ]

    /// Ayu Light (Otty's light theme here): softer colours that sit well on a light page.
    private static let lightPalette: [String: String] = [
        "selectionBackground": "#cfe0f3",
        "black": "#010101", "red": "#e7666a", "green": "#80ab24", "yellow": "#eba54d",
        "blue": "#4196df", "magenta": "#9870c3", "cyan": "#51b891", "white": "#c1c1c1",
        "brightBlack": "#343434", "brightRed": "#ee9295", "brightGreen": "#9fd32f", "brightYellow": "#f0bc7b",
        "brightBlue": "#6daee6", "brightMagenta": "#b294d2", "brightCyan": "#75c7a8", "brightWhite": "#dbdbdb",
    ]
}


private extension NSColor {
    var hex: String {
        let c = usingColorSpace(.sRGB) ?? self
        return String(format: "#%02x%02x%02x", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
    }

    var luminance: Double {
        let c = usingColorSpace(.sRGB) ?? self
        return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
    }
}

extension NSView {
    func firstDescendant<T: NSView>(of type: T.Type) -> T? {
        for sub in subviews {
            if let match = sub as? T { return match }
            if let match = sub.firstDescendant(of: type) { return match }
        }
        return nil
    }
}


/// Terminal keys. ⌃` and ⇧⌃` are matched by key position, not by the character: with a Chinese input source the ` key types "·",
/// so a menu key equivalent never matched (12-09). While a terminal has the keyboard, the document tab commands act on terminal tabs
/// instead: New Tab (⌘T) and New (⌘N) open a terminal tab, ⌘W closes the terminal tab (not the document), Show Previous/Next Tab and ⌃⇥ switch.
/// A local monitor sees keys before the input method and before the menus.
@MainActor
enum TerminalKeys {
    private static var monitor: Any?
    private static let graveKeyCode: UInt16 = 50

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let keyCode = event.keyCode
            let pressed = Shortcut(event: event)
            let handled = MainActor.assumeIsolated {
                let handled = handle(keyCode: keyCode, mods: mods, pressed: pressed)
                if !handled, !mods.contains(.command), TerminalStore.terminalHasKeyboard(NSApp.keyWindow) {
                    TerminalStore.shared.typed(in: NSApp.keyWindow)
                }
                return handled
            }
            return handled ? nil : event
        }
    }

    /// ⌘B shows or hides the sidebar (12-10), as in VS Code, except while typing in Editing or Source mode, where it stays bold.
    private static func toggleSidebar(in window: NSWindow?) -> Bool {
        if window is TerminalWindow { AppSettings.shared.showSidebar.toggle(); return true }
        guard let window,
              let editor = window.contentView?.firstDescendant(of: EditorWebView.self),
              let controller = editor.target?.controller else { return false }
        if controller.mode != .read, let responder = window.firstResponder as? NSView, responder.isDescendant(of: editor) { return false }
        controller.toggleSidebar()
        return true
    }

    private static func handle(keyCode: UInt16, mods: NSEvent.ModifierFlags, pressed: Shortcut?) -> Bool {
        let store = ShortcutStore.shared
        let terminals = TerminalStore.shared
        var window = NSApp.keyWindow
        if let quickView = window as? QuickView {
            if quickView.handle(pressed, keyCode: keyCode) { return true }
            guard keyCode == graveKeyCode, !mods.isDisjoint(with: .control) else { return false }
            // The terminal keys mean the window below.
            window = quickView.parent
            quickView.close()
        }
        if keyCode == graveKeyCode {
            if mods == .control, store.current("Show Terminal") == Shortcut("^`") { terminals.toggle(window); return true }
            if mods == [.control, .shift], store.current("New Terminal Tab") == Shortcut("$^`") { terminals.newTab(in: window); return true }
        }
        // ⌘W leaves a pinned tab open, as VS Code does by default; close it from its menu, or unpin it first.
        if pressed == Shortcut("@w"), !TerminalStore.terminalHasKeyboard(window), let window, WindowTabs.shared.isPinned(window: window) {
            NSSound.beep()
            return true
        }
        if pressed == Shortcut("@b"), toggleSidebar(in: window) { return true }
        // ⌃⇥ and ⌃⇧⇥ switch document tabs too, as in browsers; left to the web view they moved nothing (12-23).
        if !TerminalStore.terminalHasKeyboard(window), window is GroupWindow, let pressed {
            if pressed == Shortcut("^\t") { WindowTabs.shared.selectAdjacent(1); return true }
            if pressed == Shortcut("$^\t") { WindowTabs.shared.selectAdjacent(-1); return true }
        }
        guard TerminalStore.terminalHasKeyboard(window), let pressed else { return false }
        // ⌘T and ⌘N follow the keyboard (12-09): in the terminal both open a terminal tab, as both open a document tab in a document.
        if pressed == store.current("New Tab") || pressed == Shortcut("@n") { terminals.newTab(in: window); return true }
        if pressed == Shortcut("@w"), let session = terminals.selected(in: window) { terminals.close(session, in: window); return true }
        if pressed == store.current("Show Next Tab") || pressed == Shortcut("^\t") { terminals.selectAdjacent(1, in: window); return true }
        if pressed == store.current("Show Previous Tab") || pressed == Shortcut("$^\t") { terminals.selectAdjacent(-1, in: window); return true }
        // ⌘1 to ⌘9 switch terminal tabs while the terminal has the keyboard, document tabs otherwise (12-10).
        if pressed.modifiers == .command, let number = Int(pressed.key), (1...9).contains(number) {
            terminals.select(number: number, in: window)
            return true
        }
        return false
    }
}

@MainActor
enum TerminalGuard {
    static func runningMessage(_ programs: [String]) -> String {
        programs.count == 1
            ? String(format: String(localized: "“%@” is still running in the terminal."), programs[0])
            : String(format: String(localized: "%lld programs are still running in terminals."), programs.count)
    }

    /// Quitting ends every shell: ask first while a program (Claude Code mid-task) still runs in one. Not when the quit
    /// is for a reinstall (scripts/install.sh leaves a marker file, 12-15): the sessions are recorded for Resume all instead.
    static func confirmQuit() -> Bool {
        let programs = TerminalStore.shared.runningPrograms
        // A file, not a default: a default written by the script was not seen by the running app (12-16).
        let marker = Agents.supportFolder.appendingPathComponent("quit-for-reinstall")
        let reinstall = FileManager.default.fileExists(atPath: marker.path)
        if reinstall { try? FileManager.default.removeItem(at: marker) }
        if !programs.isEmpty, !reinstall {
            let alert = makeAlert(runningMessage(programs))
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
        }
        // Saved now, while every window and tab is still there: closing the windows on the way out takes them apart.
        TerminalRestore.save()
        SessionList.shared.recordQuit(TerminalStore.shared.liveSessionIDs)
        TerminalStore.shared.quitting = true
        WindowTabs.shared.savePins()
        WindowTabs.shared.quitting = true
        return true
    }

    /// Ask in a sheet on the window (HIG: a question about one window belongs to that window), then act if confirmed.
    static func askInSheet(_ window: NSWindow, message: String, then action: @escaping () -> Void) {
        makeAlert(message).beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { action() }
        }
    }

    private static func makeAlert(_ message: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = String(localized: "Closing ends it.")
        alert.addButton(withTitle: String(localized: "Close Anyway"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert
    }
}
