import Combine
import SwiftUI

/// A tab group (12-21): one window holding several documents, only the selected one shown. Before, each document was a
/// window of its own and the tabs of a group were windows stacked in one spot; a web view moved between them left about
/// 16 MB of WebKit drawing memory behind in every window it had been in.
@MainActor
final class TabGroup: ObservableObject {
    @Published fileprivate(set) var documents: [MarkdownDocument] = []
    @Published fileprivate(set) var selected: MarkdownDocument? { didSet { noteURL() } }
    /// The selected document's file, for the parts of the window that must not hold the document (WindowContent).
    @Published private(set) var selectedURL: URL?
    /// The window's, not the documents': a switch of tabs leaves the sidebar alone (12-22).
    let sidebar = WindowSidebar()
    let tree: FileTree
    let window: GroupWindow
    /// Belongs to the selected document (NSDocument's window, sheets, title, the edited dot), handed over on every switch.
    let controller: NSWindowController
    /// The one editor engine the tabs of this window show in, in turn (EditorHost.attach). It never leaves the window.
    private(set) var engine: EditorWebView?
    fileprivate var closing = false

    fileprivate init(frame: NSRect?, tree: FileTree?) {
        self.tree = tree ?? FileTree()
        window = GroupWindow.make(frame: frame)
        controller = NSWindowController(window: window)
        window.group = self
        window.contentView = NSHostingView(rootView: WindowContent(group: self))
    }

    fileprivate func noteURL() {
        if selectedURL != selected?.fileURL { selectedURL = selected?.fileURL }
    }

    func tabsEngine() -> EditorWebView {
        if let engine { return engine }
        let made = EditorPool.shared.take()
        engine = made
        return made
    }

    fileprivate func releaseEngine() {
        guard let engine else { return }
        self.engine = nil
        engine.removeFromSuperview()
        EditorPool.shared.recycle(engine)
    }
}

/// A tab group's window: dressed as the terminal window is (no title, an empty unified toolbar for the title-bar height).
final class GroupWindow: NSWindow, NSWindowDelegate {
    weak var group: TabGroup?
    static let frameKey = "groupWindowFrame"

    static func make(frame: NSRect?) -> GroupWindow {
        let saved = UserDefaults.standard.string(forKey: frameKey).map(NSRectFromString)
        let rect = frame ?? saved ?? NSRect(x: 0, y: 0, width: 860, height: 900)
        let window = GroupWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                 backing: .buffered, defer: false)
        window.setFrame(rect, display: false)
        if frame == nil, saved == nil { window.center() }
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.contentMinSize = NSSize(width: 480, height: 320)
        window.delegate = window
        AppSettings.applyChrome(window)
        AppSettings.applyHistory(window: window)
        NibApp.log("group window \(window.windowNumber)")
        return window
    }

    /// The red light and ⌘W close the tab shown, as they did when each tab was a window; the window goes with the last tab.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let group, !group.closing, let document = group.selected else { return true }
        WindowTabs.shared.close(document)
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let group { WindowTabs.shared.noteActive(group) }
    }

    func windowDidEndLiveResize(_ notification: Notification) { saveFrame() }
    func windowDidMove(_ notification: Notification) { saveFrame() }

    /// The next new window opens where the last one was left.
    private func saveFrame() {
        guard !styleMask.contains(.fullScreen) else { return }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: Self.frameKey)
    }
}

/// Asks a document whether it may close (the unsaved-changes sheet), with a closure instead of a selector.
@MainActor
private final class CloseRequest: NSObject {
    private let completion: (Bool) -> Void
    private init(_ completion: @escaping (Bool) -> Void) { self.completion = completion }

    static func ask(_ document: NSDocument, completion: @escaping (Bool) -> Void) {
        let request = CloseRequest(completion)
        document.canClose(withDelegate: request, shouldClose: #selector(document(_:shouldClose:contextInfo:)),
                          contextInfo: Unmanaged.passRetained(request).toOpaque())
    }

    @objc func document(_ document: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?) {
        if let contextInfo { Unmanaged<CloseRequest>.fromOpaque(contextInfo).release() }
        completion(shouldClose)
    }
}

/// Nib manages its own tabs instead of using system tab groups: with two or more tabs the system forces its own tab bar.
@MainActor
final class WindowTabs {
    static let shared = WindowTabs()
    static let changed = Notification.Name("NibTabsChanged")
    /// A tab group went away (its last tab closed); the object is the group's id (see groupID).
    static let groupClosed = Notification.Name("NibTabGroupClosed")

    private(set) var groups: [TabGroup] = []
    /// The document being renamed (the tab strip shows a text field).
    weak var renaming: MarkdownDocument? { didSet { if oldValue !== renaming { post() } } }
    private weak var lastActive: TabGroup?
    /// Closed tabs, most recent last; ⇧⌘T reopens them in that order. New unsaved documents have no path and are not recorded.
    private var closedURLs: [URL] = []

    // MARK: Pinned tabs (12-09, as in VS Code)
    // A pinned tab sits at the left of its group and opens again at the next launch. ⌘W leaves it open (VS Code's
    // default); closing it from its menu or the red light unpins it; quitting keeps it. Pinned documents in pin order.
    private var pinned: [ObjectIdentifier] = []
    /// Files to pin as they open at launch, in order; nothing is saved before they were all looked for.
    private var launchPins: [URL] = []
    private var pinsRestored = false
    /// Quitting: documents closing on the way out stay pinned.
    var quitting = false
    static let pinsKey = "pinnedDocuments"

    // MARK: Windows

    func group(for window: NSWindow?) -> TabGroup? {
        guard let group = (window as? GroupWindow)?.group, groups.contains(where: { $0 === group }) else { return nil }
        return group
    }

    /// Identifies the tab group of a window (the terminal belongs to the group).
    func groupID(of window: NSWindow) -> ObjectIdentifier? {
        group(for: window).map(ObjectIdentifier.init)
    }

    /// The document a window shows.
    func selectedDocument(in window: NSWindow?) -> MarkdownDocument? {
        group(for: window)?.selected
    }

    func isPinned(window: NSWindow) -> Bool {
        selectedDocument(in: window).map { isPinned($0) } ?? false
    }

    func noteActive(_ group: TabGroup) { lastActive = group }

    private func group(of document: MarkdownDocument) -> TabGroup? {
        groups.first { $0.documents.contains { $0 === document } }
    }

    private func activeGroup() -> TabGroup? {
        for window in [NSApp.keyWindow, NSApp.mainWindow, (NSApp.keyWindow as? QuickView)?.parent] {
            if let group = group(for: window) { return group }
        }
        if let lastActive, groups.contains(where: { $0 === lastActive }) { return lastActive }
        return groups.last
    }

    private func makeGroup(frame: NSRect?, tree: FileTree? = nil) -> TabGroup {
        // A second window opens offset from the one in use, as the system cascades new windows.
        let near = frame ?? activeGroup().map { $0.window.frame.offsetBy(dx: 24, dy: -24) }
        let group = TabGroup(frame: near, tree: tree)
        groups.append(group)
        lastActive = group
        return group
    }

    // MARK: Documents

    /// A document opens (makeWindowControllers): into the group in use, after the tab shown.
    func adopt(_ document: MarkdownDocument) {
        guard group(of: document) == nil else { return }
        AppDelegate.showInDock()
        // A file pinned last time, opening at launch: pinned again, and opened behind the one shown.
        var launchPin = false
        if let url = Self.fileURL(of: document), let order = launchPins.firstIndex(of: url) {
            launchPins[order] = URL(fileURLWithPath: "/")
            pinned.append(ObjectIdentifier(document))
            launchPin = true
        }
        // Opened from a terminal window: the document takes that window's place and its terminal, in a group of its own.
        if let host = TerminalWindow.claimant, host.isVisible, host.successor == nil {
            // To the user it is the same window: the sidebar keeps its open folders.
            let group = makeGroup(frame: host.frame, tree: host.tree)
            group.documents = [document]
            host.successor = ObjectIdentifier(group)
            TerminalStore.shared.transfer(from: ObjectIdentifier(host), to: ObjectIdentifier(group))
            show(document, in: group)
            // The terminal window stays until the new one is drawn, so the terminal does not vanish for a moment.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { host.closeWithoutAsking() }
            post()
            return
        }
        guard let target = activeGroup() else {
            let group = makeGroup(frame: nil)
            group.documents = [document]
            show(document, in: group)
            post()
            return
        }
        if launchPin, target.selected != nil {
            NibApp.log("tabs adopt pinned, behind the one shown")
            target.documents.append(document)
            arrange(target)
            document.openedInBackground = true
            post()
            return
        }
        let pinnedCount = target.documents.filter { isPinned($0) }.count
        let after = target.selected.flatMap { shown in target.documents.firstIndex { $0 === shown } }.map { $0 + 1 }
        let previous = target.selected
        target.documents.insert(document, at: max(pinnedCount, after ?? target.documents.count))
        NibApp.log("tabs adopt, group size \(target.documents.count)")
        show(document, in: target)
        if let previous { replaceUntitled(previous, with: document) }
        post()
    }

    /// Show a document in its group: the window's controller moves to it (title, edited dot, sheets).
    private func show(_ document: MarkdownDocument, in group: TabGroup) {
        lastActive = group
        if group.selected !== document {
            if let old = group.selected { old.removeWindowController(group.controller) }
            document.controller.sidebar = group.sidebar
            group.selected = document
            document.addWindowController(group.controller)
        }
        group.window.makeKeyAndOrderFront(nil)
    }

    func select(_ document: MarkdownDocument) {
        guard let group = group(of: document) else { return }
        let switching = group.selected !== document
        show(document, in: group)
        if switching { post() }
    }

    /// Switch to the previous or next tab, wrapping around at the ends.
    func selectAdjacent(_ offset: Int) {
        guard let group = activeGroup(), group.documents.count > 1, let current = group.selected,
              let index = group.documents.firstIndex(where: { $0 === current }) else { return }
        let count = group.documents.count
        select(group.documents[(index + offset + count) % count])
    }

    /// ⌘1 to ⌘8 switch by position; ⌘9 goes to the last one.
    func select(number: Int) {
        guard let group = activeGroup(), !group.documents.isEmpty else { return }
        let index = number == 9 ? group.documents.count - 1 : number - 1
        guard index < group.documents.count else { return }
        NibApp.log("select tab \(number) of \(group.documents.count)")
        select(group.documents[index])
    }

    /// Close a tab. It is shown first: the unsaved-changes sheet belongs on it. done says whether it closed.
    func close(_ document: MarkdownDocument, then done: ((Bool) -> Void)? = nil) {
        select(document)
        CloseRequest.ask(document) { shouldClose in
            if shouldClose { document.close() }
            done?(shouldClose)
        }
    }

    /// Close the other tabs in the group (or only those to its right). Pinned tabs stay, as in VS Code.
    /// Tabs with unsaved changes are shown one by one and asked about; if the user cancels, the rest stay open.
    func closeOthers(keeping document: MarkdownDocument, rightOnly: Bool) {
        guard let group = group(of: document), let index = group.documents.firstIndex(where: { $0 === document }) else { return }
        let targets = (rightOnly ? Array(group.documents[(index + 1)...]) : group.documents.filter { $0 !== document }).filter { !isPinned($0) }
        select(document)
        closeInTurn(targets, thenSelect: document)
    }

    private func closeInTurn(_ list: [MarkdownDocument], thenSelect keep: MarkdownDocument) {
        guard let document = list.first else {
            select(keep)
            return
        }
        let rest = Array(list.dropFirst())
        guard document.isDocumentEdited else {
            document.close()
            closeInTurn(rest, thenSelect: keep)
            return
        }
        close(document) { closed in
            if closed { self.closeInTurn(rest, thenSelect: keep) }
        }
    }

    /// ⇧⌘T: reopen the most recently closed tab. Files that were deleted or moved are skipped.
    func reopenClosed() {
        while let url = closedURLs.popLast() {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            NibApp.log("reopen closed tab")
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
            return
        }
    }

    /// A document is closing (MarkdownDocument.close): take it out of its group, show its neighbour, and close the window
    /// with the last one.
    func remove(_ document: MarkdownDocument) {
        guard let group = group(of: document), let index = group.documents.firstIndex(where: { $0 === document }) else { return }
        // Still owning the window's controller, NSDocument.close would close the window with it.
        if group.selected === document { document.removeWindowController(group.controller) }
        if let url = document.fileURL {
            closedURLs.removeAll { $0 == url }
            closedURLs.append(url)
        }
        group.documents.remove(at: index)
        if !quitting { pinned.removeAll { $0 == ObjectIdentifier(document) } }
        if renaming === document { renaming = nil }
        if let engine = group.engine {
            engine.send("nib.drop(id)", ["id": document.controller.docID])
            engine.forget(document.controller.docID)
        }
        if group.documents.isEmpty {
            closeGroup(group)
        } else if group.selected === document {
            group.selected = nil
            show(group.documents[min(index, group.documents.count - 1)], in: group)
        }
        if NibApp.debug {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { NibApp.log("after close: engines=\(EditorWebView.all.allObjects.count)") }
        }
        post()
    }

    private func closeGroup(_ group: TabGroup) {
        groups.removeAll { $0 === group }
        group.closing = true
        let frame = group.window.frame
        group.releaseEngine()
        group.window.close()
        // The window's content holds the group: let go of it, or every closed window would stay.
        group.window.contentView = nil
        NotificationCenter.default.post(name: Self.groupClosed, object: ObjectIdentifier(group), userInfo: ["frame": frame, "tree": group.tree])
        if groups.isEmpty { AppDelegate.hideFromDockIfIdle() }
    }

    /// A document's name or file changed (MarkdownDocument.fileURL).
    func documentChanged() {
        for group in groups { group.noteURL() }
        post()
    }

    private func post() {
        savePins()
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    // MARK: Pinning

    func isPinned(_ document: MarkdownDocument) -> Bool { pinned.contains(ObjectIdentifier(document)) }

    /// Pin or unpin a tab; a pinned tab moves to the end of the pinned ones, an unpinned one just after them.
    func togglePin(_ document: MarkdownDocument) {
        guard let group = group(of: document), Self.fileURL(of: document) != nil else { return }
        let id = ObjectIdentifier(document)
        if let at = pinned.firstIndex(of: id) {
            pinned.remove(at: at)
        } else {
            let others = group.documents.filter { isPinned($0) }.map(ObjectIdentifier.init)
            let after = others.compactMap { pinned.firstIndex(of: $0) }.max().map { $0 + 1 } ?? pinned.count
            pinned.insert(id, at: after)
        }
        arrange(group)
        post()
    }

    /// Pinned tabs first in pin order, the rest as they were.
    private func arrange(_ group: TabGroup) {
        let pins = group.documents.filter { isPinned($0) }.sorted { a, b in
            (pinned.firstIndex(of: ObjectIdentifier(a)) ?? 0) < (pinned.firstIndex(of: ObjectIdentifier(b)) ?? 0)
        }
        group.documents = pins + group.documents.filter { !isPinned($0) }
    }

    private static func fileURL(of document: NSDocument) -> URL? {
        document.fileURL?.standardizedFileURL
    }

    /// The pinned files, saved whenever the tabs change (renames included) and as a quit begins.
    func savePins() {
        // Quitting: the list was saved as the quit began (TerminalGuard.confirmQuit); documents closing on the way out must not save again.
        guard pinsRestored, !quitting else { return }
        let documents = groups.flatMap(\.documents)
        let paths = pinned.compactMap { id in documents.first { ObjectIdentifier($0) == id }.flatMap(Self.fileURL(of:))?.path }
        if UserDefaults.standard.stringArray(forKey: Self.pinsKey) != paths { UserDefaults.standard.set(paths, forKey: Self.pinsKey) }
    }

    /// At launch: open last time's pinned files on the left. When Nib was opened on its own (no file), the empty
    /// Untitled document it starts with gives way to them.
    func restorePins() {
        let urls = (UserDefaults.standard.stringArray(forKey: Self.pinsKey) ?? []).map { URL(fileURLWithPath: $0).standardizedFileURL }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        NibApp.log("restore pins \(urls.count)")
        guard !urls.isEmpty else { pinsRestored = true; return }
        launchPins = urls
        var left = urls.count
        for url in urls {
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { document, _, _ in
                MainActor.assumeIsolated {
                    // Already open (Nib was opened on that file): pin it where it is.
                    if let document = document as? MarkdownDocument, !self.isPinned(document), let group = self.group(of: document) {
                        self.pinned.append(ObjectIdentifier(document))
                        self.arrange(group)
                    }
                    left -= 1
                    guard left == 0 else { return }
                    self.launchPins = []
                    let all = self.groups.flatMap(\.documents)
                    self.pinned.sort { a, b in
                        let ua = all.first { ObjectIdentifier($0) == a }.flatMap(Self.fileURL(of:))
                        let ub = all.first { ObjectIdentifier($0) == b }.flatMap(Self.fileURL(of:))
                        return (ua.flatMap { urls.firstIndex(of: $0) } ?? 0) < (ub.flatMap { urls.firstIndex(of: $0) } ?? 0)
                    }
                    for group in self.groups { self.arrange(group) }
                    self.pinsRestored = true
                    self.closeEmptyUntitled()
                    self.post()
                }
            }
        }
    }

    /// A file opened beside an Untitled document nothing was typed in takes its place (12-16: they piled up as tabs).
    private func replaceUntitled(_ old: MarkdownDocument, with document: MarkdownDocument) {
        guard document.fileURL != nil, old.fileURL == nil, !old.isDocumentEdited else { return }
        NibApp.log("untitled replaced")
        old.close()
    }

    /// The Untitled document a plain launch creates, still empty and untouched: closed once pinned files are open.
    private func closeEmptyUntitled() {
        for group in groups where group.documents.count > 1 {
            for document in group.documents where document.fileURL == nil && !document.isDocumentEdited {
                guard group.documents.count > 1 else { break }
                document.close()
            }
        }
    }
}

/// The document of the key window, for the menus (12-21: they read it from SwiftUI's focused scene object while each
/// document was a SwiftUI scene). Republishes the controller's changes, so the mode checkmarks follow.
@MainActor
final class ActiveEditor: ObservableObject {
    static let shared = ActiveEditor()
    /// Weak: a closed document must not wait here for the next key-window change.
    private(set) weak var document: MarkdownDocument?
    var controller: EditorController? { document?.controller }
    private var forward: AnyCancellable?

    private init() {
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification, NSWindow.didResignKeyNotification, WindowTabs.changed] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { ActiveEditor.shared.update() }
            }
        }
    }

    func update() {
        let tabs = WindowTabs.shared
        let next = tabs.selectedDocument(in: NSApp.keyWindow) ?? tabs.selectedDocument(in: (NSApp.keyWindow as? QuickView)?.parent)
            ?? tabs.selectedDocument(in: NSApp.mainWindow)
        // Recents and the like change with the tabs: refresh the menus either way.
        objectWillChange.send()
        guard next !== document else { return }
        document = next
        forward = next?.controller.objectWillChange.sink { _ in
            MainActor.assumeIsolated { ActiveEditor.shared.objectWillChange.send() }
        }
    }
}

/// Data for the tab strip at the top of a window.
@MainActor
final class TabStripModel: ObservableObject {
    struct Tab: Equatable {
        let id: ObjectIdentifier
        let title: String
        let edited: Bool
        let selected: Bool
        /// A new unsaved document has no path; the path items in the context menu are greyed out.
        let url: URL?
        var pinned = false
    }

    @Published private(set) var tabs: [Tab] = []
    private weak var window: NSWindow?
    private struct WeakDocument { weak var document: MarkdownDocument? }
    private var documentRefs: [ObjectIdentifier: WeakDocument] = [:]
    private var documents: [ObjectIdentifier: MarkdownDocument] { documentRefs.compactMapValues(\.document) }
    private var becameKey = Date.distantPast
    private var pendingRename: DispatchWorkItem?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(window: NSWindow) {
        self.window = window
        // didUpdate fires very often, but it only publishes when the content changed; renames and unsaved dots keep up through it.
        let names: [Notification.Name] = [WindowTabs.changed, NSWindow.didUpdateNotification]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshSoon() }
            }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameKey = Date() }
        })
        // Stop renaming when the window loses focus (as Finder does).
        observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pendingRename?.cancel() }
        })
        refresh()
    }

    /// Like Finder: clicking the name of the already selected tab and waiting one double-click interval with no second click starts renaming; double-click, clicking another tab or the window losing focus cancel it.
    /// Clicking an unselected tab only switches to it. A click that just brought the window to the front (within 0.3 s) does not count.
    func click(_ id: ObjectIdentifier) {
        pendingRename?.cancel()
        pendingRename = nil
        guard let target = documents[id], let window else { return }
        let clicks = NSApp.currentEvent.clickCountIfMouse
        let shown = WindowTabs.shared.selectedDocument(in: window)
        NibApp.log("tab click count=\(clicks) selected=\(target === shown)")
        guard target === shown else {
            if clicks == 1 { select(id) }
            return
        }
        guard clicks == 1, renaming == nil, window.isKeyWindow, Date().timeIntervalSince(becameKey) > 0.3 else { return }
        let work = DispatchWorkItem { [weak self] in self?.beginRename(id) }
        pendingRename = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    private var refreshQueued = false

    private func refreshSoon() {
        guard let window, window.isVisible, !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshQueued = false
            self?.refresh()
        }
    }

    func refresh() {
        guard let window, let group = WindowTabs.shared.group(for: window) else { return }
        documentRefs = Dictionary(uniqueKeysWithValues: group.documents.map { (ObjectIdentifier($0), WeakDocument(document: $0)) })
        let next = group.documents.map { Tab(id: ObjectIdentifier($0), title: $0.displayName, edited: $0.isDocumentEdited,
                                             selected: $0 === group.selected, url: $0.fileURL,
                                             pinned: WindowTabs.shared.isPinned($0)) }
        if next != tabs { tabs = next }
        let editing = WindowTabs.shared.renaming.map(ObjectIdentifier.init)
        if editing != renaming { renaming = editing }
    }

    static let minTabWidth: CGFloat = 96

    /// At most 180 a tab, split evenly; at the minimum the row scrolls.
    func tabWidth(available: CGFloat) -> CGFloat {
        let count = CGFloat(max(tabs.count, 1))
        return max(Self.minTabWidth, min(180, (available - (count - 1)) / count))
    }

    func select(_ id: ObjectIdentifier) {
        if let target = documents[id] { WindowTabs.shared.select(target) }
    }

    func close(_ id: ObjectIdentifier) {
        if let target = documents[id] { WindowTabs.shared.close(target) }
    }

    /// The tab being renamed. The state lives on WindowTabs: renaming an unselected tab first switches to it.
    @Published private(set) var renaming: ObjectIdentifier?

    func beginRename(_ id: ObjectIdentifier) {
        pendingRename?.cancel()
        pendingRename = nil
        NibApp.log("rename begin")
        guard let target = documents[id] else { return }
        WindowTabs.shared.renaming = target
        select(id)
        refresh()
    }

    func finishRename(_ id: ObjectIdentifier, to name: String?) {
        WindowTabs.shared.renaming = nil
        refresh()
        guard let name, let target = documents[id] else { return }
        DocumentRename.rename(target, to: name, window: window)
    }

    func togglePin(_ id: ObjectIdentifier) {
        if let target = documents[id] { WindowTabs.shared.togglePin(target) }
    }

    func closeOthers(_ id: ObjectIdentifier, rightOnly: Bool) {
        if let target = documents[id] { WindowTabs.shared.closeOthers(keeping: target, rightOnly: rightOnly) }
    }

    func hasTabsToRight(of id: ObjectIdentifier) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return false }
        return tabs[(index + 1)...].contains { !$0.pinned }
    }
}

/// Lets a bar at the top of the window leave room for the traffic lights, and offer the sidebar while it is hidden. Set by
/// TileArea on the tile in the window's top-left corner.
extension EnvironmentValues {
    @Entry var underLights = false
    @Entry var showSidebar: (@MainActor () -> Void)? = nil
}

enum TrafficLights {
    /// From the card's left edge to clear of the green light.
    static let inset: CGFloat = 78

    /// Double-clicking a bar at the top does what System Settings › Desktop & Dock asks of a title bar.
    @MainActor static func doubleClick(_ window: NSWindow?) {
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window?.performMiniaturize(nil)
        case "None": break
        default: window?.performZoom(nil)
        }
    }
}

/// The empty part of a bar at the top of the window: drags the window, as a title bar does.
struct WindowHandle: View {
    let window: NSWindow?
    var body: some View {
        Color.clear.contentShape(Rectangle())
            .onTapGesture(count: 2) { TrafficLights.doubleClick(window) }
            .gesture(WindowDragGesture())
            .allowsWindowActivationEvents(true)
    }
}

/// The document card's own bar (12-16), the counterpart of the terminal's: tabs on the left (a single document shows only
/// its name, in grey), the document's tools on the right while the pointer is on the bar.
struct DocumentBar: View {
    let window: NSWindow
    let controller: EditorController
    @StateObject private var model: TabStripModel
    @StateObject private var hover = TitlebarHover()
    @Environment(\.underLights) private var underLights
    @Environment(\.showSidebar) private var showSidebar

    init(window: NSWindow, controller: EditorController) {
        self.window = window
        self.controller = controller
        _model = StateObject(wrappedValue: TabStripModel(window: window))
    }

    var body: some View {
        HStack(spacing: 6) {
            if let showSidebar {
                SidebarButton(action: showSidebar).opacity(hover.inside ? 1 : 0)
            }
            TabStrip(model: model)
            // Its own per document: the bar stays across switches, and nothing in it may hold on to a closed one.
            TitlebarTools(controller: controller, hover: hover).id(ObjectIdentifier(controller))
        }
        .padding(.leading, underLights ? TrafficLights.inset : 0)
        .padding(.horizontal, TileHeader.inset)
        .frame(height: TileHeader.height)
        .background(WindowHandle(window: window))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(model.tabs.count > 1 ? 0.07 : 0)).frame(height: 1).allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onHover { hover.inside = $0 }
        .animation(.easeOut(duration: 0.12), value: hover.inside)
    }
}

/// Brings the hidden sidebar back; beside the traffic lights, as in Finder and Safari.
struct SidebarButton: View {
    let action: @MainActor () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) { Image(systemName: "sidebar.left").font(.system(size: 13)) }
            .buttonStyle(HoverFillStyle(hovering: hovering))
            .onHover { hovering = $0 }
            .help("Show Sidebar")
            .accessibilityLabel(Text("Show Sidebar"))
    }
}

/// Whether the mouse is over the document's bar (or the bottom band, StatusBarLayer). The tools follow Typora: hidden normally, shown when the mouse moves there.
@MainActor
final class TitlebarHover: ObservableObject {
    @Published var inside = false
}

/// A transparent view filling the title bar and laid at the very bottom, used only to sense the mouse entering and leaving. The tab strip and buttons above it do not affect the check.
final class TitlebarTracker: NSView {
    let hover: TitlebarHover

    init(hover: TitlebarHover) {
        self.hover = hover
        super.init(frame: .zero)
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func mouseEntered(with event: NSEvent) { hover.inside = true }
    override func mouseExited(with event: NSEvent) { hover.inside = false }
}

/// The group on the right of the document's bar: word count, outline, edit toggle. Source mode is reached via ⌘/ and the menu, keeping the bar simple.
/// Hidden normally; shown only when the mouse enters the bar or a panel is open.
struct TitlebarTools: View {
    @ObservedObject var controller: EditorController
    @ObservedObject var hover: TitlebarHover
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var terminals = TerminalStore.shared
    @ObservedObject private var today = TodayStore.shared

    var body: some View {
        // The bell lives in the terminal's tab bar; here only while this window's terminal is hidden and a tab waits for you,
        // and then the tools stay on screen so the count is seen without hovering.
        let bell = terminals.inboxCount > 0 && !terminals.isOpen(controller.webView?.window)
        // Today's to-dos likewise: here only while opened by shortcut with the terminal hidden.
        let window = controller.webView?.window
        let showToday = window != nil && today.openWindow === window && !terminals.isOpen(window)
        let visible = hover.inside || controller.showOutline || controller.showWordCount || bell || showToday
        HStack(spacing: 2) {
            if showToday { TodayButton(window: window) }
            if bell { InboxButton() }
            WordCountButton(controller: controller)
            OutlineButton(controller: controller)
            EditToggle(controller: controller)
        }
        .fixedSize()
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .animation(.easeOut(duration: visible ? 0.12 : 0.25), value: visible)
    }
}

/// Edit toggle: while reading, click to enter edit mode; while editing or in source mode, click to return to reading. In edit or source mode the button has a background fill to show it is "on".
/// In source mode the icon changes to a source symbol so you can tell which mode it is.
struct EditToggle: View {
    @ObservedObject var controller: EditorController

    var body: some View {
        let editing = controller.mode != .read
        TitlebarItem(active: editing, help: editing ? "Done Editing" : "Edit", action: {
            controller.setMode(editing ? .read : .edit)
        }) {
            Image(systemName: controller.mode == .source ? "chevron.left.forwardslash.chevron.right" : "square.and.pencil")
                .font(.system(size: 13))
                .foregroundStyle(editing ? .primary : .secondary)
        }
        .accessibilityLabel(Text("Edit"))
        .accessibilityAddTraits(editing ? [.isButton, .isSelected] : .isButton)
        .contextMenu { ModeItems(controller: controller) }
        // Click keeps the quick read/edit flip; the chevron (or a right-click) lists all three modes, so source mode is reachable from the title bar too.
        Menu { ModeItems(controller: controller) } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 14, height: TabMetrics.height)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Mode")
        .accessibilityLabel(Text("Mode"))
    }
}

/// The three modes as checkable items, the same titles and icons as in the View menu; shortcuts are shown there, not here, to avoid registering them twice.
private struct ModeItems: View {
    @ObservedObject var controller: EditorController

    var body: some View {
        item("Read", .read, icon: "book")
        item("Editing", .edit, icon: "square.and.pencil")
        item("Source Mode", .source, icon: "chevron.left.forwardslash.chevron.right")
    }

    private func item(_ title: String, _ mode: EditorMode, icon: String) -> some View {
        Toggle(isOn: Binding(get: { controller.mode == mode }, set: { _ in controller.setMode(mode) })) {
            Label(LocalizedStringKey(title), systemImage: icon)
        }
    }
}

/// While ⌘ is held on its own, ⌘1, ⌘2… show on the tabs; they disappear as soon as it is released or another modifier joins.
@MainActor
final class CommandHint: ObservableObject {
    static let shared = CommandHint()
    /// On the document tabs; on the terminal tabs instead while the terminal has the keyboard, since ⌘1… then switch those (12-10).
    @Published private(set) var visible = false
    @Published private(set) var terminalVisible = false
    nonisolated(unsafe) private var monitor: Any?

    private init() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            let only = event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
            MainActor.assumeIsolated { CommandHint.shared.set(only) }
            return event
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { CommandHint.shared.set(false) }
        }
    }

    private func set(_ value: Bool) {
        let terminal = value && TerminalStore.terminalHasKeyboard(NSApp.keyWindow)
        if visible != (value && !terminal) { visible = value && !terminal }
        if terminalVisible != terminal { terminalVisible = terminal }
    }

    /// The number shown on the tab at this position: ⌘1 to ⌘8 by position, ⌘9 on the last tab when there are more than eight.
    static func number(at index: Int, of count: Int) -> Int? {
        if index < 8 { return index + 1 }
        return index == count - 1 ? 9 : nil
    }
}

enum TabMetrics {
    /// Height of the small capsules: the document's tools and the status capsule's items.
    static let height: CGFloat = 20
    static let inset: CGFloat = 2
}

struct TabStrip: View {
    @ObservedObject var model: TabStripModel
    @ObservedObject private var hint = CommandHint.shared
    @State private var hovered: ObjectIdentifier?
    @State private var stripWidth: CGFloat = 0

    var body: some View {
        if model.tabs.count == 1, let tab = model.tabs.first {
            DocumentTitle(tab: tab, renaming: model.renaming == tab.id, finish: { model.finishRename(tab.id, to: $0) },
                          togglePin: { model.togglePin(tab.id) }, click: { model.click(tab.id) })
                .contextMenu { TabMenu(tab: tab, model: model) }
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            GeometryReader { geometry in
                let width = model.tabWidth(available: geometry.size.width)
                // Only as wide as the tabs (each at most 180): the rest of the bar drags the window (12-22).
                let content = width * CGFloat(model.tabs.count) + CGFloat(max(model.tabs.count - 1, 0))
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) { strip(width) }
                        .scrollDisabled(width > TabStripModel.minTabWidth)
                        .frame(width: min(geometry.size.width, content), alignment: .leading)
                        // The selected tab stays in view, also as tabs come and go beside it and the room changes.
                        .onChange(of: model.tabs.map { "\($0.id.hashValue)\($0.selected)" } + ["\(geometry.size.width)"], initial: true) {
                            guard let id = model.tabs.first(where: \.selected)?.id else { return }
                            // Twice: in a window just opened the first comes before the strip has its final layout.
                            for delay in [0.05, 0.4] {
                                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { proxy.scrollTo(id, anchor: .center) }
                            }
                        }
                }
            }
                .frame(height: TileHeader.itemHeight)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { stripWidth = $0 }
            if model.tabWidth(available: stripWidth) <= TabStripModel.minTabWidth, stripWidth > 0,
               (stripWidth - CGFloat(model.tabs.count - 1)) / CGFloat(model.tabs.count) < TabStripModel.minTabWidth {
                overflowMenu
            }
        }
    }

    /// Every tab, for the ones scrolled out of sight (12-21).
    private var overflowMenu: some View {
        Menu {
            ForEach(model.tabs, id: \.id) { tab in
                Toggle(isOn: Binding(get: { tab.selected }, set: { _ in model.select(tab.id) })) { Text(tab.title) }
            }
        } label: {
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
        }
        .menuStyle(.button)
        .buttonStyle(HoverFillStyle(hovering: false))
        .menuIndicator(.hidden)
        .fixedSize()
        .help("All Tabs")
        .accessibilityLabel(Text("All Tabs"))
    }

    private func strip(_ width: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(model.tabs.enumerated()), id: \.element.id) { index, tab in
                if index > 0 { separator(between: model.tabs[index - 1], and: tab) }
                TabButton(tab: tab, width: width, hovering: hovered == tab.id,
                          select: { model.click(tab.id) }, close: { model.close(tab.id) },
                          renaming: model.renaming == tab.id, rename: { model.beginRename(tab.id) },
                          finish: { model.finishRename(tab.id, to: $0) },
                          togglePin: { model.togglePin(tab.id) },
                          shortcut: hint.visible ? CommandHint.number(at: index, of: model.tabs.count) : nil)
                    .contextMenu { TabMenu(tab: tab, model: model) }
                    .onHover { inside in
                        if inside { hovered = tab.id } else if hovered == tab.id { hovered = nil }
                    }
            }
        }
    }

    /// Thin vertical separator between tabs; not drawn next to the selected or hovered tab, like the system segmented control.
    private func separator(between left: TabStripModel.Tab, and right: TabStripModel.Tab) -> some View {
        let hidden = left.selected || right.selected || hovered == left.id || hovered == right.id
        return Rectangle()
            .fill(Color.primary.opacity(hidden ? 0 : 0.12))
            .frame(width: 1, height: 14)
    }
}

/// A document tab, drawn as the terminal's tabs are: name at the left edge, marks on the right, the selected one filled.
private struct TabButton: View {
    let tab: TabStripModel.Tab
    let width: CGFloat
    let hovering: Bool
    let select: () -> Void
    let close: () -> Void
    var renaming = false
    var rename: () -> Void = {}
    var finish: (String?) -> Void = { _ in }
    var togglePin: () -> Void = {}
    /// Shown on the right while ⌘ is held (see CommandHint).
    var shortcut: Int? = nil

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TileHeader.radius, style: .continuous)
        HStack(spacing: 2) {
            if renaming {
                RenameField(initial: tab.title, font: .systemFont(ofSize: 13), alignment: .leading, finish: finish)
            } else {
                Text(tab.title).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if !renaming {
                if let shortcut {
                    Text(verbatim: "⌘\(shortcut)")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.08)))
                } else {
                    // The pin (12-15): filled and always shown on a pinned tab, a click unpins; an outline on hover over any
                    // other tab with a file. A pinned tab has no close button (as in VS Code).
                    if tab.url != nil, tab.pinned || (hovering && width >= 120) { PinToggle(pinned: tab.pinned, action: togglePin) }
                    if hovering, !tab.pinned {
                        CloseButton(action: close)
                    } else if tab.edited {
                        Circle().fill(.secondary).frame(width: 6, height: 6).frame(width: 18)
                    }
                }
            }
        }
        .padding(.leading, renaming ? 10 - RenameField.padding - 2 : 10)
        .padding(.trailing, 5)
        .frame(width: width, height: TileHeader.itemHeight)
        .id(tab.id)
        .foregroundStyle(tab.selected ? .primary : .secondary)
        .background(shape.fill(Color.primary.opacity(tab.selected ? 0.09 : (hovering ? 0.05 : 0))))
        .contentShape(Rectangle())
        // Click: an unselected tab is switched to; the selected one waits a moment and then enters rename (see TabStripModel.click).
        .onTapGesture(perform: select)
        .fileDrag(renaming ? nil : tab.url)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tab.edited ? Text("\(tab.title), Edited") : Text(tab.title))
        .accessibilityAddTraits(tab.selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: Text("Close Tab"), close)
        .accessibilityAction(named: Text("Rename…"), rename)
        .animation(.easeOut(duration: 0.12), value: hovering)
        .animation(.easeOut(duration: 0.12), value: tab.selected)
    }
}

/// A single document: only its name, in grey at the left of the bar. When unsaved, followed by "Edited".
private struct DocumentTitle: View {
    let tab: TabStripModel.Tab
    let renaming: Bool
    let finish: (String?) -> Void
    var togglePin: () -> Void = {}
    var click: () -> Void = {}
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            if renaming {
                RenameField(initial: tab.title, font: .systemFont(ofSize: 13), alignment: .leading, finish: finish, hugging: 360)
                    .padding(.horizontal, -RenameField.padding - 2)
            } else {
                Text(tab.title).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: click)
                    .fileDrag(tab.url)
            }
            // The pin after the name (12-15): filled and always shown when pinned, an outline on hover otherwise; a click toggles.
            if tab.url != nil, !renaming, tab.pinned || hovering {
                PinToggle(pinned: tab.pinned, action: togglePin)
            }
            if tab.edited && !renaming {
                Text("— Edited").font(.system(size: 13)).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
            }
        }
        .padding(.leading, 10)
        .frame(height: TileHeader.itemHeight)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityElement(children: .combine)
    }
}

/// Tab context menu: close actions on top, path actions below, same order as Safari's tab menu.
private struct TabMenu: View {
    let tab: TabStripModel.Tab
    let model: TabStripModel

    var body: some View {
        Button("Rename…") { model.beginRename(tab.id) }
        Button(tab.pinned ? "Unpin Tab" : "Pin Tab") { model.togglePin(tab.id) }
            .disabled(tab.url == nil)
        Divider()
        Button("Close Tab") { model.close(tab.id) }
        Button("Close Other Tabs") { model.closeOthers(tab.id, rightOnly: false) }
            .disabled(model.tabs.count < 2)
        Button("Close Tabs to the Right") { model.closeOthers(tab.id, rightOnly: true) }
            .disabled(!model.hasTabsToRight(of: tab.id))
        Divider()
        Button("Copy Path") {
            guard let path = tab.url?.path else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        }
        .disabled(tab.url == nil)
        Button("Reveal in Finder") {
            if let url = tab.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .disabled(tab.url == nil)
    }
}

/// The pin beside a tab's name: filled when the tab is pinned (a click unpins), an outline when it is not (a click pins).
private struct PinToggle: View {
    let pinned: Bool
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: pinned ? "pin.fill" : "pin")
                .font(.system(size: 10, weight: .medium))
                .rotationEffect(.degrees(45))
                .foregroundStyle(pinned || hovering ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                .frame(width: 18, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(pinned ? "Unpin Tab" : "Pin Tab")
        .accessibilityLabel(Text(pinned ? "Unpin Tab" : "Pin Tab"))
    }
}

/// A tab's close button, for document and terminal tabs alike: on hover a soft circle comes up behind the cross and the
/// cross darkens, pressed the circle deepens (as in Safari and Otty), so it reads as a button before it is clicked (12-10).
struct CloseButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
        }
        .buttonStyle(HoverFillStyle(hovering: hovering, shape: .circle, size: 18))
        .onHover { hovering = $0 }
        .help("Close Tab")
        .accessibilityLabel(Text("Close Tab"))
    }
}

/// Icon buttons in bars: secondary at rest; on hover a light fill behind and the icon in the primary colour; pressed a deeper fill.
struct HoverFillStyle: ButtonStyle {
    enum Shape { case circle, rounded }
    let hovering: Bool
    var shape: Shape = .rounded
    var size: CGFloat = 26
    /// Wider than tall, for an icon with a number.
    var width: CGFloat? = nil
    var tint: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        let fill = Color.primary.opacity(configuration.isPressed ? 0.16 : (hovering ? 0.08 : 0))
        configuration.label
            .foregroundStyle(tint ?? (hovering ? Color.primary : Color.secondary))
            .frame(width: width ?? size, height: size)
            .background {
                switch shape {
                case .circle: Circle().fill(fill)
                case .rounded: RoundedRectangle(cornerRadius: 6, style: .continuous).fill(fill)
                }
            }
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.1), value: hovering)
    }
}

/// Same glass capsule background as the mode switch in the toolbar. On macOS 26 and later it uses the system Liquid Glass; earlier systems fall back to a translucent material.
struct GlassCapsule: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(.regular, in: Capsule(style: .continuous))
        } else {
            content.background(.regularMaterial, in: Capsule(style: .continuous))
        }
    }
}

extension View {
    /// Dragging hands over the document's file, as a file dragged from Finder or the sidebar (12-11): dropped on a
    /// terminal it types the path, on Finder or another app it opens there. Untitled documents have no file to drag.
    @ViewBuilder func fileDrag(_ url: URL?) -> some View {
        if let url { onDrag { NSItemProvider(object: url as NSURL) } } else { self }
    }
}
