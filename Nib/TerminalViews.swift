import GhosttyTerminal
import SwiftUI

// Tiles, as in a tiling window manager: with the terminal open, the document and the terminal are two cards with a gap
// around and between them; the card that has the keyboard carries an accent outline. With the terminal closed the
// document fills the window as before. The gap between the cards is the handle for resizing.

/// Which side of the window the workspace sidebar sits on.
enum SidebarSide: String, CaseIterable, Identifiable {
    case left, right
    var id: String { rawValue }
    var label: LocalizedStringKey { self == .left ? "Left" : "Right" }
    var edge: Edge { self == .left ? .leading : .trailing }
}

/// Places [document, terminal gap, terminal, sidebar gap, sidebar]. A Layout rather than stacks that switch with
/// positions or with opening: the subviews never change, so the document's web view is never rebuilt.
/// The sidebar takes a full-height column on its side; the terminal shares the rest with the document.
struct TileLayout: Layout {
    var tiled: Bool
    var terminalOpen: Bool
    var position: TerminalPosition
    var terminalSize: CGFloat
    var sidebarShown: Bool
    var sidebarSide: SidebarSide
    var sidebarWidth: CGFloat

    /// 6 pt (was 8, 12-09: read too wide): still enough to tell the cards apart and to grab a gap to resize.
    static let inset: CGFloat = 6
    static let gap: CGFloat = 6
    /// The document keeps at least this much room.
    static let minMain: CGFloat = 160

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 5 else { return }
        func place(_ index: Int, _ rect: CGRect) {
            subviews[index].place(at: rect.origin, proposal: ProposedViewSize(width: max(rect.width, 0), height: max(rect.height, 0)))
        }
        let hidden = CGRect(origin: bounds.origin, size: .zero)
        guard tiled else {
            place(0, bounds)
            for index in 1...4 { place(index, hidden) }
            return
        }
        let gap = Self.gap
        var area = bounds.insetBy(dx: Self.inset, dy: Self.inset)
        if sidebarShown {
            let width = max(0, min(sidebarWidth, area.width - gap - Self.minMain))
            if sidebarSide == .left {
                place(4, CGRect(x: area.minX, y: area.minY, width: width, height: area.height))
                place(3, CGRect(x: area.minX + width, y: area.minY, width: gap, height: area.height))
                area = CGRect(x: area.minX + width + gap, y: area.minY, width: area.width - width - gap, height: area.height)
            } else {
                place(4, CGRect(x: area.maxX - width, y: area.minY, width: width, height: area.height))
                place(3, CGRect(x: area.maxX - width - gap, y: area.minY, width: gap, height: area.height))
                area = CGRect(x: area.minX, y: area.minY, width: area.width - width - gap, height: area.height)
            }
        } else {
            place(3, hidden)
            place(4, hidden)
        }
        guard terminalOpen else {
            place(0, area)
            place(1, hidden)
            place(2, hidden)
            return
        }
        // The terminal can take the whole area: dragged to within `snap` of the far edge (or maximized from its tab bar),
        // the document folds away and only the gap stays at that edge, to drag it back. At the bottom the gap moves into
        // the window's top margin instead, so the terminal's top lines up with the sidebar (12-09: it sat 6 pt lower);
        // at the sides the margin may hold the sidebar's own gap, so it stays in the area. Short of that the document keeps minMain.
        let snap: CGFloat = 80
        let inset = Self.inset
        func size(available: CGFloat) -> CGFloat? {
            terminalSize >= available - snap ? nil : max(0, min(terminalSize, available - Self.minMain))
        }
        switch position {
        case .bottom:
            if let height = size(available: area.height - gap) {
                place(0, CGRect(x: area.minX, y: area.minY, width: area.width, height: area.height - height - gap))
                place(1, CGRect(x: area.minX, y: area.maxY - height - gap, width: area.width, height: gap))
                place(2, CGRect(x: area.minX, y: area.maxY - height, width: area.width, height: height))
            } else {
                place(0, CGRect(origin: area.origin, size: .zero))
                place(1, CGRect(x: area.minX, y: area.minY - inset, width: area.width, height: inset))
                place(2, area)
            }
        case .left:
            if let width = size(available: area.width - gap) {
                place(2, CGRect(x: area.minX, y: area.minY, width: width, height: area.height))
                place(1, CGRect(x: area.minX + width, y: area.minY, width: gap, height: area.height))
                place(0, CGRect(x: area.minX + width + gap, y: area.minY, width: area.width - width - gap, height: area.height))
            } else {
                place(2, CGRect(x: area.minX, y: area.minY, width: area.width - gap, height: area.height))
                place(1, CGRect(x: area.maxX - gap, y: area.minY, width: gap, height: area.height))
                place(0, CGRect(origin: CGPoint(x: area.maxX, y: area.minY), size: .zero))
            }
        case .right:
            if let width = size(available: area.width - gap) {
                place(0, CGRect(x: area.minX, y: area.minY, width: area.width - width - gap, height: area.height))
                place(1, CGRect(x: area.maxX - width - gap, y: area.minY, width: gap, height: area.height))
                place(2, CGRect(x: area.maxX - width, y: area.minY, width: width, height: area.height))
            } else {
                place(0, CGRect(origin: area.origin, size: .zero))
                place(1, CGRect(x: area.minX, y: area.minY, width: gap, height: area.height))
                place(2, CGRect(x: area.minX + gap, y: area.minY, width: area.width - gap, height: area.height))
            }
        }
    }
}

/// The content of a document window as tiles: the document, the terminal when open, the sidebar when pinned. With neither,
/// the document fills the window as before. The focus outline (accent) only shows while the terminal is open: with one
/// place to type there is nothing to tell apart.
struct TileArea<Main: View, Sidebar: View>: View {
    let window: NSWindow?
    let sidebarShown: Bool
    @ViewBuilder let main: Main
    @ViewBuilder let sidebar: Sidebar

    @ObservedObject private var store = TerminalStore.shared
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        let open = store.isOpen(window)
        let tiled = open || sidebarShown
        let key = activeState == .key
        let terminalFocused = store.isFocused(window)
        let position = settings.terminalPosition
        let card = RoundedRectangle(cornerRadius: 10, style: .continuous)
        TileLayout(tiled: tiled, terminalOpen: open, position: position,
                   terminalSize: position == .bottom ? settings.terminalHeight : settings.terminalWidth,
                   sidebarShown: sidebarShown, sidebarSide: settings.sidebarSide, sidebarWidth: settings.sidebarWidth) {
            main
                .background(Color(nsColor: settings.chromeColor))
                .clipShape(RoundedRectangle(cornerRadius: tiled ? 10 : 0, style: .continuous))
                .overlay { if tiled { TileOutline(focused: open && key && !terminalFocused) } }
            // Hidden tiles are empty placeholders: a Layout cannot shrink a view below its ideal size,
            // so a hidden tab bar placed at zero size still drew in the window's corner (12-09).
            if open { TileGap(kind: .terminal(position), area: area) } else { Color.clear }
            if open {
                TerminalTile(window: window)
                    .clipShape(card)
                    .overlay { TileOutline(focused: key && terminalFocused) }
            } else {
                Color.clear
            }
            if sidebarShown { TileGap(kind: .sidebar(settings.sidebarSide), area: area) } else { Color.clear }
            if sidebarShown {
                sidebar
                    .background(Color(nsColor: settings.chromeColor))
                    .clipShape(card)
                    .overlay { TileOutline(focused: false) }
            } else {
                Color.clear
            }
        }
        .background(Color.primary.opacity(tiled ? 0.07 : 0))
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { area = $0 }
    }

    /// The size of the tiled area, so a drag that starts from a maximized terminal starts from its real size.
    @State private var area: CGSize = .zero
}

/// Hairline around a card; the accent colour on the card that has the keyboard.
private struct TileOutline: View {
    let focused: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(focused ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.1), lineWidth: focused ? 1.5 : 1)
            .allowsHitTesting(false)
    }
}

/// A gap between cards; drag it to resize the terminal or the sidebar.
private struct TileGap: View {
    enum Kind {
        case terminal(TerminalPosition)
        case sidebar(SidebarSide)
    }
    let kind: Kind
    /// The whole tiled area: the most the terminal can really be, however large its stored size (maximized).
    let area: CGSize
    @ObservedObject private var settings = AppSettings.shared
    @State private var start: Double?

    var body: some View {
        let vertical: Bool = { if case .terminal(.bottom) = kind { return false }; return true }()
        Color.clear
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { (vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
            }
            // Measured in window coordinates: the gap moves as the tile resizes, so in its own coordinates the
            // translation fed back on itself and the divider shook while dragged (12-09).
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    switch kind {
                    case .terminal(.bottom):
                        let base = start ?? min(settings.terminalHeight, area.height - TileLayout.inset * 2 - TileLayout.gap)
                        start = base
                        settings.terminalHeight = min(TerminalSize.maximized, max(100, base - value.translation.height))
                    case .terminal(let position):
                        let base = start ?? min(settings.terminalWidth, area.width - TileLayout.inset * 2 - TileLayout.gap)
                        start = base
                        let delta = position == .left ? value.translation.width : -value.translation.width
                        settings.terminalWidth = min(TerminalSize.maximized, max(240, base + delta))
                    case .sidebar(let side):
                        let base = start ?? settings.sidebarWidth
                        start = base
                        let delta = side == .left ? value.translation.width : -value.translation.width
                        settings.sidebarWidth = min(420, max(180, base + delta))
                    }
                }
                .onEnded { _ in start = nil })
    }
}

/// The terminal card: a tab bar (one tab per shell), then the shell of the selected tab.
/// In a terminal window (`inWindow`) the card fills the window and the bar offers opening a document instead of hiding.
struct TerminalTile: View {
    let window: NSWindow?
    var inWindow = false
    @ObservedObject private var store = TerminalStore.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        VStack(spacing: 0) {
            TerminalTabBar(window: window, inWindow: inWindow)
            TerminalSlot(revision: store.revision, open: inWindow || store.isOpen(window))
        }
        .background(Color(nsColor: settings.chromeColor))
    }
}

/// As in Otty (12-09): the tabs share the bar's width equally, each label at its left edge, the selected one filled; when
/// they no longer fit at a minimum width the row scrolls. Then, on the right: new tab, the inbox bell (it reports on terminals,
/// so it lives here rather than among the document's tools), a layout menu (position and maximize) and hide.
private struct TerminalTabBar: View {
    let window: NSWindow?
    let inWindow: Bool
    @ObservedObject private var store = TerminalStore.shared
    @ObservedObject private var settings = AppSettings.shared

    static let minTabWidth: CGFloat = 96

    var body: some View {
        HStack(spacing: 2) {
            // Refreshed every second while shown: a tab is labelled by the program running in it, which changes without any event.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                GeometryReader { geometry in
                    let tabs = store.tabs(of: window)
                    let selected = store.selected(in: window)
                    let spacing: CGFloat = 2
                    let fitted = (geometry.size.width - spacing * CGFloat(max(tabs.count - 1, 0))) / CGFloat(max(tabs.count, 1))
                    let width = max(Self.minTabWidth, fitted)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: spacing) {
                            ForEach(tabs) { session in
                                TerminalTabItem(session: session, selected: session === selected, window: window,
                                                canClose: tabs.count > 1 || !inWindow)
                                    .frame(width: width)
                            }
                        }
                    }
                    .scrollDisabled(fitted >= Self.minTabWidth)
                }
            }
            .frame(height: 24)
            BarButton(symbol: "plus", help: "New Terminal Tab") { store.newTab(in: window) }
            InboxButton(inTerminalBar: true)
            layoutMenu
            if inWindow {
                BarButton(symbol: "doc.badge.plus", help: "Open Document…") { NSDocumentController.shared.openDocument(nil) }
            } else {
                BarButton(symbol: "xmark", help: "Hide Terminal") { store.hide(window) }
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .frame(height: 32)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(0.07)).frame(height: 1) }
    }

    /// Where the terminal sits, and (beside a document) maximize: one menu instead of two look-alike buttons.
    private var layoutMenu: some View {
        Menu {
            Picker(selection: $settings.terminalPosition) {
                ForEach(TerminalPosition.allCases) { Text($0.label).tag($0) }
            } label: { EmptyView() }
                .pickerStyle(.inline)
            if !inWindow {
                Divider()
                let maximized = TerminalSize.isMaximized(settings)
                Button(maximized ? "Restore Terminal Size" : "Maximize Terminal") {
                    TerminalSize.toggleMaximized(settings)
                    if let window, let session = store.selected(in: window) { window.makeFirstResponder(session.view) }
                }
            }
        } label: {
            Image(systemName: settings.terminalPosition.symbol).frame(width: 22, height: 22)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Terminal Layout"))
        .accessibilityLabel(Text("Terminal Layout"))
    }
}

/// An icon button of the tab bar: borderless, 22 pt square, with a tooltip and a spoken label.
private struct BarButton: View {
    let symbol: String
    let help: LocalizedStringKey
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 22, height: 22).contentShape(Rectangle()) }
            .buttonStyle(.borderless)
            .help(help)
            .accessibilityLabel(Text(help))
    }
}

/// One terminal tab. Click selects, double-click renames, the close button appears on hover (as in Safari and Finder tabs);
/// the context menu holds rename and close. What Claude Code is doing in each tab is in the inbox (InboxButton).
private struct TerminalTabItem: View {
    let session: TerminalSession
    let selected: Bool
    let window: NSWindow?
    let canClose: Bool
    @ObservedObject private var store = TerminalStore.shared
    @State private var hovering = false
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let renaming = store.renaming == session.id
        HStack(spacing: 5) {
            // Claude Code at work in this tab (or its background tasks): a turning arc, as Otty's tabs show it.
            if let agent = session.agent, agent.alive, agent.phase == .working || (agent.phase == .finished && agent.backgroundTasks > 0) {
                WorkingArc().frame(width: 12, height: 12)
            }
            if renaming {
                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .frame(width: 110)
                    .onSubmit(commit)
                    .onExitCommand { store.renaming = nil }
                    .onChange(of: fieldFocused) { if !fieldFocused, store.renaming == session.id { commit() } }
                    .onAppear { draft = session.displayName; fieldFocused = true }
            } else {
                Text(verbatim: session.displayName).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
            if canClose {
                Button { store.close(session, in: window) } label: {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 14, height: 14).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .opacity((hovering || selected) && !renaming ? 1 : 0)
                .help(String(localized: "Close Tab"))
                .accessibilityLabel(Text("Close Tab"))
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, canClose ? 4 : 10)
        .frame(height: 24)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.primary.opacity(selected ? 0.09 : (hovering ? 0.045 : 0))))
        .foregroundStyle(selected ? .primary : .secondary)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { store.renaming = session.id }
        .onTapGesture { store.select(session, in: window) }
        .contextMenu {
            Button("Rename Tab…") { store.renaming = session.id }
            Divider()
            Button("Close Tab") { store.close(session, in: window) }.disabled(!canClose)
            Button("Close Other Tabs") { store.closeOthers(keeping: session, in: window) }
                .disabled(store.tabs(of: window).count < 2)
        }
        .help(Text(verbatim: session.title ?? session.workingDirectory))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func commit() {
        store.rename(session, to: draft)
        store.renaming = nil
        if let window { window.makeFirstResponder(session.view) }
    }
}

extension TerminalPosition {
    var symbol: String {
        switch self {
        case .left: "rectangle.lefthalf.inset.filled"
        case .right: "rectangle.righthalf.inset.filled"
        case .bottom: "rectangle.bottomhalf.inset.filled"
        }
    }
}

/// Where the owner's selected terminal tab is shown in this window. Only the document tab on screen holds the terminal view;
/// on a tab switch the newly shown one takes it over, so the shell and its screen carry on. While closed, or for tabs not
/// selected, the view is let go: the shell keeps running and the view stops drawing.
struct TerminalSlot: NSViewRepresentable {
    let revision: Int
    let open: Bool
    func makeNSView(context: Context) -> TerminalSlotView { TerminalSlotView() }
    func updateNSView(_ view: TerminalSlotView, context: Context) { view.sync() }
}

final class TerminalSlotView: NSView {
    nonisolated(unsafe) private var observer: NSObjectProtocol?
    static let padding = NSSize(width: 10, height: 6)

    override init(frame: NSRect) {
        super.init(frame: frame)
        observer = NotificationCenter.default.addObserver(forName: WindowTabs.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
        // The padding around the terminal takes drops too, for the terminal inside: files from Finder or the sidebar paste as paths.
        registerForDraggedTypes([.fileURL, .string])
    }

    /// Padding inside the slot, so drops on the margin still land on this view (see the drag methods).
    private var terminalFrame: NSRect {
        NSRect(x: Self.padding.width, y: Self.padding.height,
               width: max(0, bounds.width - Self.padding.width * 2), height: max(0, bounds.height - Self.padding.height * 2))
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        terminal?.frame = terminalFrame
    }

    private var terminal: GhosttyTerminalView? { subviews.lazy.compactMap { $0 as? GhosttyTerminalView }.first }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        terminal?.draggingEntered(sender) ?? []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        terminal?.performDragOperation(sender) ?? false
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        sync()
    }

    func sync() {
        guard let window else { return }
        let store = TerminalStore.shared
        let shown = WindowTabs.shared.isSelected(window) && (window is TerminalWindow || store.isOpen(window))
        let wanted = shown ? store.currentSession(for: window).view : nil
        for case let terminal as GhosttyTerminalView in subviews where terminal !== wanted { terminal.removeFromSuperview() }
        guard let terminal = wanted else { return }
        if terminal.superview !== self {
            let hadFocus = terminal.window?.firstResponder === terminal
            terminal.removeFromSuperview()
            terminal.autoresizingMask = []
            terminal.frame = terminalFrame
            addSubview(terminal)
            if hadFocus { window.makeFirstResponder(terminal) }
        }
        if store.takeFocusRequest(window) { window.makeFirstResponder(terminal) }
    }
}

/// Reports the window a SwiftUI view sits in.
struct HostWindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?
    func makeNSView(context: Context) -> NSView {
        let view = ReaderView()
        view.onWindow = { window = $0 }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class ReaderView: NSView {
        var onWindow: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = self.window
            DispatchQueue.main.async { [weak self] in self?.onWindow?(window) }
        }
    }
}

// MARK: - Terminal window

/// A window with a terminal and no document: what is left when the last document of a group closes while its terminal
/// runs, or File › New Terminal Window. The next document opened from it takes its place and its terminal.
final class TerminalWindow: NSWindow, NSWindowDelegate {
    /// Kept here while open: nothing else holds a window that is not a document's.
    private static var open: [TerminalWindow] = []
    static var all: [TerminalWindow] { open }
    /// The terminal window the user was in last, if no document window has been used since: a document opened now belongs with it.
    private(set) static weak var claimant: TerminalWindow?

    static func make(frame: NSRect?) -> TerminalWindow {
        let rect = frame ?? NSRect(x: 0, y: 0, width: 1000, height: 680)
        let window = TerminalWindow(contentRect: rect,
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                    backing: .buffered, defer: false)
        if let frame { window.setFrame(frame, display: false) } else { window.center() }
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.title = String(localized: "Terminal")
        window.titlebarAppearsTransparent = true
        window.tabbingMode = .disallowed
        // Full screen (green button) and the system's tiling (drag to a screen edge, Window › Move & Resize), as document windows have.
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.animationBehavior = .none
        window.backgroundColor = AppSettings.shared.chromeColor
        window.delegate = window
        window.contentView = NSHostingView(rootView: TerminalWindowContent(window: window))
        open.append(window)
        claimant = window
        AppDelegate.showInDock()
        return window
    }

    static func noteKey(_ window: NSWindow) {
        if let terminal = window as? TerminalWindow { claimant = terminal }
        else if WindowTabs.shared.groupID(of: window) != nil { claimant = nil }
    }

    /// Closing the window ends its shells: ask in a sheet while a program still runs in one.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let store = TerminalStore.shared
        let programs = store.runningPrograms(in: self)
        guard !store.quitting, !programs.isEmpty else { return true }
        TerminalGuard.askInSheet(self, message: TerminalGuard.runningMessage(programs)) { [weak self] in self?.close() }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        TerminalStore.shared.windowClosed(self)
        Self.open.removeAll { $0 === self }
        if Self.claimant === self { Self.claimant = nil }
        AppDelegate.hideFromDockIfIdle()
    }

    func windowDidBecomeKey(_ notification: Notification) { Self.noteKey(self) }

    /// Close without the running-program question: the shell already ended, or the terminal moved to a document group.
    func closeWithoutAsking() { close() }
}

/// A terminal window: the tile fills the window under its transparent title bar; the title follows the selected tab.
private struct TerminalWindowContent: View {
    let window: NSWindow
    @ObservedObject private var store = TerminalStore.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        TerminalTile(window: window, inWindow: true)
            .padding(.top, 28)
            .background(Color(nsColor: settings.chromeColor))
            .frame(minWidth: 480, minHeight: 320)
            .onChange(of: store.revision) {
                window.title = store.selected(in: window)?.displayName ?? String(localized: "Terminal")
            }
    }
}

/// Maximizing the terminal is a size larger than any window (TileLayout then gives it the whole area); restoring goes back
/// to the size it had. Dragging the gap to the far edge maximizes the same way.
@MainActor
enum TerminalSize {
    static let maximized: Double = 10_000
    private static var restoreTo: Double?

    static func isMaximized(_ settings: AppSettings) -> Bool {
        (settings.terminalPosition == .bottom ? settings.terminalHeight : settings.terminalWidth) >= maximized
    }

    static func toggleMaximized(_ settings: AppSettings) {
        let bottom = settings.terminalPosition == .bottom
        let current = bottom ? settings.terminalHeight : settings.terminalWidth
        let next: Double
        if current >= maximized {
            next = restoreTo ?? (bottom ? 280 : 520)
        } else {
            restoreTo = current
            next = maximized
        }
        if bottom { settings.terminalHeight = next } else { settings.terminalWidth = next }
    }
}

/// A thin ring with a darker arc turning round it: "working", quiet enough to sit in a tab.
struct WorkingArc: View {
    var body: some View {
        TimelineView(.animation) { context in
            let angle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360
            ZStack {
                Circle().stroke(Color.primary.opacity(0.15), lineWidth: 1.6)
                Circle().trim(from: 0, to: 0.3)
                    .stroke(Color.primary.opacity(0.6), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .rotationEffect(.degrees(angle))
            }
        }
        .accessibilityLabel(Text("Working"))
    }
}
