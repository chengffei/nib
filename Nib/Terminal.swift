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

/// One shell, shown as a tab in a terminal tile. The view is libghostty drawing with Metal in this process
/// (Packages/GhosttyTerminal); the shell is the user's login shell.
@MainActor
final class TerminalSession: Identifiable {
    /// Also the shell's NIB_TERMINAL_ID: Claude Code hooks report under it (AgentStatus), and it survives a restart (TerminalRestore).
    let id: UUID
    let view: GhosttyTerminalView
    let workingDirectory: String
    /// A name the user gave the tab; nil shows what runs in it.
    var customName: String?
    /// Window title set by the shell or the program in it.
    var title: String?
    /// The program asked for attention (bell, or a desktop notification such as Claude Code finishing) while its tab was not being looked at.
    var needsAttention = false

    /// What Claude Code reported about the session in this tab (nil when no Claude Code runs or the hooks are not installed).
    var agent: AgentState?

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
        guard let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return false }
        let folder = Self.pastedImages
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let format = DateFormatter()
        format.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = format.string(from: Date())
        let file = folder.appendingPathComponent("image-\(stamp).png")
        guard (try? png.write(to: file)) != nil else { return false }
        view.pasteText(GhosttyTerminalView.shellEscaped(file.path))
        return true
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

    /// The tab's label: the user's name, else the running program, else the folder the shell started in.
    var displayName: String {
        if let customName, !customName.isEmpty { return customName }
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
    @Published private(set) var openOwners: Set<ObjectIdentifier> = []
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
            MainActor.assumeIsolated { TerminalStore.shared.groupClosed(id, frame: frame) }
        }
        // With the System theme, light/dark follows macOS: recolour the terminals when it flips.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { TerminalStore.shared.refreshTheme() } }
        }
    }

    /// The owner for a window: its tab group, or the terminal window itself.
    static func owner(of window: NSWindow?) -> ObjectIdentifier? {
        guard let window else { return nil }
        if window is TerminalWindow { return ObjectIdentifier(window) }
        return WindowTabs.shared.groupID(of: window) ?? ObjectIdentifier(window)
    }

    /// Every change to the tabs: redraw, and save them for the next launch (TerminalRestore, debounced).
    private func changed() {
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

    func hasSession(_ window: NSWindow?) -> Bool { selected(in: window) != nil }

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
        window?.firstResponder is GhosttyTerminalView
    }

    // MARK: Showing

    /// ⌃`: closed → open it and type there; open but the document has the keyboard → type in the terminal; typing in the terminal → hide it.
    /// Hiding keeps the shells running; they stop drawing while hidden.
    func toggle(_ window: NSWindow?) {
        guard let window, let id = Self.owner(of: window) else { return }
        if !openOwners.contains(id) {
            focusPending.insert(id)
            openOwners.insert(id)
        } else if let session = owners[id]?.current, window.firstResponder !== session.view {
            window.makeFirstResponder(session.view)
        } else if !(window is TerminalWindow) {
            hide(window)
        }
    }

    func hide(_ window: NSWindow?) {
        guard let window, let id = Self.owner(of: window), !(window is TerminalWindow) else { return }
        openOwners.remove(id)
        // Back to the document, so typing goes on where it was.
        if let editor = window.contentView?.firstDescendant(of: EditorWebView.self) { window.makeFirstResponder(editor) }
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
        window.makeFirstResponder(session.view)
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
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        session.customName = trimmed.isEmpty ? nil : trimmed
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
        session.view.onTitle = { [weak self, weak session] title in
            guard let self, let session else { return }
            session.title = title
            self.changed()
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
        guard let window = session.view.window else { return false }
        return window.isKeyWindow && window.firstResponder === session.view
    }

    /// A tab goes (closed, or its shell exited). The last tab of a document group hides the tile; the last of a terminal window closes it.
    private func remove(_ session: TerminalSession) {
        guard let id = owner(of: session), let tabs = owners[id], let index = tabs.sessions.firstIndex(where: { $0 === session }) else { return }
        let hadKeyboard = session.view.window?.firstResponder === session.view
        tabs.sessions.remove(at: index)
        session.end()
        AgentStatus.forget(session.id)
        if tabs.sessions.isEmpty {
            owners[id] = nil
            openOwners.remove(id)
            if focusedOwner == id { focusedOwner = nil }
            if let window = TerminalWindow.all.first(where: { ObjectIdentifier($0) == id }) { window.closeWithoutAsking() }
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
    private func groupClosed(_ id: ObjectIdentifier, frame: NSRect?) {
        guard let tabs = owners[id], !tabs.sessions.isEmpty else { openOwners.remove(id); return }
        if quitting {
            owners[id] = nil
            openOwners.remove(id)
            tabs.sessions.forEach { $0.end() }
            return
        }
        let window = TerminalWindow.make(frame: frame)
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
                    TerminalRestore.Tab(id: session.id, name: session.customName,
                                        directory: Self.currentDirectory(of: session) ?? session.workingDirectory,
                                        claudeSession: session.agent?.alive == true ? session.agent?.sessionID : nil)
                })
        }
    }

    /// Bring saved tabs back: the first owner into this document window's group (or a terminal window when there is none),
    /// the others into terminal windows. A tab whose Claude Code session was alive resumes it.
    func restore(_ saved: [TerminalRestore.Owner], into window: NSWindow?) {
        for (index, owner) in saved.enumerated() where !owner.tabs.isEmpty {
            let target: NSWindow
            if index == 0, let window { target = window } else { target = TerminalWindow.make(frame: nil); target.makeKeyAndOrderFront(nil) }
            guard let id = Self.owner(of: target) else { continue }
            for tab in owner.tabs {
                let directory = FileManager.default.fileExists(atPath: tab.directory) ? tab.directory : NSHomeDirectory()
                let session = addSession(to: id, workingDirectory: directory, sessionID: tab.id)
                session.customName = tab.name
                if let claude = tab.claudeSession, claude.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil {
                    session.view.sendText("claude --resume \(claude)")
                    session.view.pressReturn()
                }
            }
            owners[id]?.selected = min(owner.selected, owner.tabs.count - 1)
            if owner.open || target is TerminalWindow { openOwners.insert(id) }
        }
        changed()
    }

    /// A hook reported on the Claude Code session running in a tab (AgentStatus).
    func agentChanged(_ terminalID: UUID, _ state: AgentState) {
        guard let session = owners.values.lazy.flatMap(\.sessions).first(where: { $0.id == terminalID }) else { return }
        // "Waiting for input" a minute after an answer (idle_prompt) does not replace "finished": the inbox keeps saying
        // what happened last, with its background tasks.
        if state.phase == .waiting, state.alive, let previous = session.agent, previous.phase == .finished || previous.phase == .failed,
           previous.sessionID == state.sessionID { return }
        session.agent = state
        // Needs approval, finished or failed while you look elsewhere: unread in the inbox (cleared when the tab gets the keyboard).
        switch state.phase {
        case .needsApproval, .finished, .failed: if !isVisibleAndFocused(session) { session.needsAttention = true }
        case .working: session.needsAttention = false
        case .waiting: break
        }
        changed()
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
        let window = TerminalWindow.all.first { ObjectIdentifier($0) == id }
            ?? NSApp.windows.first { Self.owner(of: $0) == id && WindowTabs.shared.isSelected($0) && $0.isVisible }
            ?? NSApp.windows.first { Self.owner(of: $0) == id }
        guard let window else { return }
        WindowTabs.shared.select(window)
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
        for session in all { session.view.setTheme(theme) }
    }

    /// A new tab starts where the current tab's shell is now (its foreground process's directory), else where that tab started.
    private static func currentDirectory(of session: TerminalSession) -> String? {
        guard let pid = session.view.foregroundProcessIdentifier else { return session.workingDirectory }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return session.workingDirectory }
        let path = withUnsafePointer(to: info.pvi_cdir.vip_path) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
        return path.isEmpty ? session.workingDirectory : path
    }

    /// Start in the workspace folder that holds the document, else the document's folder, else the first workspace folder, else home.
    static func workingDirectory(for window: NSWindow) -> String {
        let folders = AppSettings.shared.workspaceFolders
        let shown = WindowTabs.shared.tabs(for: window).selected ?? window
        if let file = NSDocumentController.shared.document(for: shown)?.fileURL {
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
        if settings.typoraTheme.isEmpty, settings.theme == .paper { foreground = NSColor(srgbRed: 0.227, green: 0.192, blue: 0.157, alpha: 1) }
        dark = background.luminance < 0.4
        var colors = dark ? darkPalette : lightPalette
        colors["background"] = background.hex
        // On a light page a dark grey rather than near-black: anti-aliased edges read smoother (option C, chosen 12-09).
        let paper = settings.typoraTheme.isEmpty && settings.theme == .paper
        colors["foreground"] = !dark && !paper ? "#3d4247" : foreground.hex
        colors["cursor"] = (NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue).hex
        // Padding comes from the tile (TerminalTile), not from Ghostty: a surface keeps the padding it was created with.
        return GhosttyTheme(colors: colors, extraConfig: fontConfig() + ["cursor-style = block", "cursor-style-blink = false"])
    }

    /// The terminal font, matched to Otty's (12-09, side by side): Menlo at 14 pt, 20% more line height, macOS's own
    /// blending, light thickening; Chinese from the system fallback, which Ghostty sizes to the Latin letters, so Chinese
    /// characters keep a little air between them as they do in Otty. Before: bundled JetBrains Mono with cells 8% narrower
    /// to pack Chinese tight, which read rougher and unlike Otty. The font picked in Settings › Font for code replaces Menlo.
    /// `font-family = ""` first clears the list (every font-family line adds a fallback).
    private static func fontConfig() -> [String] {
        let mono = AppSettings.shared.monoFont
        let custom = mono != AppSettings.systemFont && mono != AppSettings.serifFont
        return ["font-family = \"\"", "font-family = \(custom ? mono : "Menlo")", "font-family = Menlo",
                "font-size = 14", "adjust-cell-height = 20%", "alpha-blending = native",
                // Light thickening: Ghostty draws thinner than Terminal.app; full strength (255) read heavy and blurred
                // (iGhostVT measured a third more ink), 50 evens the strokes out (option C, chosen 12-09).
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
            let handled = MainActor.assumeIsolated { handle(keyCode: keyCode, mods: mods, pressed: pressed) }
            return handled ? nil : event
        }
    }

    private static func handle(keyCode: UInt16, mods: NSEvent.ModifierFlags, pressed: Shortcut?) -> Bool {
        let store = ShortcutStore.shared
        let terminals = TerminalStore.shared
        let window = NSApp.keyWindow
        if keyCode == graveKeyCode {
            if mods == .control, store.current("Show Terminal") == Shortcut("^`") { terminals.toggle(window); return true }
            if mods == [.control, .shift], store.current("New Terminal Tab") == Shortcut("$^`") { terminals.newTab(in: window); return true }
        }
        // ⌘W leaves a pinned tab open, as VS Code does by default; close it from its menu, or unpin it first.
        if pressed == Shortcut("@w"), !TerminalStore.terminalHasKeyboard(window), let window, WindowTabs.shared.isPinned(window) {
            NSSound.beep()
            return true
        }
        guard TerminalStore.terminalHasKeyboard(window), let pressed else { return false }
        // ⌘T and ⌘N follow the keyboard (12-09): in the terminal both open a terminal tab, as both open a document tab in a document.
        if pressed == store.current("New Tab") || pressed == Shortcut("@n") { terminals.newTab(in: window); return true }
        if pressed == Shortcut("@w"), let session = terminals.selected(in: window) { terminals.close(session, in: window); return true }
        if pressed == store.current("Show Next Tab") || pressed == Shortcut("^\t") { terminals.selectAdjacent(1, in: window); return true }
        if pressed == store.current("Show Previous Tab") || pressed == Shortcut("$^\t") { terminals.selectAdjacent(-1, in: window); return true }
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

    /// Quitting ends every shell: ask first while a program (Claude Code mid-task) still runs in one.
    static func confirmQuit() -> Bool {
        let programs = TerminalStore.shared.runningPrograms
        if !programs.isEmpty {
            let alert = makeAlert(runningMessage(programs))
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
        }
        // Saved now, while every window and tab is still there: closing the windows on the way out takes them apart.
        TerminalRestore.save()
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
