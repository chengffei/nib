import Combine
import SwiftUI

/// Nib manages its own tabs instead of using system tab groups: with two or more tabs the system forces its own tab bar, which would make the top two rows tall.
/// Each document is still its own NSDocument window (saving and Versions are unchanged); the tabs of a group are stacked in the same spot, only the selected one is on screen and the rest are tucked away.
@MainActor
final class WindowTabs {
    static let shared = WindowTabs()
    static let changed = Notification.Name("NibTabsChanged")
    /// A tab group went away (its last tab closed); the object is the group's id (see groupID).
    static let groupClosed = Notification.Name("NibTabGroupClosed")

    private final class Group {
        var windows: [NSWindow] = []
        weak var selected: NSWindow?
    }

    private var groups: [Group] = []
    /// The document window being renamed (the tab strip shows a text field).
    weak var renaming: NSWindow? { didSet { if oldValue !== renaming { post() } } }
    private weak var lastActive: Group?
    /// Closed tabs, most recent last; ⇧⌘T reopens them in that order. New unsaved documents have no path and are not recorded.
    private var closedURLs: [URL] = []
    /// Observers that wait for the unsaved-changes sheet to go away during a bulk close, keyed by window and removed after use.
    private var sheetObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
    /// When a new window comes on screen the system makes old and new windows take focus in turn; focus changes in this period are not treated as tab switches.
    private var adopting = 0
    /// A new tab's window being lined up out of sight. The terminal stays where it is seen until the window is shown
    /// (TerminalSlotView.sync): moved at once, it left the old window blank for a moment (12-16).
    private(set) weak var arriving: NSWindow?

    // MARK: Pinned tabs (12-09, as in VS Code)
    // A pinned tab sits at the left of its group and opens again at the next launch. ⌘W leaves it open (VS Code's
    // default); closing it from its menu or the red light unpins it; quitting keeps it. Pinned windows in pin order.
    private var pinned: [ObjectIdentifier] = []
    /// Files to pin as they open at launch, in order; nothing is saved before they were all looked for.
    private var launchPins: [URL] = []
    private var pinsRestored = false
    /// Quitting: windows closing on the way out stay pinned.
    var quitting = false
    static let pinsKey = "pinnedDocuments"

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated { WindowTabs.shared.remove(window) }
        }
        // A tucked-away tab brought to the front from the Window menu or elsewhere also counts as switching to it.
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                WindowTabs.shared.didActivate(window)
                TerminalWindow.noteKey(window)
            }
        }
    }

    /// A new document window arrives: join the group currently in use, placed after the selected tab and stacked in the same spot.
    func adopt(_ window: NSWindow) {
        guard group(of: window) == nil else { return }
        AppDelegate.showInDock()
        ExplicitSave.apply(to: window)
        window.tabbingMode = .disallowed
        // Switching tabs hides one window and shows another; the system's window pop-up animation would make it look like a new window opened.
        window.animationBehavior = .none
        // The document just opened is added to Recents; cleared if that is turned off in Settings. Window restoration is also aligned with the setting here.
        AppSettings.applyHistory(window: window)
        AppSettings.applyChrome(window)
        // A file pinned last time, opening at launch: pinned again.
        var launchPin = false
        if let url = Self.fileURL(of: window), let order = launchPins.firstIndex(of: url) {
            launchPins[order] = URL(fileURLWithPath: "/")
            pinned.append(ObjectIdentifier(window))
            launchPin = true
        }
        // Opened from a terminal window: the document takes that window's place and its terminal, in a group of its own.
        if let host = TerminalWindow.claimant, host.isVisible, host.successor == nil {
            let group = Group()
            group.windows = [window]
            group.selected = window
            groups.append(group)
            lastActive = group
            // The old window stays on screen, showing the terminals it handed over, until the new one is drawn (12-16: the
            // document zoomed in over the desktop, without the terminal for a tenth of a second).
            host.successor = ObjectIdentifier(group)
            TerminalStore.shared.transfer(from: ObjectIdentifier(host), to: ObjectIdentifier(group))
            reveal(window, at: host.frame, in: group, settle: 0.06) { host.closeWithoutAsking() }
            post()
            return
        }
        guard let target = activeGroup(), let current = target.selected, current !== window else {
            let group = Group()
            group.windows = [window]
            group.selected = window
            groups.append(group)
            lastActive = group
            post()
            return
        }
        // Opening at launch beside a document already shown: it takes its place on the left, out of sight.
        if launchPin {
            target.windows.append(window)
            arrange(target)
            window.setFrame(current.frame, display: false)
            // The document controller shows the window after this: keep it invisible until it can be tucked away.
            window.alphaValue = 0
            DispatchQueue.main.async {
                if target.selected !== window { window.orderOut(nil) }
                window.alphaValue = 1
            }
            post()
            return
        }
        let pinnedCount = target.windows.filter(isPinned).count
        let index = max(pinnedCount, target.windows.firstIndex { $0 === current }.map { $0 + 1 } ?? target.windows.count)
        target.windows.insert(window, at: index)
        target.selected = window
        lastActive = target
        NibApp.log("tabs adopt, group size \(target.windows.count)")
        reveal(window, at: current.frame, in: target) {
            for other in target.windows where other !== target.selected && other.isVisible { other.orderOut(nil) }
            self.replaceUntitled(current, with: window)
        }
    }

    /// Shows a new window exactly where another stands, without a flicker: lined up out of sight, shown at once, and only
    /// then is the old one put away (`done`).
    private func reveal(_ window: NSWindow, at frame: NSRect, in group: Group, settle: Double = 0, done: @escaping @MainActor () -> Void) {
        window.setFrame(frame, display: false)
        // The system first offsets the new window (cascade); keep it transparent and reveal it after aligning, otherwise you would see it jump.
        window.alphaValue = 0
        arriving = window
        adopting += 1
        DispatchQueue.main.async {
            guard group.selected === window else {
                self.adopting -= 1
                window.alphaValue = 1
                if self.arriving === window { self.arriving = nil }
                done()
                return
            }
            // The system zooms a new document window in over a sixth of a second, whatever its animationBehavior says, and that
            // was still running as the window was shown. Put away and brought back, it stands still, as on a tab switch.
            window.orderOut(nil)
            window.setFrame(frame, display: true)
            window.makeKeyAndOrderFront(nil)
            self.adopting -= 1
            // The cascade may only take effect after this, so align once more on a later tick, then reveal it and tuck away the old one.
            DispatchQueue.main.asyncAfter(deadline: .now() + settle) {
                if window.frame != frame { window.setFrame(frame, display: true) }
                if self.arriving === window { self.arriving = nil }
                window.alphaValue = 1
                self.post()
                // The old window stays underneath for two frames, or the desktop could show through; no longer, since the canvas
                // blurs what is behind and looks darker over it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.034) { done() }
            }
        }
    }

    func tabs(for window: NSWindow) -> (windows: [NSWindow], selected: NSWindow?) {
        guard let group = group(of: window) else { return ([window], window) }
        return (group.windows, group.selected)
    }

    /// Identifies the tab group the window is in (the terminal drawer belongs to the group, not to one tab).
    func groupID(of window: NSWindow) -> ObjectIdentifier? {
        group(of: window).map(ObjectIdentifier.init)
    }

    /// Whether this window is the one currently shown in its group.
    func isSelected(_ window: NSWindow) -> Bool {
        guard let group = group(of: window) else { return true }
        return group.selected === window
    }

    func select(_ window: NSWindow) {
        guard let group = group(of: window) else {
            window.makeKeyAndOrderFront(nil)
            return
        }
        lastActive = group
        guard let current = group.selected, current !== window else {
            window.makeKeyAndOrderFront(nil)
            return
        }
        group.selected = window
        window.setFrame(current.frame, display: true)
        window.makeKeyAndOrderFront(nil)
        current.orderOut(nil)
        post()
    }

    /// Switch to the previous or next tab, wrapping around at the ends.
    func selectAdjacent(_ offset: Int) {
        guard let group = activeGroup(), group.windows.count > 1, let current = group.selected,
              let index = group.windows.firstIndex(where: { $0 === current }) else { return }
        let count = group.windows.count
        select(group.windows[(index + offset + count) % count])
    }

    /// ⌘1 to ⌘8 switch by position; ⌘9 goes to the last one.
    func select(number: Int) {
        guard let group = activeGroup(), !group.windows.isEmpty else { return }
        let index = number == 9 ? group.windows.count - 1 : number - 1
        guard index < group.windows.count else { return }
        NibApp.log("select tab \(number) of \(group.windows.count)")
        select(group.windows[index])
    }

    /// Close a tab. A tucked-away tab is switched to first and then closed: the unsaved-changes sheet must attach to a visible window.
    func close(_ window: NSWindow) {
        select(window)
        window.performClose(nil)
    }

    /// Close the other tabs in the group (with only = nil, only those to its right). It is brought to the front first; the rest are in the background.
    /// Tabs with unsaved changes are switched to one by one and asked about; if the user cancels, stop and leave the remaining ones open.
    func closeOthers(keeping window: NSWindow, rightOnly: Bool) {
        guard let group = group(of: window), let index = group.windows.firstIndex(where: { $0 === window }) else { return }
        // Pinned tabs stay, as in VS Code.
        let targets = (rightOnly ? Array(group.windows[(index + 1)...]) : group.windows.filter { $0 !== window }).filter { !isPinned($0) }
        select(window)
        closeInTurn(targets, thenSelect: window)
    }

    private func closeInTurn(_ list: [NSWindow], thenSelect keep: NSWindow) {
        guard let window = list.first else {
            select(keep)
            return
        }
        let rest = Array(list.dropFirst())
        guard window.isDocumentEdited else {
            window.performClose(nil)
            closeInTurn(rest, thenSelect: keep)
            return
        }
        select(window)
        let key = ObjectIdentifier(window)
        sheetObservers[key] = NotificationCenter.default.addObserver(forName: NSWindow.didEndSheetNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated {
                let tabs = WindowTabs.shared
                if let token = tabs.sheetObservers.removeValue(forKey: key) { NotificationCenter.default.removeObserver(token) }
                // After the sheet goes away the window only closes on the next tick; if it is still there, the user cancelled, so stop on it.
                DispatchQueue.main.async {
                    guard tabs.group(of: window) == nil else { return }
                    tabs.closeInTurn(rest, thenSelect: keep)
                }
            }
        }
        window.performClose(nil)
    }

    /// ⇧⌘T: reopen the most recently closed tab. Files that were deleted or moved are skipped and the search continues; one that is already open is just brought to the front by the system.
    func reopenClosed() {
        while let url = closedURLs.popLast() {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            NibApp.log("reopen closed tab")
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
            return
        }
    }

    private func didActivate(_ window: NSWindow) {
        guard adopting == 0, let group = group(of: window) else { return }
        lastActive = group
        if group.selected !== window { select(window) }
    }

    private func remove(_ window: NSWindow) {
        // Nib keeps running with no windows: give the closed tab's engine back to the pool (see EditorPool.recycle).
        EditorHibernator.shared.recycle(in: window)
        if NibApp.debug {
            weak var gone = window
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                NibApp.log("after close: window alive=\(gone != nil) engines=\(EditorWebView.all.allObjects.count)")
            }
        }
        guard let group = group(of: window), let index = group.windows.firstIndex(where: { $0 === window }) else { return }
        if let url = NSDocumentController.shared.document(for: window)?.fileURL {
            closedURLs.removeAll { $0 == url }
            closedURLs.append(url)
        }
        group.windows.remove(at: index)
        if !quitting { pinned.removeAll { $0 == ObjectIdentifier(window) } }
        if group.windows.isEmpty {
            groups.removeAll { $0 === group }
            NotificationCenter.default.post(name: Self.groupClosed, object: ObjectIdentifier(group), userInfo: ["frame": window.frame])
            if groups.isEmpty { AppDelegate.hideFromDockIfIdle() }
        } else if group.selected === window || group.selected == nil {
            // The tab being closed is the visible one: bring its neighbour to the front before it disappears, so a window is always on screen and the app does not conclude everything was closed.
            let next = group.windows[min(index, group.windows.count - 1)]
            group.selected = next
            next.setFrame(window.frame, display: true)
            next.makeKeyAndOrderFront(nil)
        }
        post()
    }

    private func group(of window: NSWindow) -> Group? {
        groups.first { $0.windows.contains { $0 === window } }
    }

    private func activeGroup() -> Group? {
        for window in [NSApp.keyWindow, NSApp.mainWindow].compactMap({ $0 }) {
            if let group = group(of: window) { return group }
        }
        if let lastActive, groups.contains(where: { $0 === lastActive }) { return lastActive }
        return groups.last
    }

    private func post() {
        savePins()
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    // MARK: Pinning

    func isPinned(_ window: NSWindow) -> Bool { pinned.contains(ObjectIdentifier(window)) }

    /// Pin or unpin a tab; a pinned tab moves to the end of the pinned ones, an unpinned one just after them.
    func togglePin(_ window: NSWindow) {
        guard let group = group(of: window), Self.fileURL(of: window) != nil else { return }
        let id = ObjectIdentifier(window)
        if let at = pinned.firstIndex(of: id) {
            pinned.remove(at: at)
        } else {
            let others = group.windows.filter(isPinned).map(ObjectIdentifier.init)
            let after = others.compactMap { pinned.firstIndex(of: $0) }.max().map { $0 + 1 } ?? pinned.count
            pinned.insert(id, at: after)
        }
        arrange(group)
        post()
    }

    /// Pinned tabs first in pin order, the rest as they were.
    private func arrange(_ group: Group) {
        let pins = group.windows.filter(isPinned).sorted { a, b in
            (pinned.firstIndex(of: ObjectIdentifier(a)) ?? 0) < (pinned.firstIndex(of: ObjectIdentifier(b)) ?? 0)
        }
        group.windows = pins + group.windows.filter { !isPinned($0) }
    }

    private static func fileURL(of window: NSWindow) -> URL? {
        NSDocumentController.shared.document(for: window)?.fileURL?.standardizedFileURL
    }

    /// The pinned files, saved whenever the tabs change (renames included) and as a quit begins.
    func savePins() {
        // Quitting: the list was saved as the quit began (TerminalGuard.confirmQuit). The windows closing on the way out
        // must not save again: each save saw fewer windows, and the last one left no pins at all (12-11).
        guard pinsRestored, !quitting else { return }
        let windows = groups.flatMap(\.windows)
        let paths = pinned.compactMap { id in windows.first { ObjectIdentifier($0) == id }.flatMap(Self.fileURL(of:))?.path }
        if UserDefaults.standard.stringArray(forKey: Self.pinsKey) != paths { UserDefaults.standard.set(paths, forKey: Self.pinsKey) }
    }

    /// At launch: open last time's pinned files on the left. When Nib was opened on its own (no file), the empty
    /// Untitled document it starts with gives way to them.
    func restorePins() {
        let urls = (UserDefaults.standard.stringArray(forKey: Self.pinsKey) ?? []).map { URL(fileURLWithPath: $0).standardizedFileURL }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else { pinsRestored = true; return }
        launchPins = urls
        var left = urls.count
        for url in urls {
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { document, _, _ in
                MainActor.assumeIsolated {
                    // Already open (Nib was opened on that file): pin the window it has.
                    if let window = document?.windowControllers.first?.window, !self.isPinned(window), let group = self.group(of: window) {
                        self.pinned.append(ObjectIdentifier(window))
                        self.arrange(group)
                    }
                    left -= 1
                    guard left == 0 else { return }
                    self.launchPins = []
                    self.pinned.sort { a, b in
                        let all = self.groups.flatMap(\.windows)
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
    private func replaceUntitled(_ old: NSWindow, with window: NSWindow) {
        guard Self.fileURL(of: window) != nil, let document = NSDocumentController.shared.document(for: old),
              document.fileURL == nil, !document.isDocumentEdited else { return }
        NibApp.log("untitled replaced")
        old.close()
    }

    /// The Untitled document a plain launch creates, still empty and untouched: closed once pinned files are open.
    private func closeEmptyUntitled() {
        for document in NSDocumentController.shared.documents where document.fileURL == nil && !document.isDocumentEdited {
            guard let window = document.windowControllers.first?.window, let group = group(of: window), group.windows.count > 1 else { continue }
            if group.selected === window, let first = group.windows.first(where: { $0 !== window }) { select(first) }
            window.close()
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
    /// Weak: the model lives in the window's own title bar, so strong references would keep every closed tab's window alive.
    private struct WeakWindow { weak var window: NSWindow? }
    private var windowRefs: [ObjectIdentifier: WeakWindow] = [:]
    private var windows: [ObjectIdentifier: NSWindow] { windowRefs.compactMapValues(\.window) }
    private var becameKey = Date.distantPast
    private var pendingRename: DispatchWorkItem?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init(window: NSWindow) {
        self.window = window
        // didUpdate fires very often, but it only publishes when the content changed, at the cost of comparing a few strings; renames and unsaved dots keep up through it.
        let names: [Notification.Name] = [WindowTabs.changed, NSWindow.didUpdateNotification]
        // Every window has a model and didUpdate fires for any window on nearly every event: a window not on screen (a tab in
        // the background) skips it, and several notifications in one pass make one refresh (12-10).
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
    /// Clicking an unselected tab only switches to it. A click that just brought the window to the front (within 0.3 s) does not count, so switching back to Nib does not start a rename.
    /// Use only a single-click gesture and detect double-clicks via the event's clickCount: when SwiftUI has both single- and double-click gestures, the single click waits for the double-click timeout, so tab switching would lag.
    func click(_ id: ObjectIdentifier) {
        pendingRename?.cancel()
        pendingRename = nil
        guard let target = windows[id], let window else { return }
        let clicks = NSApp.currentEvent.clickCountIfMouse
        NibApp.log("tab click count=\(clicks) selected=\(target === window)")
        guard target === window else {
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
        guard let window else { return }
        let (list, selected) = WindowTabs.shared.tabs(for: window)
        windowRefs = Dictionary(uniqueKeysWithValues: list.map { (ObjectIdentifier($0), WeakWindow(window: $0)) })
        let next = list.map { Tab(id: ObjectIdentifier($0), title: $0.title, edited: $0.isDocumentEdited, selected: $0 === selected,
                                     url: NSDocumentController.shared.document(for: $0)?.fileURL,
                                     pinned: WindowTabs.shared.isPinned($0)) }
        if next != tabs { tabs = next }
        let editing = WindowTabs.shared.renaming.map(ObjectIdentifier.init)
        if editing != renaming { renaming = editing }
    }

    static let minTabWidth: CGFloat = 96

    /// At most 180 a tab, split evenly; at the minimum the row scrolls, as the terminal's does (12-17: squeezed further,
    /// tabs in a narrow card were left without a name).
    func tabWidth(available: CGFloat) -> CGFloat {
        let count = CGFloat(max(tabs.count, 1))
        return max(Self.minTabWidth, min(180, (available - (count - 1)) / count))
    }

    func select(_ id: ObjectIdentifier) {
        if let target = windows[id] { WindowTabs.shared.select(target) }
    }

    func close(_ id: ObjectIdentifier) {
        if let target = windows[id] { WindowTabs.shared.close(target) }
    }

    /// The tab being renamed. The state lives on WindowTabs: renaming an unselected tab first switches to it, after which the tab strip of another window is what is displayed.
    @Published private(set) var renaming: ObjectIdentifier?

    func beginRename(_ id: ObjectIdentifier) {
        pendingRename?.cancel()
        pendingRename = nil
        NibApp.log("rename begin")
        guard let target = windows[id] else { return }
        WindowTabs.shared.renaming = target
        select(id)
        refresh()
    }

    func finishRename(_ id: ObjectIdentifier, to name: String?) {
        WindowTabs.shared.renaming = nil
        refresh()
        guard let name, let target = windows[id] else { return }
        DocumentRename.rename(target, to: name)
    }

    func togglePin(_ id: ObjectIdentifier) {
        if let target = windows[id] { WindowTabs.shared.togglePin(target) }
    }

    func closeOthers(_ id: ObjectIdentifier, rightOnly: Bool) {
        if let target = windows[id] { WindowTabs.shared.closeOthers(keeping: target, rightOnly: rightOnly) }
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
            TitlebarTools(controller: controller, hover: hover)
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

    var body: some View {
        if model.tabs.count == 1, let tab = model.tabs.first {
            DocumentTitle(tab: tab, renaming: model.renaming == tab.id, finish: { model.finishRename(tab.id, to: $0) },
                          togglePin: { model.togglePin(tab.id) }, click: { model.click(tab.id) })
                .contextMenu { TabMenu(tab: tab, model: model) }
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            GeometryReader { geometry in
                let width = model.tabWidth(available: geometry.size.width)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) { strip(width) }
                        .scrollDisabled(width > TabStripModel.minTabWidth)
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
        }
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
