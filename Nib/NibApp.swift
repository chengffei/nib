import GhosttyTerminal
import SwiftUI

@main
struct NibApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    static let launchedAt = Date()
    static let debug = ProcessInfo.processInfo.environment["NIB_DEBUG"] != nil
    @MainActor static var evalOnce = debug ? ProcessInfo.processInfo.environment["NIB_EVAL"] : nil
    @MainActor static var actionOnce = true
    @MainActor static var tabSequenceOnce = debug ? ProcessInfo.processInfo.environment["NIB_TABSEQ"] : nil
    @MainActor static var finderOnce = debug ? (ProcessInfo.processInfo.environment["NIB_REVEAL"] ?? ProcessInfo.processInfo.environment["NIB_FINDER"]) : nil

    /// Debug output, written to standard error only under NIB_DEBUG.
    static func log(_ message: @autoclosure () -> String) {
        guard debug else { return }
        FileHandle.standardError.write(Data("NIB \(Int(Date().timeIntervalSince1970 * 1000)) \(message())\n".utf8))
    }

    init() {
        _ = Self.launchedAt
        Self.log("app init")
        // Tabs are managed by WindowTabs, so system tab groups are turned off; clear the previously written "always merge into tabs".
        UserDefaults.standard.removeObject(forKey: "AppleWindowTabbingMode")
        // Launching (or reopening with no windows) goes straight to a new Untitled document instead of the open panel
        // that DocumentGroup shows when iCloud Drive is on.
        UserDefaults.standard.set(false, forKey: "NSShowAppCentricOpenPanelInsteadOfUntitledFile")
        // Recents and window restoration at launch follow the settings (by default record recents, do not restore windows).
        // Clearing recents is done after launch finishes (AppDelegate).
        AppSettings.applyHistory(touchRecents: false)
        // While SwiftUI is still building windows, load the editor engine first.
        EditorPool.shared.prewarm()
        // The theme decides the window's light/dark; NSApp is not ready yet, so set it a tick later.
        DispatchQueue.main.async { AppSettings.shared.apply() }
    }

    var body: some Scene {
        // Documents are AppKit's (MarkdownDocument), in windows of tab groups (WindowTabs), not a SwiftUI DocumentGroup:
        // that gave each document a window of its own (12-21). The menus hang on the Settings scene and act app-wide.
        Settings { SettingsView() }
            .commands { EditorCommands() }
    }
}

/// Keeps running after the last window closes (11-20 Felix 定, like TextEdit and Typora): a cold start takes about
/// 830 ms because WebKit has to start its processes, opening into a running Nib about 120 ms. Idle cost: the shell
/// (about 45 MB) plus one spare editor engine (about 39 MB), no CPU.
/// With no windows Nib leaves the Dock and the ⌘Tab switcher (accessory policy, 11-22 Felix 定) and comes back as
/// soon as a document opens. To quit it from there: open any document, then ⌘Q.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Another Nib already runs (12-11: Finder opened a file with a second copy of the app, a build in DerivedData, which
    /// brought back the terminal tabs and resumed the Claude Code sessions still running in the first). This one hands
    /// its files over to that one and quits without restoring or saving anything. Debug launches may run alongside.
    private var handOff: NSRunningApplication?

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard !NibApp.debug, let id = Bundle.main.bundleIdentifier else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        handOff = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != me && !$0.isTerminated }
            .min { ($0.launchDate ?? .distantFuture) < ($1.launchDate ?? .distantFuture) }
        if handOff != nil { NibApp.log("another Nib runs: handing over") }
    }

    /// Files opened from Finder, the Dock or `open`: into this Nib, or into the one already running.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let other = handOff, let app = other.bundleURL else {
            MainActor.assumeIsolated {
                for url in urls {
                    NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                        if let error { NSApp.presentError(error) }
                    }
                }
            }
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: configuration) { _, _ in }
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { handOff == nil }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        MainActor.assumeIsolated { !AppSettings.shared.keepRunning }
    }

    /// Launching Nib again from Finder or Spotlight while it sits hidden: show it before SwiftUI puts up a window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.showInDock()
        if !flag { MainActor.assumeIsolated { Self.openUntitledIfEmpty() } }
        return true
    }

    @MainActor static func showInDock() {
        guard NSApp.activationPolicy() != .regular else { return }
        NSApp.setActivationPolicy(.regular)
        // Switching back from accessory leaves the menu bar on the previous app until Nib is activated again.
        NSApp.activate(ignoringOtherApps: true)
        NibApp.log("dock: shown")
    }

    /// Called after a window closes; hides from the Dock only when no titled window is left (Settings counts).
    @MainActor static func hideFromDockIfIdle() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard AppSettings.shared.keepRunning, NSApp.activationPolicy() == .regular,
                  !NSApp.windows.contains(where: { $0.isVisible && $0.styleMask.contains(.titled) }) else { return }
            NSApp.setActivationPolicy(.accessory)
            NibApp.log("dock: hidden")
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let other = handOff {
            other.activate()
            // Long enough for the files handed over to reach it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.terminate(nil) }
            return
        }
        AppSettings.applyHistory()
        MainActor.assumeIsolated {
            TerminalKeys.install()
            // ⌘-click on a path in a terminal: Markdown and text open in Nib, anything else as Finder would open it.
            GhosttyLinkOpener.openFile = { url in
                let ext = url.pathExtension.lowercased()
                guard ["md", "markdown", "txt"].contains(ext) else { return false }
                NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                    if let error { NSApp.presentError(error) }
                }
                return true
            }
            IDEServer.shared.start()
            AgentStatus.start()
            let added = ClaudeCode.upgradeHooksIfConnected()
            if added > 0 { NibApp.log("agent hooks: added \(added) events") }
            TerminalRestore.restoreAtLaunch()
            // After the documents macOS opens at launch (a file double-clicked, or the Untitled one) are up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { WindowTabs.shared.restorePins() }
            // A plain launch starts with an Untitled document. DocumentGroup did this; AppKit leaves it to the delegate
            // under the SwiftUI life cycle. Files opened from Finder arrive before this; pinned files replace it (closeEmptyUntitled).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { Self.openUntitledIfEmpty() }
            // NIB_LAYERDUMP=seconds: list the layers that hold pixels of their own (contents), biggest first, to find
            // what draws on the CPU (12-21, memory work).
            // NIB_EDITALL=seconds: every open document gets " edited" appended, as typing would (12-21, checking the
            // unsaved-changes flows). NIB_QUITAFTER=seconds: File › Quit. NIB_RENAMETO=name:seconds: rename the shown document.
            let env = ProcessInfo.processInfo.environment
            if NibApp.debug, let after = env["NIB_EDITALL"].flatMap(Double.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                    for case let document as MarkdownDocument in NSDocumentController.shared.documents { document.userEdited(document.text + " edited") }
                    NibApp.log("edited \(NSDocumentController.shared.documents.filter(\.isDocumentEdited).count) documents")
                }
            }
            if NibApp.debug, let after = env["NIB_QUITAFTER"].flatMap(Double.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + after) { NibApp.log("quit requested"); NSApp.terminate(nil) }
            }
            if NibApp.debug, let spec = env["NIB_RENAMETO"], let colon = spec.lastIndex(of: ":"), let after = Double(spec[spec.index(after: colon)...]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                    guard let document = ActiveEditor.shared.document ?? WindowTabs.shared.groups.first?.selected else { return }
                    DocumentRename.rename(document, to: String(spec[..<colon]), window: NSApp.keyWindow ?? WindowTabs.shared.groups.first?.window)
                }
            }
            // NIB_SECONDWINDOW=path:seconds: Terminal › New Terminal Window, then open the file from it (a second tab group).
            if NibApp.debug, let spec = env["NIB_SECONDWINDOW"], let colon = spec.lastIndex(of: ":"), let after = Double(spec[spec.index(after: colon)...]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                    TerminalStore.shared.newWindow()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        NSDocumentController.shared.openDocument(withContentsOf: URL(fileURLWithPath: String(spec[..<colon])), display: true) { _, _, _ in
                            MainActor.assumeIsolated {
                                NibApp.log("groups \(WindowTabs.shared.groups.map { $0.documents.map { $0.displayName } })")
                            }
                        }
                    }
                }
            }
            if NibApp.debug, let after = env["NIB_LAYERDUMP"].flatMap(Double.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + after) { Self.dumpLayers() }
            }
            if NibApp.debug, let after = ProcessInfo.processInfo.environment["NIB_CLOSEAFTER"].flatMap(Double.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                    guard let document = WindowTabs.shared.groups.first?.selected else { return }
                    switch ProcessInfo.processInfo.environment["NIB_CLOSEHOW"] {
                    case "tabs": WindowTabs.shared.close(document)
                    case "window": WindowTabs.shared.groups.first?.window.performClose(nil)
                    default: document.close()
                    }
                }
            }
        }
    }

    @MainActor static func dumpLayers() {
        var found: [(Double, String)] = []
        func walk(_ layer: CALayer, depth: Int) {
            let pixels = layer.bounds.width * layer.bounds.height * layer.contentsScale * layer.contentsScale
            if layer.contents != nil || pixels > 4_000_000 {
                let owner = layer.delegate.map { String(describing: type(of: $0)) } ?? "-"
                let kind = layer.contents.map { String(describing: type(of: $0)) } ?? "no contents"
                found.append((pixels * 4 / 1_048_576, "\(type(of: layer)) owner=\(owner) \(Int(layer.bounds.width))x\(Int(layer.bounds.height))@\(layer.contentsScale) \(kind)"))
            }
            for sub in layer.sublayers ?? [] { walk(sub, depth: depth + 1) }
        }
        for window in NSApp.windows {
            guard let layer = window.contentView?.superview?.layer ?? window.contentView?.layer else { continue }
            walk(layer, depth: 0)
        }
        for (mb, line) in found.sorted(by: { $0.0 > $1.0 }).prefix(25) { NibApp.log(String(format: "layer %.1f MB ", mb) + line) }
    }

    @MainActor static func openUntitledIfEmpty() {
        guard NSDocumentController.shared.documents.isEmpty, TerminalWindow.all.isEmpty else { return }
        NSDocumentController.shared.newDocument(nil)
    }

    /// A program still running in a terminal drawer (Claude Code mid-task) would be killed by quitting: ask first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { TerminalGuard.confirmQuit() ? .terminateNow : .terminateCancel }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            IDEServer.shared.stop()
            TerminalStore.shared.endAll()
        }
    }
}

/// Menu commands go to the editor of the current window. Undo and redo do not use SwiftUI's built-in ones: those go through the document's UndoManager, which cannot reach the edit history in the web page.
struct EditorCommands: Commands {
    /// The key window's document; republishes its controller's changes, so the mode checkmarks are correct.
    @ObservedObject private var active = ActiveEditor.shared
    private var controller: EditorController? { active.controller }
    /// Shortcuts can be changed in Settings; the menu refreshes accordingly.
    @ObservedObject private var shortcuts = ShortcutStore.shared
    @ObservedObject private var terminal = TerminalStore.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var updates = UpdateChecker.shared

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { updates.check() }
                .disabled(updates.checking)
        }
        // ⌘T opens a new tab like a browser: the new document window is merged into the current group by WindowTabs. ⌘N is unchanged.
        // DocumentGroup used to supply New, Open, Open Recent, Save and the rest; they are written out here (12-21).
        CommandGroup(replacing: .newItem) {
            Button("New") { NSDocumentController.shared.newDocument(nil) }
                .keyboardShortcut("n")
            Button("Open…") { NSDocumentController.shared.openDocument(nil) }
                .keyboardShortcut("o")
            Menu("Open Recent") {
                ForEach(NSDocumentController.shared.recentDocumentURLs, id: \.self) { url in
                    Button(url.lastPathComponent) {
                        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                            if let error { NSApp.presentError(error) }
                        }
                    }
                }
                Divider()
                Button("Clear Menu") { NSDocumentController.shared.clearRecentDocuments(nil) }
            }
            Divider()
            Button("New Tab") { NSDocumentController.shared.newDocument(nil) }
                .keyboardShortcut(shortcuts.shortcut("New Tab"))
            Button("Reopen Closed Tab") { WindowTabs.shared.reopenClosed() }
                .keyboardShortcut(shortcuts.shortcut("Reopen Closed Tab"))
            Divider()
            Button("Quick Open…") { controller?.finder = controller?.finder == .files ? nil : .files }
                .keyboardShortcut(shortcuts.shortcut("Quick Open…"))
                .disabled(controller == nil)
            Button("Search in Workspace…") { controller?.finder = controller?.finder == .text ? nil : .text }
                .keyboardShortcut(shortcuts.shortcut("Search in Workspace…"))
                .disabled(controller == nil)
            Button("Add Folder to Workspace…") {
                let folder = NSDocumentController.shared.currentDocument?.fileURL?.deletingLastPathComponent()
                Workspace.chooseFolders(window: NSApp.keyWindow, startingAt: folder)
            }
        }
        CommandGroup(replacing: .saveItem) {
            Button("Close") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w")
            Button("Save") { active.document?.save(nil) }
                .keyboardShortcut("s")
                .disabled(active.document == nil)
            Button("Save As…") { active.document?.saveAs(nil) }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(active.document == nil)
            Button("Rename…") { active.document?.rename(nil) }
                .disabled(active.document?.fileURL == nil)
            Button("Move To…") { active.document?.move(nil) }
                .disabled(active.document?.fileURL == nil)
            Button("Revert to Saved") { active.document?.revertToSaved(nil) }
                .disabled(active.document?.isDocumentEdited != true || active.document?.fileURL == nil)
        }
        CommandGroup(replacing: .printItem) {
            Button("Print…") { export(.print) }
                .keyboardShortcut(shortcuts.shortcut("Print…"))
                .disabled(controller == nil)
        }
        CommandGroup(replacing: .importExport) {
            Button("Export as PDF…") { export(.pdf) }
                .keyboardShortcut(shortcuts.shortcut("Export as PDF…"))
                .disabled(controller == nil)
            Button("Export as HTML…") { export(.html) }
                .keyboardShortcut(shortcuts.shortcut("Export as HTML…"))
                .disabled(controller == nil)
            Divider()
            // Renames x.txt to x.md in place; the text itself is not touched.
            Button("Convert to Markdown") { convertToMarkdown() }
                .disabled(controller?.fileURL?.isPlainText != true)
        }
        CommandGroup(replacing: .undoRedo) {
            item("Undo", "nib.undo()", icon: "arrow.uturn.backward")
            item("Redo", "nib.redo()", icon: "arrow.uturn.forward")
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            item("Find…", "nib.find()", icon: "magnifyingglass")
        }
        CommandGroup(before: .toolbar) {
            // The three modes are checkable menu items, with the current mode ticked (HIG: stateful commands show their state, instead of a name like "Toggle" whose direction is unclear).
            // Common items carry icons, following the macOS 26 system menus and Typora.
            modeItem("Read", .read, icon: "book") { controller?.setMode(.read) }
            modeItem("Editing", .edit, icon: "square.and.pencil") { controller?.run("nib.toggleEdit()") }
            modeItem("Source Mode", .source, icon: "chevron.left.forwardslash.chevron.right") { controller?.run("nib.toggleSource()") }
            Divider()
            settingToggle("Show Sidebar", icon: "sidebar.left", isOn: Binding(
                get: { controller?.sidebarVisible ?? settings.showSidebar },
                set: { on in
                    if let controller, controller.sidebarVisible != on { controller.toggleSidebar() } else if controller == nil { settings.showSidebar = on }
                }))
            // The sidebar's two views (12-21); a hidden sidebar comes out with the view asked for.
            Button { showSidebarView("files") } label: { Label("Show Files", systemImage: "folder") }
                .keyboardShortcut(shortcuts.shortcut("Show Files"))
            Button { showSidebarView("commits") } label: { Label { Text("Show Commits") } icon: { BranchIcon.image() } }
                .keyboardShortcut(shortcuts.shortcut("Show Commits"))
            Picker(selection: $settings.sidebarSide) {
                ForEach(SidebarSide.allCases) { Text($0.label).tag($0) }
            } label: { Label("Sidebar Position", systemImage: settings.sidebarSide == .left ? "sidebar.left" : "sidebar.right") }
            Button { controller?.showOutline.toggle() } label: { Label("Show Outline", systemImage: "list.bullet.indent") }
                .keyboardShortcut(shortcuts.shortcut("Show Outline"))
                .disabled(controller == nil)
            if settings.todayList {
                Button { TodayStore.shared.toggle() } label: { Label("Today’s To-Dos", systemImage: "checklist") }
                    .keyboardShortcut(shortcuts.shortcut("Today’s To-Dos"))
            }
            Divider()
            Button { AppSettings.shared.zoom(0) } label: { Label("Actual Size", systemImage: "1.magnifyingglass") }
                .keyboardShortcut(shortcuts.shortcut("Actual Size"))
            Button { AppSettings.shared.zoom(1) } label: { Label("Zoom In", systemImage: "plus.magnifyingglass") }
                .keyboardShortcut(shortcuts.shortcut("Zoom In"))
            Button { AppSettings.shared.zoom(-1) } label: { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                .keyboardShortcut(shortcuts.shortcut("Zoom Out"))
            Divider()
        }
        // Terminal commands get their own menu (HIG: every command is reachable from the menu bar, with its key shown).
        CommandMenu("Terminal") {
            let window = NSApp.keyWindow
            let open = terminal.isOpen(window)
            Toggle(isOn: Binding(get: { open }, set: { _ in terminal.toggle(window) })) {
                Label("Show Terminal", systemImage: "apple.terminal")
            }
            .keyboardShortcut(shortcuts.shortcut("Show Terminal"))
            Button { terminal.toggleChat(in: NSApp.keyWindow) } label: { Label("Chat View", systemImage: "bubble.left.and.bubble.right") }
                .keyboardShortcut(shortcuts.shortcut("Chat View"))
            Button { terminal.newTab(in: window) } label: { Label("New Terminal Tab", systemImage: "plus") }
                .keyboardShortcut(shortcuts.shortcut("New Terminal Tab"))
            Button { TerminalStore.shared.newWindow() } label: { Label("New Terminal Window", systemImage: "macwindow.badge.plus") }
                .keyboardShortcut(shortcuts.shortcut("New Terminal Window"))
            Divider()
            Button { IDEServer.shared.sendSelectionToClaude(from: controller?.webView?.window ?? window) } label: {
                Label("Send Selection to Claude", systemImage: "arrow.up.forward.square")
            }
            .keyboardShortcut(shortcuts.shortcut("Send Selection to Claude"))
            .disabled(controller?.fileURL == nil)
            Button {
                controller?.webView.map { $0.window?.makeFirstResponder($0) }
                controller?.run("nib.comment()")
            } label: {
                Label("Comment on Selection", systemImage: "text.bubble")
            }
            .keyboardShortcut(shortcuts.shortcut("Comment on Selection"))
            .disabled(controller == nil)
            // The window is looked up when chosen, and never disabled: a menu not refreshed yet would pass the keys to the terminal.
            Button { terminal.copyLastBlock(in: NSApp.keyWindow) } label: {
                Label("Copy Last Quote or Code Block", systemImage: "text.quote")
            }
            .keyboardShortcut(shortcuts.shortcut("Copy Last Quote or Code Block"))
            Divider()
            // The sessions list (SessionList): the bell's popover, opened from the keyboard; and every session of the last quit.
            Button { terminal.show(window); DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { NotificationCenter.default.post(name: SessionList.openRequested, object: window) } } label: {
                Label("Resume Session…", systemImage: "arrow.counterclockwise")
            }
            .keyboardShortcut(shortcuts.shortcut("Resume Session…"))
            .disabled(window == nil || !settings.sessionList)
            Button("Resume All from Last Quit") { SessionList.shared.resumeAll(in: window) }
                .disabled(window == nil || SessionList.shared.pendingFromLastQuit.isEmpty)
            Divider()
            Button("Show Previous Terminal Tab") { terminal.selectAdjacent(-1, in: window) }
                .disabled(!open || terminal.tabs(of: window).count < 2)
            Button("Show Next Terminal Tab") { terminal.selectAdjacent(1, in: window) }
                .disabled(!open || terminal.tabs(of: window).count < 2)
            Button("Rename Terminal Tab…") { terminal.renaming = terminal.selected(in: window)?.id }
                .disabled(!open || terminal.selected(in: window) == nil)
            Button("Close Terminal Tab") { if let session = terminal.selected(in: window) { terminal.close(session, in: window) } }
                .disabled(!open || terminal.selected(in: window) == nil)
            Divider()
            Picker(selection: $settings.terminalPosition) {
                ForEach(TerminalPosition.allCases) { Text($0.label).tag($0) }
            } label: { Label("Terminal Position", systemImage: settings.terminalPosition.symbol) }
        }
        // The default "Nib Help" item looks for a Help Book, which Nib does not ship, and only said "Help isn't available" (12-10).
        // It opens the website's guide in the app's language instead; the bundled theme guide and the issue tracker sit below it.
        CommandGroup(replacing: .help) {
            Button("Nib Help") { NSWorkspace.shared.open(Self.helpURL) }
            Divider()
            Button("Report an Issue…") { NSWorkspace.shared.open(URL(string: "https://github.com/chengffei/nib/issues")!) }
            Button("Star Nib on GitHub…") { StarPromptCenter.shared.star() }
        }
        CommandGroup(before: .windowList) {
            // Like Safari: previous/next switching lives in the Window menu (⇧⌘[ ]; ⌃⇥ is swallowed by the web view as a focus change and was observed not to fire), and ⌘1 to ⌘9 go into a submenu so the Window menu does not grow long.
            Button("Show Previous Tab") { WindowTabs.shared.selectAdjacent(-1) }
                .keyboardShortcut(shortcuts.shortcut("Show Previous Tab"))
            Button("Show Next Tab") { WindowTabs.shared.selectAdjacent(1) }
                .keyboardShortcut(shortcuts.shortcut("Show Next Tab"))
            Menu("Go to Tab") {
                // ⌘1 to ⌘8 switch tabs by position, ⌘9 always goes to the last. The two titles are written separately: a ternary would turn them into plain strings that skip localization.
                ForEach(1...9, id: \.self) { number in
                    Group {
                        if number == 9 { Button("Show Last Tab") { Self.selectTab(number) } }
                        else { Button("Show Tab \(number)") { Self.selectTab(number) } }
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .command)
                }
            }
            Divider()
        }
    }

    private func showSidebarView(_ mode: String) {
        UserDefaults.standard.set(mode, forKey: "sidebarMode")
        if let controller {
            if !controller.sidebarVisible { controller.toggleSidebar() }
        } else if !settings.showSidebar {
            settings.showSidebar = true
        }
    }

    private func export(_ kind: Exporter.Kind) {
        guard let controller else { return }
        Exporter.run(kind, controller: controller, window: controller.webView?.window ?? NSApp.keyWindow)
    }

    private func convertToMarkdown() {
        guard let document = active.document, let url = document.fileURL, url.isPlainText else { return }
        DocumentRename.rename(document, to: url.deletingPathExtension().lastPathComponent + ".md", window: NSApp.keyWindow)
    }

    /// The website in the app's language (docs/<lang>/), English at the root.
    static var helpURL: URL {
        let paths = ["zh-Hans": "zh/", "zh-Hant": "zh-hant/", "de": "de/", "es": "es/", "fr": "fr/", "ja": "ja/", "ko": "ko/"]
        let language = AppSettings.currentLanguage
        let path = paths.first { language.hasPrefix($0.key) }?.value ?? ""
        return URL(string: "https://chengffei.github.io/nib/" + path)!
    }

    @MainActor
    private static func selectTab(_ number: Int) {
        WindowTabs.shared.select(number: number)
    }

    /// title is the English menu title, both the localization key and the key of the shortcut setting.
    private func modeItem(_ title: String, _ mode: EditorMode, icon: String, action: @escaping () -> Void) -> some View {
        Toggle(isOn: Binding(get: { controller?.mode == mode }, set: { _ in action() })) {
            Label(LocalizedStringKey(title), systemImage: icon)
        }
        .keyboardShortcut(shortcuts.shortcut(title))
        .disabled(controller == nil)
    }

    /// Switches stored in settings (the sidebar); all windows change together.
    private func settingToggle(_ title: String, icon: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) { Label(LocalizedStringKey(title), systemImage: icon) }
            .keyboardShortcut(shortcuts.shortcut(title))
    }

    /// Undo, redo and find act on the document; while the terminal has the keyboard they would change the document out of sight, so they do nothing there.
    private func item(_ title: String, _ script: String, icon: String) -> some View {
        Button {
            if NSApp.keyWindow?.firstResponder is GhosttyTerminalView { return }
            controller?.run(script)
        } label: { Label(LocalizedStringKey(title), systemImage: icon) }
            .keyboardShortcut(shortcuts.shortcut(title))
            .disabled(controller == nil)
    }
}

extension WindowContent {
    /// Folds the sidebar when the window narrows past foldWidth, and unfolds it when there is room again.
    func fold(from old: CGFloat, to width: CGFloat) {
        guard settings.showSidebar else { return }
        if !sidebar.folded, width < Self.foldWidth, old >= Self.foldWidth || old == 0 || old == width {
            sidebar.folded = true
        } else if sidebar.folded, width >= Self.foldWidth + settings.sidebarWidth + 10 {
            sidebar.folded = false
        }
    }

    /// While the sidebar is hidden, resting the pointer on the window's left edge slides it out over the document;
    /// it slides back 0.16 s after the pointer leaves it.
    /// One hover region that grows from a 6 pt edge strip to the panel's width, so the pointer never "leaves" while it opens.
    var peekLayer: some View {
        let side = settings.sidebarSide
        let alignment: Alignment = side == .left ? .leading : .trailing
        // Floats as a card, as the sidebar shown beside it is one: inset from the window edges, all corners rounded.
        return ZStack(alignment: alignment) {
            if peeking {
                // Keeping it open from here also brings back a sidebar this window had folded away for lack of room.
                FileSidebar(documentURL: group.selectedURL, tree: group.tree, docked: false) {
                    peeking = false
                    group.selected?.controller.toggleSidebar()
                }
                    .environment(\.underLights, side == .left)
                    .frame(width: settings.sidebarWidth)
                    .frame(maxHeight: .infinity)
                    // Level with the traffic lights, as when it is a tile.
                    .padding(.top, TileLayout.barNudge)
                    // The document's own colour, as the pinned tile has: the system material was a grey unrelated to the theme (12-10).
                    .background(Color(nsColor: settings.chromeColor))
                    .clipShape(RoundedRectangle(cornerRadius: TileLayout.cardRadius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: TileLayout.cardRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
                    .shadow(color: .black.opacity(0.18), radius: 12, x: side == .left ? 2 : -2)
                    .padding(TileLayout.inset)
                    .transition(.move(edge: side.edge).combined(with: .opacity))
            }
        }
        .frame(width: peeking ? settings.sidebarWidth + TileLayout.inset * 2 : 6, alignment: alignment)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in peek(inside) }
        .animation(.easeOut(duration: 0.18), value: peeking)
    }

    /// Slides out after the pointer rests 0.25 s at the edge (12-12: at once, resizing the window or reaching for the
    /// scroll bar or another app brought it out), and away 0.16 s after it leaves.
    func peek(_ inside: Bool) {
        peekClose?.cancel()
        peekOpen?.cancel()
        if inside {
            guard !peeking else { return }
            let open = DispatchWorkItem { peeking = true }
            peekOpen = open
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: open)
            return
        }
        let close = DispatchWorkItem { peeking = false }
        peekClose = close
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: close)
    }
}

/// What a tab group's window shows: the tab bar, the selected document, the sidebar and the terminal. Only the parts that
/// show the document are made anew on a switch (`.id`): reused, state kept in the SwiftUI graph held on to a closed
/// document (12-21). The rest belongs to the window and stays. Rebuilding all of it (12-21 to 12-22) blanked the sidebar and
/// the tabs for about 250 ms on every switch: the file list was built from nothing, hidden or not, and the commits view
/// asked git again which repository it was in. So nothing here may keep the document itself, only its URL.
struct WindowContent: View {
    @ObservedObject var group: TabGroup
    @ObservedObject var sidebar: WindowSidebar
    @ObservedObject var settings = AppSettings.shared

    init(group: TabGroup) {
        self.group = group
        sidebar = group.sidebar
    }

    @State var peeking = false
    @State var peekClose: DispatchWorkItem?
    @State var peekOpen: DispatchWorkItem?

    /// Below this window width an open sidebar folds away; it comes back only once there is room for it plus a margin,
    /// so unfolding never makes the document narrower than the width that folded it.
    /// 640 (was 900): a window of half a 13-inch screen keeps its sidebar, with about 360 pt left for the document (12-09).
    static let foldWidth: CGFloat = 640

    var body: some View {
        let shown = settings.showSidebar && !sidebar.folded
        let toggle: @MainActor () -> Void = { [weak group] in group?.selected?.controller.toggleSidebar() }
        TileArea(window: group.window, sidebarShown: shown, showSidebar: toggle) {
            if let document = group.selected {
                VStack(spacing: 0) {
                    DocumentBar(window: group.window, controller: document.controller)
                    DocumentView(document: document).id(ObjectIdentifier(document))
                }
            } else {
                Color(nsColor: settings.chromeColor)
            }
        } sidebar: {
            FileSidebar(documentURL: group.selectedURL, tree: group.tree, docked: true, toggle: toggle)
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { old, width in fold(from: old, to: width) }
        // Shown while it was sliding out (⌘B, ⌃⌘S): or hiding it later would bring the slid-out one straight back.
        .onChange(of: shown) { if shown { peek(false) } }
        .onChange(of: settings.showSidebar) { if !settings.showSidebar { sidebar.folded = false } }
        .overlay(alignment: settings.sidebarSide == .left ? .leading : .trailing) { if !shown { peekLayer } }
        .overlay(alignment: .top) {
            if let document = group.selected { FinderLayer(document: document).id(ObjectIdentifier(document)) }
        }
        .background(settings.backgroundColor)
        .ignoresSafeArea()
        .frame(minWidth: 480, minHeight: 320)
    }
}

/// Quick Open or Search in Workspace, over the window whose document asked for it.
private struct FinderLayer: View {
    let document: MarkdownDocument
    @ObservedObject private var controller: EditorController

    init(document: MarkdownDocument) {
        self.document = document
        _controller = ObservedObject(wrappedValue: document.controller)
    }

    var body: some View {
        if let kind = controller.finder {
            FinderPanel(kind: kind, current: document.fileURL) {
                controller.finder = nil
                if let webView = controller.webView { webView.window?.makeFirstResponder(webView) }
            }
            .id(kind)
            .padding(.top, 10 + TileHeader.height)
        }
    }
}

/// The selected document: its editor and what floats over it. Its state (controller) lives on the document, so it
/// survives switching tabs.
private struct DocumentView: View {
    @ObservedObject var document: MarkdownDocument
    @ObservedObject private var controller: EditorController

    init(document: MarkdownDocument) {
        self.document = document
        _controller = ObservedObject(wrappedValue: document.controller)
    }

    private var fileURL: URL? { document.fileURL }

    var body: some View {
        EditorView(text: Binding(get: { document.text }, set: { document.userEdited($0) }),
                   baseDirectory: fileURL?.deletingLastPathComponent().path, controller: controller)
            .overlay(alignment: .bottom) { StatusBarLayer(controller: controller, fileURL: fileURL) }
            .overlay(alignment: .bottom) { StarPromptLayer(controller: controller) }
            // A document opened from a file counts once toward the one-time star line; untitled ones do not.
            .onAppear {
                // On the document, not the view: the view is rebuilt on every tab switch.
                guard fileURL != nil, !document.countedOpen else { return }
                document.countedOpen = true
                StarPromptCenter.shared.documentOpened()
            }
            .task(id: "\(controller.docID)\(fileURL?.path ?? "")") { controller.watch(fileURL) }
    }
}
