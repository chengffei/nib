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
    /// A gap is being dragged: the terminal follows the pointer exactly, with no snapping and no minimum for the document.
    /// Snapping and the minimum are settled when the drag ends (TileGap.commit).
    var live = false
    /// Only the terminal is in view (it covers the document, no sidebar): one card, so it fills the window with no margin
    /// and no gap (12-21: the margin read as a thick frame with nothing beside it to set apart).
    var single = false

    /// Margin round the cards when there are several: 4 pt (8 until 12-09, 6 until 12-21). The gap between cards stays 6,
    /// wide enough to grab and resize.
    static let inset: CGFloat = 4
    /// Between cards: 4 pt (6 until 12-21, read too wide). The grab area reaches 4 pt past it on each side (TileGap).
    static let gap: CGFloat = 4
    /// Cards' corners, concentric with the window's (about 16 pt on macOS 26) less the 4 pt margin (12-21: 10 read as a
    /// different curve from the window's).
    static let cardRadius: CGFloat = 12
    /// Above the document's bar when it is alone in the window (not a margin: it lines the bar up with the traffic lights).
    /// Measured on macOS 27: 6 left the icons 1 pt above the lights' centre (12-24).
    static let barTop: CGFloat = 7
    /// Inside a card whose bar runs along the window's top: the margin is 4 pt like the sides (12-22: 6 at the top read
    /// uneven), and the bar moves down the rest to stay level with the traffic lights.
    static let barNudge: CGFloat = barTop - inset
    /// The document keeps at least this much room.
    static let minMain: CGFloat = 160
    /// A terminal leaving the document less than this takes the whole area.
    static let snap: CGFloat = 80
    /// On the left the sidebar's bar holds the traffic lights, its views (the longer name in full), the menu and the hide button.
    static let minSidebar: CGFloat = {
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let names = [String(localized: "Files"), String(localized: "Commits")]
        return (names.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 50).rounded(.up) + 228
    }()

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 5 else { return }
        func place(_ index: Int, _ rect: CGRect) {
            subviews[index].place(at: rect.origin, proposal: ProposedViewSize(width: max(rect.width, 0), height: max(rect.height, 0)))
        }
        let hidden = CGRect(origin: bounds.origin, size: .zero)
        /// A document the terminal covers keeps the size it will come back to, past the window's edge. At zero size its web
        /// view dropped what it had drawn, and hiding the terminal showed a blank page for up to 100 ms (12-23). Not under
        /// the terminal: the web view would still follow the pointer there and set its own cursor.
        func aside(_ rect: CGRect) -> CGRect { CGRect(x: bounds.maxX + 100, y: rect.minY, width: rect.width, height: rect.height) }
        if tiled, single {
            place(0, aside(bounds))
            for index in [3, 4] { place(index, hidden) }
            place(2, bounds)
            // Still a handle to drag the terminal back: at the bottom it is the overlay on the terminal's top; at the sides here.
            switch position {
            case .bottom: place(1, hidden)
            case .left: place(1, CGRect(x: bounds.maxX - Self.gap - 4, y: bounds.minY, width: Self.gap, height: bounds.height))
            case .right: place(1, CGRect(x: bounds.minX + 4, y: bounds.minY, width: Self.gap, height: bounds.height))
            }
            return
        }
        guard tiled else {
            place(0, bounds)
            for index in 1...4 { place(index, hidden) }
            return
        }
        let gap = Self.gap
        // 4 pt on every side; cards along the top move their bars down inside them instead (barNudge).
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
        let snap = Self.snap
        func size(available: CGFloat) -> CGFloat? {
            if live { return max(0, min(terminalSize, available)) }
            return terminalSize >= available - snap ? nil : max(0, min(terminalSize, available - Self.minMain))
        }
        switch position {
        case .bottom:
            if let height = size(available: area.height - gap) {
                place(0, CGRect(x: area.minX, y: area.minY, width: area.width, height: area.height - height - gap))
                place(1, CGRect(x: area.minX, y: area.maxY - height - gap, width: area.width, height: gap))
                place(2, CGRect(x: area.minX, y: area.maxY - height, width: area.width, height: height))
            } else {
                // No gap of its own: the handle to drag it back lies on the terminal's top edge (TileArea's overlay). In the
                // window's top margin the window's own resize edge took the pointer (12-21).
                place(0, aside(area))
                place(1, hidden)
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
                place(0, aside(area))
            }
        case .right:
            if let width = size(available: area.width - gap) {
                place(0, CGRect(x: area.minX, y: area.minY, width: area.width - width - gap, height: area.height))
                place(1, CGRect(x: area.maxX - width - gap, y: area.minY, width: gap, height: area.height))
                place(2, CGRect(x: area.maxX - width, y: area.minY, width: width, height: area.height))
            } else {
                place(0, aside(area))
                place(1, CGRect(x: area.minX, y: area.minY, width: gap, height: area.height))
                place(2, CGRect(x: area.minX + gap, y: area.minY, width: area.width - gap, height: area.height))
            }
        }
    }
}

/// The content of a document window as tiles: the document, the terminal when open, the sidebar when shown. With neither,
/// the document fills the window as before. The focus outline (accent) only shows while the document and the
/// terminal are both in view: with one place to type there is nothing to tell apart.
struct TileArea<Main: View, Sidebar: View>: View {
    let window: NSWindow?
    let sidebarShown: Bool
    /// False where the canvas already runs under the whole window (terminal windows).
    var ownCanvas = true
    var showSidebar: @MainActor () -> Void = {}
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
        // With the terminal maximized it is the only place to type: nothing to tell apart (12-16).
        let outlined = open && key && !TerminalSize.isMaximized(settings)
        let position = settings.terminalPosition
        let card = RoundedRectangle(cornerRadius: TileLayout.cardRadius, style: .continuous)
        // On the left its bar also holds the traffic lights.
        let sidebarWidth = max(liveSidebar ?? settings.sidebarWidth, settings.sidebarSide == .left ? TileLayout.minSidebar : 0)
        let corner = corner(open: open, sidebarWidth: sidebarWidth)
        // The terminal alone in view fills the window, square-cornered (the window's own corners round it).
        let single = open && !sidebarShown && covers(sidebarWidth: sidebarWidth)
        TileLayout(tiled: tiled, terminalOpen: open, position: position,
                   terminalSize: liveTerminal ?? (position == .bottom ? settings.terminalHeight : settings.terminalWidth),
                   sidebarShown: sidebarShown, sidebarSide: settings.sidebarSide, sidebarWidth: sidebarWidth,
                   live: liveTerminal != nil, single: single) {
            main
                .environment(\.underLights, corner == .main)
                .environment(\.showSidebar, corner == .main && !sidebarShown ? showSidebar : nil)
                .padding(.top, tiled ? TileLayout.barNudge : TileLayout.barTop)
                .background(Color(nsColor: settings.chromeColor))
                .clipShape(RoundedRectangle(cornerRadius: tiled ? TileLayout.cardRadius : 0, style: .continuous))
                .overlay { if tiled { TileOutline(focused: outlined && !terminalFocused) } }
            // Hidden tiles are empty placeholders: a Layout cannot shrink a view below its ideal size,
            // so a hidden tab bar placed at zero size still drew in the window's corner (12-09).
            if open {
                TileGap(kind: .terminal(position), available: terminalRoom(position, sidebarWidth: sidebarWidth), live: $liveTerminal)
            } else { Color.clear }
            if open {
                TerminalTile(window: window, inWindow: window is TerminalWindow)
                    .environment(\.underLights, corner == .terminal)
                    .environment(\.showSidebar, corner == .terminal && !sidebarShown ? showSidebar : nil)
                    // Along the window's top its bar sits as the document's does, level with the traffic lights.
                    .padding(.top, single ? TileLayout.barTop : (position != .bottom || covers(sidebarWidth: sidebarWidth) ? TileLayout.barNudge : 0))
                    .background(Color(nsColor: settings.chromeColor))
                    .clipShape(RoundedRectangle(cornerRadius: single ? 0 : TileLayout.cardRadius, style: .continuous))
                    .overlay { if !single { TileOutline(focused: outlined && terminalFocused) } }
                    // Maximized at the bottom: its top edge is the handle to drag it back down, over the tab bar's window drag.
                    .overlay(alignment: .top) {
                        // By the setting, not the live size: dragging it out of maximized must not take the strip away mid-drag.
                        if position == .bottom, covers(sidebarWidth: sidebarWidth, live: false) {
                            TileGap(kind: .terminal(.bottom), available: terminalRoom(.bottom, sidebarWidth: sidebarWidth), live: $liveTerminal,
                                    inTitleBar: true)
                                .frame(height: TileLayout.gap)
                                .padding(.top, single ? 2 : 0)
                        }
                    }
            } else {
                Color.clear
            }
            if sidebarShown { TileGap(kind: .sidebar(settings.sidebarSide), available: 0, live: $liveSidebar) } else { Color.clear }
            if sidebarShown {
                // Glass, as macOS sidebars are: names to pick from, not text to read.
                sidebar
                    .environment(\.underLights, corner == .sidebar)
                    .padding(.top, TileLayout.barNudge)
                    .background(Color(nsColor: settings.chromeColor).opacity(0.7))
                    .clipShape(card)
                    .overlay { TileOutline(focused: false) }
            } else {
                Color.clear
            }
        }
        .background {
            if tiled, ownCanvas { CanvasBackground() }
        }
        // The band above the cards is title bar too: a double-click there zooms as on the bars (12-22: it did nothing,
        // though a drag moved the window). The side and bottom margins stay the window's own resize edges.
        .overlay(alignment: .top) {
            if tiled { WindowHandle(window: window).frame(height: TileLayout.inset) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { if $0.object as? NSWindow === window { setFullScreen(true) } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { if $0.object as? NSWindow === window { setFullScreen(false) } }
        // Asked for on the way out, the toolbar did not come back; the traffic lights stayed too high without it.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            guard note.object as? NSWindow === window else { return }
            DispatchQueue.main.async { window?.toolbar?.isVisible = true }
        }
        .onChange(of: window, initial: true) { fullScreen = window?.styleMask.contains(.fullScreen) == true }
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { area = $0 }
    }

    /// Full screen has no traffic lights to leave room for.
    @State private var fullScreen = false

    /// The toolbar only holds up the title bar's height; in full screen the system drew it as a grey band over the bars.
    private func setFullScreen(_ on: Bool) {
        fullScreen = on
        if on { window?.toolbar?.isVisible = false }
    }

    private enum Corner { case main, terminal, sidebar, none }

    /// The tile in the window's top-left corner, whose bar holds the traffic lights.
    private func corner(open: Bool, sidebarWidth: Double) -> Corner {
        if fullScreen { return .none }
        if sidebarShown, settings.sidebarSide == .left { return .sidebar }
        guard open else { return .main }
        if settings.terminalPosition == .left { return .terminal }
        let size = settings.terminalPosition == .bottom ? settings.terminalHeight : settings.terminalWidth
        let covers = liveTerminal == nil && size >= terminalRoom(settings.terminalPosition, sidebarWidth: sidebarWidth) - TileLayout.snap
        return covers ? .terminal : .main
    }

    /// The size of the tiled area, so a drag that starts from a maximized terminal starts from its real size.
    @State private var area: CGSize = .zero
    /// Sizes while a gap is dragged. Kept here, not in the settings, until the drag ends: each settings change redrew every
    /// view that watches the settings in every window and wrote the defaults, many times a second (12-10).
    @State private var liveTerminal: Double?
    @State private var liveSidebar: Double?

    /// Room the terminal can take: the tiled area less the margins, the gap, and the sidebar beside it.
    /// The terminal takes the whole area (maximized, or dragged to the far edge), as `corner` decides it.
    private func covers(sidebarWidth: Double, live: Bool = true) -> Bool {
        let position = settings.terminalPosition
        let size = position == .bottom ? settings.terminalHeight : settings.terminalWidth
        return (!live || liveTerminal == nil) && size >= terminalRoom(position, sidebarWidth: sidebarWidth) - TileLayout.snap
    }

    private func terminalRoom(_ position: TerminalPosition, sidebarWidth: Double) -> Double {
        let gap = TileLayout.gap, inset = TileLayout.inset
        if position == .bottom { return area.height - inset * 2 - gap }
        let sidebar = sidebarShown ? min(sidebarWidth, area.width - inset * 2 - gap - TileLayout.minMain) + gap : 0
        return area.width - inset * 2 - gap - sidebar
    }
}

/// Hairline around a card; the accent colour on the card that has the keyboard. The hairline is lit from above, as the edge of
/// a pane of glass is: bright along the top in the dark theme, shaded along the bottom in the light one.
/// A card's edge. Drawn by Core Animation as a layer border (12-21): as a SwiftUI stroke it was painted into a bitmap the
/// size of the card, 14 MB for a 1200 × 760 window, though only its 1 pt edge shows. The gradient is a CAGradientLayer
/// masked by a bordered layer, so it costs no pixels in the app either.
private struct TileOutline: NSViewRepresentable {
    let focused: Bool
    @ObservedObject private var settings = AppSettings.shared

    func makeNSView(context: Context) -> OutlineView { OutlineView() }

    func updateNSView(_ view: OutlineView, context: Context) {
        let colors: [(NSColor, CGFloat)]
        // The card with the keyboard, while the document and the terminal are both in view: a clear accent edge (12-22:
        // at 1 pt and half strength it was missed). The others have none in the light theme: two hairlines either side of
        // a gap made it read wider than the margin round the window, which has only one.
        if focused {
            colors = [(NSColor.controlAccentColor.withAlphaComponent(0.8), 0), (NSColor.controlAccentColor.withAlphaComponent(0.8), 1)]
        } else if settings.isDark {
            // Quieter than it was (0.85 at 1.5 pt, 12-16): a hint of where the keyboard is, not a frame round the page.
            colors = [(.white.withAlphaComponent(0.22), 0), (.white.withAlphaComponent(0.09), 0.12), (.white.withAlphaComponent(0.06), 1)]
        } else {
            colors = [(.clear, 0), (.clear, 1)]
        }
        view.apply(colors, width: focused ? 1.5 : 1)
    }

    final class OutlineView: NSView {
        private let gradient = CAGradientLayer()
        private let edge = CALayer()

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.addSublayer(gradient)
            edge.cornerRadius = TileLayout.cardRadius
            edge.cornerCurve = .continuous
            edge.borderWidth = 1
            edge.borderColor = NSColor.black.cgColor
            gradient.mask = edge
            // Top to bottom, as the SwiftUI gradient ran (CA's y axis points up in an unflipped view).
            gradient.startPoint = CGPoint(x: 0.5, y: 1)
            gradient.endPoint = CGPoint(x: 0.5, y: 0)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gradient.frame = bounds
            edge.frame = gradient.bounds
            CATransaction.commit()
        }

        func apply(_ stops: [(NSColor, CGFloat)], width: CGFloat) {
            edge.borderWidth = width
            effectiveAppearance.performAsCurrentDrawingAppearance {
                gradient.colors = stops.map { $0.0.cgColor }
            }
            gradient.locations = stops.map { NSNumber(value: Double($0.1)) }
        }
    }
}

/// A strip that keeps the mouse for itself: drags report their translation (SwiftUI's axes) and the window does not move.
private struct DragStrip: NSViewRepresentable {
    let cursor: NSCursor
    let changed: (CGSize) -> Void
    let ended: () -> Void

    func makeNSView(context: Context) -> StripView { StripView() }
    func updateNSView(_ view: StripView, context: Context) {
        view.cursor = cursor
        view.changed = changed
        view.ended = ended
    }

    /// In the title-bar band the window server moves the window on a drag before the view sees it, whatever
    /// mouseDownCanMoveWindow says; so the window is made unmovable while the pointer is on the strip (12-21).
    final class StripView: NSView {
        var cursor = NSCursor.resizeUpDown
        var changed: (CGSize) -> Void = { _ in }
        var ended: () -> Void = {}
        private var origin: NSPoint?
        private var inside = false

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) {
            inside = true
            window?.isMovable = false
        }

        override func mouseExited(with event: NSEvent) {
            inside = false
            if origin == nil { window?.isMovable = true }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { window?.isMovable = true }
            super.viewWillMove(toWindow: newWindow)
        }

        override func mouseDown(with event: NSEvent) { origin = NSEvent.mouseLocation }
        override func mouseDragged(with event: NSEvent) {
            guard let origin else { return }
            let now = NSEvent.mouseLocation
            cursor.set()
            changed(CGSize(width: now.x - origin.x, height: origin.y - now.y))
        }
        override func mouseUp(with event: NSEvent) {
            origin = nil
            if !inside { window?.isMovable = true }
            ended()
        }
    }
}

/// A gap between cards; drag it to resize the terminal or the sidebar.
private struct TileGap: View {
    enum Kind {
        case terminal(TerminalPosition)
        case sidebar(SidebarSide)
    }
    let kind: Kind
    /// For the terminal: the room it can take at most (the whole tiled area less margins and sidebar).
    let available: Double
    /// The size while dragging, shown by the layout; written to the settings once, when the drag ends.
    @Binding var live: Double?
    /// In the title-bar band (a maximized terminal's top edge): an AppKit view that keeps the mouse, since there the window
    /// took a SwiftUI drag as a move of the window itself (12-21).
    var inTitleBar = false
    @ObservedObject private var settings = AppSettings.shared
    @State private var start: Double?

    /// Compared with WeChat's input-box divider (12-10): the divider tracks the pointer 1:1 from the first point, the resize
    /// cursor stays for the whole drag, and the grab area is wider than the 6 pt gap. Nib had a dead zone of up to 160 pt
    /// near a maximized terminal (snap and minimum applied while dragging), lost the cursor once the pointer left the gap,
    /// and redrew every window on each step.
    var body: some View {
        let vertical: Bool = { if case .terminal(.bottom) = kind { return false }; return true }()
        let cursor = vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown
        if inTitleBar {
            DragStrip(cursor: cursor, changed: changed, ended: commit)
        } else {
            gesturedBody(cursor)
        }
    }

    private func gesturedBody(_ cursor: NSCursor) -> some View {
        Color.clear
            // 4 pt more on each side to grab; the gap is drawn on top of the tiles beside it (zIndex) so this reaches them.
            .contentShape(Rectangle().inset(by: -4))
            .zIndex(1)
            .onContinuousHover { phase in
                if case .active = phase { cursor.set() } else if start == nil { NSCursor.arrow.set() }
            }
            // Measured in window coordinates: the gap moves as the tile resizes, so in its own coordinates the
            // translation fed back on itself and the divider shook while dragged (12-09).
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    cursor.set()
                    changed(value.translation)
                }
                .onEnded { _ in commit() })
    }

    /// The pointer moved this far from where the drag began (SwiftUI's axes: y grows downwards).
    private func changed(_ translation: CGSize) {
        switch kind {
        case .terminal(.bottom):
            let base = start ?? min(settings.terminalHeight, available)
            start = base
            live = min(available, max(100, base - translation.height))
        case .terminal(let position):
            let base = start ?? min(settings.terminalWidth, available)
            start = base
            let delta = position == .left ? translation.width : -translation.width
            live = min(available, max(240, base + delta))
        case .sidebar(let side):
            let base = start ?? max(settings.sidebarWidth, side == .left ? TileLayout.minSidebar : 180)
            start = base
            let delta = side == .left ? translation.width : -translation.width
            live = min(420, max(side == .left ? TileLayout.minSidebar : 180, base + delta))
        }
    }

    /// The drag ended: snap and save. A terminal leaving the document less than half its minimum takes the whole area;
    /// one leaving less than the minimum settles at it.
    private func commit() {
        defer { start = nil; live = nil }
        guard let value = live else { return }
        switch kind {
        case .terminal(let position):
            let left = available - value
            var size = value
            if left < TileLayout.minMain / 2 { size = TerminalSize.maximized }
            else if left < TileLayout.minMain { size = available - TileLayout.minMain }
            withAnimation(.easeOut(duration: 0.15)) {
                if position == .bottom { settings.terminalHeight = size } else { settings.terminalWidth = size }
            }
        case .sidebar:
            settings.sidebarWidth = value
        }
    }
}

/// The terminal card: a tab bar (one tab per shell), then the shell of the selected tab.
/// In a terminal window (`inWindow`) the bar also offers opening a document; hiding and maximizing work as beside a document.
struct TerminalTile: View {
    let window: NSWindow?
    var inWindow = false
    @ObservedObject private var store = TerminalStore.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        VStack(spacing: 0) {
            TerminalTabBar(window: window, inWindow: inWindow)
            TerminalSlot(revision: store.revision, open: inWindow || store.isOpen(window))
                .overlay(alignment: .bottomTrailing) {
                    if let session = store.selected(in: window), let agent = session.agent, agent.alive, !session.showsChat,
                       agent.phase == .finished || agent.phase == .waiting, !session.typedSinceAnswer {
                        CopyAnswerButton(session: session)
                            .id(agent.sessionID + "\(agent.updated.timeIntervalSinceReferenceDate)")
                            .padding(.trailing, 16)
                            .padding(.bottom, CopyAnswerButton.bottomOffset)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.15), value: store.revision)
        }
        .background(Color(nsColor: settings.chromeColor))
    }
}

/// As in Otty (12-09): the tabs share the bar's width equally, each label at its left edge, the selected one filled; when
/// they no longer fit at a minimum width the row scrolls. Then, on the right: copy Claude Code's last answer (while the tab runs it), new tab, the inbox bell (it reports on terminals,
/// so it lives here rather than among the document's tools), a layout menu (position and maximize) and hide.
private struct TerminalTabBar: View {
    let window: NSWindow?
    let inWindow: Bool
    @ObservedObject private var store = TerminalStore.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var hint = CommandHint.shared
    /// The tab being dragged along the bar, the position it started from, and how far it sits off its current slot.
    @State private var dragging: UUID?
    @State private var dragOrigin = 0
    @State private var dragOffset: CGFloat = 0
    @State private var layoutHover = false
    @State private var hoveredTab: UUID?
    /// Width the tabs have; below minTabWidth each, the row scrolls and the overflow menu lists them all (12-21: tabs past
    /// the edge could not be reached with a mouse).
    @State private var stripWidth: CGFloat = 0
    @Environment(\.underLights) private var underLights
    @Environment(\.showSidebar) private var showSidebar

    static let minTabWidth: CGFloat = 110
    /// Tab and bar heights: at 24/32 the tabs looked thin once the terminal became a tile of its own (12-10).
    static let tabHeight: CGFloat = TileHeader.itemHeight

    var body: some View {
        HStack(spacing: 2) {
            if let showSidebar { SidebarButton(action: showSidebar) }
            // A tab is labelled by the program running in it; the store reads the labels once a second while a terminal is
            // shown and bumps its revision only when one changed (TerminalStore.refreshLabels).
            Group {
                GeometryReader { geometry in
                    let tabs = store.tabs(of: window)
                    let selected = store.selected(in: window)
                    let spacing: CGFloat = 2
                    let fitted = (geometry.size.width - spacing * CGFloat(max(tabs.count - 1, 0))) / CGFloat(max(tabs.count, 1))
                    // The tabs fill the bar, as the document's do (12-23; capped at 200 pt for a day).
                    let width = max(Self.minTabWidth, fitted)
                    ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: spacing) {
                            ForEach(Array(tabs.enumerated()), id: \.element.id) { index, session in
                                TerminalTabItem(session: session, selected: session === selected, window: window,
                                                canClose: tabs.count > 1 || !inWindow || !settings.workspaceFolders.isEmpty,
                                                shortcut: hint.terminalVisible ? CommandHint.number(at: index, of: tabs.count) : nil)
                                    .frame(width: width)
                                    .onHover { inside in
                                        if inside { hoveredTab = session.id } else if hoveredTab == session.id { hoveredTab = nil }
                                    }
                                    // A thin rule between tabs, as the document tab strip has; not beside the selected or hovered tab.
                                    .overlay(alignment: .leading) {
                                        if index > 0 {
                                            let previous = tabs[index - 1]
                                            let hidden = session === selected || previous === selected || hoveredTab == session.id
                                                || hoveredTab == previous.id || dragging != nil
                                            Rectangle().fill(Color.primary.opacity(hidden ? 0 : 0.12))
                                                .frame(width: 1, height: 14)
                                                .offset(x: -spacing / 2 - 0.5)
                                        }
                                    }
                                    .offset(x: dragging == session.id ? dragOffset : 0)
                                    .zIndex(dragging == session.id ? 1 : 0)
                                    .gesture(reorder(session, step: width + spacing))
                                    .id(session.id)
                            }
                        }
                        .coordinateSpace(name: "terminalTabs")
                    }
                    .scrollDisabled(fitted >= Self.minTabWidth)
                    // The selected tab stays in view, also when picked from the overflow menu or by ⌘1…⌘9.
                    .onChange(of: "\(selected?.id.uuidString ?? "")\(tabs.count)\(geometry.size.width)", initial: true) {
                        guard let id = selected?.id, dragging == nil else { return }
                        DispatchQueue.main.async { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) } }
                    }
                    }
                }
            }
            .frame(height: Self.tabHeight)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { stripWidth = $0 }
            if overflowing { overflowMenu }
            BarButton(symbol: "plus", help: "New Terminal Tab") { store.newTab(in: window) }
            if let session = store.selected(in: window), session.showsChat || session.canChat {
                BarButton(symbol: session.showsChat ? "apple.terminal" : "bubble.left.and.bubble.right",
                          help: session.showsChat ? "Show as Terminal" : "Show as Chat") { store.toggleChat(in: window) }
            }
            if let session = store.selected(in: window), let agent = session.agent, agent.alive {
                UsageButton(terminal: session.id, kind: agent.kind,
                            atPrompt: agent.phase != .working && agent.phase != .needsApproval) { command in
                    store.showChat(false, in: session)
                    session.view.sendText(command)
                    session.focus(in: window)
                }
            }
            if settings.todayList { TodayButton(inTerminalBar: true, window: window) }
            InboxButton(inTerminalBar: true, window: window)
            layoutMenu
            if inWindow {
                BarButton(symbol: "doc.badge.plus", help: "Open Document…") { NSDocumentController.shared.openDocument(nil) }
            }
            BarButton(symbol: "xmark", help: "Hide Terminal") { store.hide(window) }
        }
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
        // 5 pt round the tabs on every side, and their corners 5 pt: concentric with the tile's 10 pt corner (10 − 5), so
        // the selected tab's corner follows the card's instead of sitting in it at a different curve (12-10).
        .padding(.leading, underLights ? TrafficLights.inset : 0)
        .padding(.horizontal, TileHeader.inset)
        .frame(height: TileHeader.height)
        .background(WindowHandle(window: window))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.primary.opacity(0.07)).frame(height: 1) }
    }

    private var overflowing: Bool {
        let count = CGFloat(store.tabs(of: window).count)
        return count > 1 && (stripWidth - 2 * (count - 1)) / count < Self.minTabWidth
    }

    /// Every tab, for the ones scrolled out of sight.
    private var overflowMenu: some View {
        let selected = store.selected(in: window)
        return Menu {
            ForEach(store.tabs(of: window), id: \.id) { session in
                Toggle(isOn: Binding(get: { session === selected }, set: { _ in
                    store.select(session, in: window)
                    session.focus(in: window)
                })) { Text(session.displayName) }
            }
        } label: {
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
        }
        .menuStyle(.button)
        .buttonStyle(HoverFillStyle(hovering: false))
        .menuIndicator(.hidden)
        .fixedSize()
        .help("All Terminal Tabs")
        .accessibilityLabel(Text("All Terminal Tabs"))
    }

    /// Drag a tab along the bar to reorder (12-10): it follows the pointer and takes a neighbour's place once past half of it.
    private func reorder(_ session: TerminalSession, step: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("terminalTabs"))
            .onChanged { value in
                let tabs = store.tabs(of: window)
                guard let current = tabs.firstIndex(where: { $0 === session }) else { return }
                if dragging != session.id {
                    dragging = session.id
                    dragOrigin = current
                }
                let target = min(max(dragOrigin + Int((value.translation.width / step).rounded()), 0), tabs.count - 1)
                if target != current { store.move(session, to: target, in: window) }
                dragOffset = value.translation.width - CGFloat(target - dragOrigin) * step
            }
            .onEnded { _ in
                withAnimation(.easeOut(duration: 0.15)) { dragOffset = 0 }
                dragging = nil
            }
    }

    /// Where the terminal sits, and (beside a document) maximize: one menu instead of two look-alike buttons.
    private var layoutMenu: some View {
        Menu {
            Picker(selection: $settings.terminalPosition) {
                ForEach(TerminalPosition.allCases) { Text($0.label).tag($0) }
            } label: { EmptyView() }
                .pickerStyle(.inline)
            // The workspace window too (12-11): it has the empty document area above the terminal, which maximizing gives up.
            Divider()
            let maximized = TerminalSize.isMaximized(settings)
            Button(maximized ? "Restore Terminal Size" : "Maximize Terminal") {
                TerminalSize.toggleMaximized(settings)
                if let window, let session = store.selected(in: window) { session.focus(in: window) }
            }
        } label: {
            Image(systemName: settings.terminalPosition.symbol)
        }
        .menuStyle(.button)
        .buttonStyle(HoverFillStyle(hovering: layoutHover))
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { layoutHover = $0 }
        .help(String(localized: "Terminal Layout"))
        .accessibilityLabel(Text("Terminal Layout"))
    }
}

/// Copies Claude Code's last answer as plain text, as /copy does. It sits where the answer ends: at the terminal's lower
/// right, just above Claude Code's input box, while the answer is finished and nothing has been typed since (12-10; it was
/// a button in the tab bar, away from the text). Hover shows the answer's first lines or, when it has quotes or code blocks,
/// a list to copy one of them alone (12-23: a drafted reply without the words around it); a check mark shows what was copied.
private struct CopyAnswerButton: View {
    let session: TerminalSession
    /// Clears Claude Code's input box, its rule and the status line below it (about four rows of the 14 pt font).
    static let bottomOffset: CGFloat = 78
    private static let rowHeight: CGFloat = 28
    /// NIB_COPYLIST=1: the list starts open, for a screenshot without moving the pointer.
    private static let startsOpen = ProcessInfo.processInfo.environment["NIB_COPYLIST"] != nil

    private enum Part: Equatable { case whole, block(Int) }
    @State private var copied: Part?
    @State private var copies = 0
    /// Over the button or the list: keeps the list open on the way from one to the other.
    @State private var open = CopyAnswerButton.startsOpen
    @State private var hovering = false
    @State private var hoveredRow: Part?
    /// nil until read, and when the session has no answer: a resumed or new session waits at its prompt too.
    @State private var answer: String?
    @State private var blocks: [AnswerBlock] = []

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
          if let answer {
            if open {
                Group { if blocks.isEmpty { preview(answer) } else { list(answer) } }
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                    // Part of the hover area, so the pointer can cross the gap.
                    .padding(.bottom, 6)
                    .contentShape(Rectangle())
                    .transition(.opacity)
            }
            Button { copy(answer, .whole) } label: {
                Image(systemName: copied != nil ? "checkmark" : "doc.on.doc").font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(HoverFillStyle(hovering: hovering, size: 28, tint: copied != nil ? .green : nil))
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
            .shadow(color: .black.opacity(0.1), radius: 4, y: 1)
            .onHover { hovering = $0 }
            .help("Copy the Last Answer")
            .accessibilityLabel(Text("Copy the Last Answer"))
          }
        }
        .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { open = inside } }
        .onAppear {
            TerminalStore.shared.lastAnswer(of: session) { text in
                blocks = text.map(AnswerBlock.blocks) ?? []
                withAnimation(.easeOut(duration: 0.15)) { answer = text }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TerminalStore.blockCopied, object: session)) { _ in
            if !blocks.isEmpty { showCopied(.block(blocks.count - 1)) }
        }
    }

    private func preview(_ answer: String) -> some View {
        Text(verbatim: answer.split(separator: "\n", omittingEmptySubsequences: true).prefix(2).joined(separator: "\n"))
            .font(.system(size: 12))
            .lineLimit(2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .frame(maxWidth: 320, alignment: .leading)
    }

    /// The blocks in the answer's order, six at a time, then the whole answer.
    private func list(_ answer: String) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(blocks.indices, id: \.self) { index in
                        let block = blocks[index]
                        row(.block(index), icon: block.kind == .quote ? "text.quote" : "chevron.left.forwardslash.chevron.right",
                            label: Text(verbatim: block.firstLine)) { copy(block.text, .block(index)) }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: CGFloat(min(blocks.count, 6)) * Self.rowHeight)
            Divider().padding(.vertical, 4)
            row(.whole, icon: "doc.on.doc", label: Text("Whole Answer")) { copy(answer, .whole) }
        }
        .padding(4)
        .frame(width: 320)
    }

    private func row(_ part: Part, icon: String, label: Text, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: copied == part ? "checkmark" : icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(copied == part ? Color.green : Color.secondary)
                    .frame(width: 16)
                label.font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(height: Self.rowHeight)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(hoveredRow == part ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hoveredRow = part } else if hoveredRow == part { hoveredRow = nil }
        }
    }

    private func copy(_ text: String, _ part: Part) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showCopied(part)
    }

    private func showCopied(_ part: Part) {
        copied = part
        copies += 1
        let this = copies
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if copies == this { copied = nil } }
    }
}

/// The agent's usage beside the inbox bell (12-10): a ring filled to its shortest limit used (Claude Code's 5 hours),
/// orange past 80%, red past 95%, or to the context used when there are no limits (other plans, other providers such as
/// DeepSeek through Claude Code); click for every limit with its reset, and this tab's context. Shown once the agent has
/// reported usage and while the selected tab runs it.
private struct UsageButton: View {
    let terminal: UUID
    let kind: AgentKind
    /// The agent is at its prompt: not answering, not waiting for an approval (typing there could answer it).
    let atPrompt: Bool
    /// Types a command at the agent's prompt, unsent.
    let type: (String) -> Void
    @ObservedObject private var usage = UsageStore.shared
    @State private var open = false
    @State private var hovering = false

    var body: some View {
        let limits = AgentUsage.current(usage.limits[kind]?.limits ?? [])
        let session = usage.sessions[terminal]
        if !limits.isEmpty || session?.contextPercent != nil {
            let first = limits.first
            Button { open.toggle() } label: {
                Ring(fraction: (first?.usedPercent ?? session?.contextPercent ?? 0) / 100, color: Self.color(first?.usedPercent ?? 0))
                    .frame(width: 13, height: 13)
            }
            .buttonStyle(HoverFillStyle(hovering: hovering || open))
            .onHover { hovering = $0 }
            .help(first.map { String(format: String(localized: "%@: %lld%% used"), Self.title($0), Int($0.usedPercent.rounded())) }
                  ?? String(localized: "Usage"))
            .accessibilityLabel(Text("Usage"))
            .popover(isPresented: $open, arrowEdge: .bottom) {
                UsageCard(kind: kind, limits: limits, session: session, atPrompt: atPrompt) { command in
                    open = false
                    type(command)
                }
            }
            .onChange(of: open) {
                // A window that has reset shows 0% with no reset time: ask for the new window when the card opens.
                let reported = usage.limits[kind]?.limits ?? []
                if open, reported.contains(where: { AgentUsage.isExpired($0) }) { usage.refresh(kind) }
            }
        }
    }

    static func color(_ percent: Double) -> Color {
        percent >= 95 ? .red : percent >= 80 ? .orange : .accentColor
    }

    /// "5-hour limit", "Weekly limit", or the window's hours.
    static func title(_ limit: AgentUsage.Limit) -> String {
        switch limit.windowMinutes {
        case 300: String(localized: "5-hour limit")
        case 10080: String(localized: "Weekly limit")
        case let minutes?: String(format: String(localized: "%lld-hour limit"), max(1, minutes / 60))
        case nil: String(localized: "Usage")
        }
    }

    private struct Ring: View {
        let fraction: Double
        let color: Color
        var body: some View {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.15), lineWidth: 2)
                Circle().trim(from: 0, to: max(0.02, min(fraction, 1)))
                    .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
    }
}

private struct UsageCard: View {
    let kind: AgentKind
    let limits: [AgentUsage.Limit]
    let session: AgentUsage?
    let atPrompt: Bool
    let type: (String) -> Void
    @ObservedObject private var usage = UsageStore.shared
    @State private var hovering = false
    @State private var hoveringModel = false

    /// From this much context used, the number turns orange and the compact button shows (12-13).
    static let compactFrom: Double = 70

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 0) {
                Text(verbatim: Agents.adapter(kind).name).font(.system(size: 13, weight: .semibold))
                if let model = session?.model { modelButton(model) }
                Spacer()
                // Color.clear keeps the hover area alive while the button is hidden: an empty view gets no hover events.
                // The button sits at the trailing edge, in line with the percentages below (12-15: centred in the hover
                // area, it hung 12 pt in from them).
                ZStack(alignment: .trailing) { Color.clear; refreshButton }
                    .frame(width: 36, height: 28, alignment: .trailing)
                    .contentShape(Rectangle())
                    .onHover { hovering = $0 }
            }
            .frame(height: 16)
            ForEach(Array(limits.enumerated()), id: \.offset) { _, limit in limitRow(limit) }
            if let session, session.contextTokens != nil || session.contextPercent != nil {
                if !limits.isEmpty { Divider() }
                let high = (session.contextPercent ?? 0) >= Self.compactFrom
                HStack {
                    Text("Context")
                    Spacer()
                    Text(verbatim: contextText(session)).monospacedDigit()
                        .foregroundStyle(high ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    // Typed, not sent: compacting drops detail for good, and /compact takes what to keep (12-13).
                    if high {
                        Button { type("/compact ") } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.orange)
                        }
                        .buttonStyle(.plain)
                        .help("Type /compact in the terminal")
                        .accessibilityLabel(Text("Compact"))
                    }
                }
                .font(.system(size: 12))
                if let percent = session.contextPercent {
                    UsageBar(percent: percent, color: high ? .orange : .accentColor)
                        .padding(.top, -6)
                }
            }
        }
        .padding(14)
        .frame(width: 260)
    }

    /// The model beside the agent's name; a click types /model, unsent: a draft at the prompt would otherwise go out with
    /// it, and the agent's own list knows which models the plan has.
    private func modelButton(_ model: String) -> some View {
        Button { if atPrompt { type("/model") } } label: {
            HStack(spacing: 3) {
                Text(verbatim: " · " + model).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                    .opacity(hoveringModel && atPrompt ? 1 : 0)
            }
            .font(.system(size: 13))
            .foregroundStyle(hoveringModel && atPrompt ? .primary : .secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(atPrompt)
        .onHover { hoveringModel = $0 }
        .help("Type /model in the terminal. In its list, Return also changes the default for new sessions; S changes this session only.")
        .accessibilityLabel(Text(verbatim: model))
    }

    /// Shown while the pointer is near the button (12-12: over the whole card it drew the eye away from the numbers),
    /// while refreshing, and after a refresh failed (12-11).
    @ViewBuilder private var refreshButton: some View {
        if Agents.adapter(kind).usageCommand != nil {
            let failed = usage.refreshFailed.contains(kind)
            if usage.refreshing.contains(kind) {
                WorkingArc().frame(width: 12, height: 12)
            } else if hovering || failed {
                Button { usage.refresh(kind) } label: {
                    Image(systemName: failed ? "exclamationmark.arrow.circlepath" : "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(failed ? Color.orange : Color.secondary)
                        .frame(width: 24, height: 28, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(failed ? "Couldn’t refresh the usage" : "Refresh")
                .accessibilityLabel(Text("Refresh"))
            }
        }
    }

    private func limitRow(_ limit: AgentUsage.Limit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: UsageButton.title(limit))
                Spacer()
                Text(verbatim: "\(Int(limit.usedPercent.rounded()))%").monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.system(size: 12))
            UsageBar(percent: limit.usedPercent, color: UsageButton.color(limit.usedPercent), mark: AgentUsage.elapsed(limit))
            if let resets = limit.resetsAt {
                Text(Self.resetText(resets))
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
    }

    /// Within a day, how long until the reset ("in 2 hr 37 min"); later, the day and time without the year (12-12: a
    /// full date with the year was slow to read for a 5-hour limit).
    /// The clock time of the reset first, as Claude Code's own /usage shows it, with how long that is from now after it
    /// (12-16: "in 4 hr 51 min" alone made the reader do the sum). Today: the time; later: the weekday, date and time.
    static func resetText(_ resets: Date, now: Date = Date()) -> String {
        let interval = max(60, resets.timeIntervalSince(now))
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .short
        formatter.maximumUnitCount = 2
        formatter.allowedUnits = interval < 3600 ? [.minute] : interval < 24 * 3600 ? [.hour, .minute] : [.day, .hour]
        let left = formatter.string(from: interval) ?? ""
        let when = Calendar.current.isDate(resets, inSameDayAs: now)
            ? resets.formatted(.dateTime.hour().minute())
            : resets.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
        return String(format: String(localized: "Resets %@ · in %@"), when, left)
    }

    private func contextText(_ usage: AgentUsage) -> String {
        var parts: [String] = []
        if let tokens = usage.contextTokens {
            parts.append(AgentUsage.compact(tokens) + (usage.shownContextSize.map { " / " + AgentUsage.compact($0) } ?? ""))
        }
        if let percent = usage.contextPercent { parts.append("\(Int(percent.rounded()))%") }
        return parts.joined(separator: " · ")
    }
}

/// A usage bar, with a mark at the share of the limit's window that has passed: a fill short of the mark is use slower
/// than the clock. Claude Code's own /usage draws the same mark.
private struct UsageBar: View {
    let percent: Double
    let color: Color
    var mark: Double?

    var body: some View {
        let bar = ProgressView(value: min(max(percent, 0), 100), total: 100)
            .progressViewStyle(.linear)
            .tint(color)
        if let mark {
            bar.overlay {
                GeometryReader { box in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.primary.opacity(0.7))
                        .frame(width: 2, height: 11)
                        .position(x: min(max(box.size.width * mark, 1), box.size.width - 1), y: box.size.height / 2)
                }
            }
            .help("The mark shows how much of the time has passed")
        } else {
            bar
        }
    }
}

/// The header row of a tile (the terminal's tab bar, the sidebar's view bar): one height and one inset, so the rows of tiles
/// side by side line up (12-10: the sidebar's sat 2 pt lower), and corners concentric with the tile's.
enum TileHeader {
    static let height: CGFloat = 38
    static let inset: CGFloat = 5
    static let itemHeight: CGFloat = height - inset * 2
    static let radius: CGFloat = TileLayout.cardRadius - inset
}

/// An icon button of the tab bar: borderless, 22 pt square, with a tooltip and a spoken label.
private struct BarButton: View {
    let symbol: String
    let help: LocalizedStringKey
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(HoverFillStyle(hovering: hovering))
            .onHover { hovering = $0 }
            .help(help)
            .accessibilityLabel(Text(help))
    }
}

/// One terminal tab. Click selects; clicking the selected tab and waiting renames it, as in Finder (TerminalStore.click); the close button takes the status slot on hover (as in Otty);
/// the context menu holds rename and close. What Claude Code is doing in each tab is in the inbox (InboxButton).
private struct TerminalTabItem: View {
    let session: TerminalSession
    let selected: Bool
    let window: NSWindow?
    let canClose: Bool
    /// ⌘1… shown while ⌘ is held and the terminal has the keyboard.
    var shortcut: Int? = nil
    @ObservedObject private var store = TerminalStore.shared
    @State private var hovering = false

    private static func dotColor(_ phase: AgentState.Phase) -> Color {
        switch phase {
        case .needsApproval: .orange
        case .failed: .red
        default: .accentColor
        }
    }

    private static func dotHelp(_ phase: AgentState.Phase) -> LocalizedStringKey {
        switch phase {
        case .needsApproval: "Waiting for your approval"
        case .failed: "Finished with an error"
        default: "Finished — not read yet"
        }
    }

    /// The agent at work in this tab (or its background tasks): a turning arc, as Otty's tabs show it. Done (or waiting on
    /// you) while you looked elsewhere: a dot until the tab is looked at, blue for a finished answer, orange for an approval
    /// asked, red for a failure (12-10).
    @ViewBuilder private var status: some View {
        if let agent = session.agent, agent.alive, agent.phase == .working || (agent.phase == .finished && agent.backgroundTasks > 0) {
            WorkingArc().frame(width: 12, height: 12)
        } else if session.needsAttention, let agent = session.agent, agent.alive {
            Circle().fill(Self.dotColor(agent.phase)).frame(width: 7, height: 7)
                .help(Self.dotHelp(agent.phase))
        }
    }

    var body: some View {
        let renaming = store.renaming == session.id
        HStack(spacing: 5) {
            if renaming {
                RenameField(initial: session.displayName, font: .systemFont(ofSize: 13), alignment: .leading,
                            selectsBaseName: false) { name in
                    if let name { store.rename(session, to: name) }
                    store.renaming = nil
                    session.focus(in: window)
                }
            } else {
                Text(verbatim: session.displayName).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
            if let shortcut, !renaming {
                Text(verbatim: "⌘\(shortcut)")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.08)))
            }
            // One slot on the right, as in Otty (12-11): what the agent is doing, and the close button in its place while the
            // pointer is on the tab. A tab with nothing to show keeps the slot empty, so labels do not move.
            if !renaming {
                ZStack {
                    if canClose && hovering {
                        CloseButton { store.close(session, in: window) }
                    } else {
                        status
                    }
                }
                .frame(width: 18, height: 18)
            }
        }
        // Renaming: the edit box starts a little left of the label so the text inside stays where it was.
        .padding(.leading, renaming ? 10 - RenameField.padding - 2 : 10)
        .padding(.trailing, 5)
        .frame(height: TerminalTabBar.tabHeight)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: TileHeader.radius, style: .continuous)
            .fill(Color.primary.opacity(selected ? 0.09 : (hovering ? 0.05 : 0))))
        .foregroundStyle(selected ? .primary : .secondary)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        // One gesture, the click count read from the event: a separate double-click gesture would delay every single click.
        .onTapGesture { store.click(session, in: window) }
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
        for case let chat as ChatPane in subviews { chat.frame = bounds }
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
        if (window as? TerminalWindow)?.successor != nil { return }
        let store = TerminalStore.shared
        let shown = window is TerminalWindow || store.isOpen(window)
        let session = shown ? store.currentSession(for: window) : nil
        let wanted = session?.shownView
        for view in subviews where view !== wanted { view.removeFromSuperview() }
        guard let session, let wanted else { return }
        if wanted.superview !== self {
            let hadFocus = wanted.window != nil && TerminalStore.terminalHasKeyboard(wanted.window)
            wanted.removeFromSuperview()
            wanted.autoresizingMask = []
            wanted.frame = wanted is GhosttyTerminalView ? terminalFrame : bounds
            addSubview(wanted)
            // Behind the chat the terminal is large: in a low tile Claude Code folds a question's answers away ("+2 more options").
            if session.showsChat { session.view.setFrameSize(ChatPane.terminalSize) }
            if hadFocus { session.focus(in: window) }
        }
        if store.takeFocusRequest(window) { session.focus(in: window) }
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
    /// The document group that took over this window's terminals; the window only stays until the document is on screen.
    var successor: ObjectIdentifier?
    /// The sidebar's folders, handed on when a document group and a terminal window take each other's place.
    private(set) var tree = FileTree()

    static func make(frame: NSRect?, tree: FileTree? = nil) -> TerminalWindow {
        let rect = frame ?? NSRect(x: 0, y: 0, width: 1000, height: 680)
        let window = TerminalWindow(contentRect: rect,
                                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                    backing: .buffered, defer: false)
        if let frame { window.setFrame(frame, display: false) } else { window.center() }
        if let tree { window.tree = tree }
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.title = String(localized: "Terminal")
        // As in document windows, no title in the bar: the terminal tab and the workspace already name what is here.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // An empty toolbar gives the title bar the height document windows have, and the traffic lights their place.
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.tabbingMode = .disallowed
        // Full screen (green button) and the system's tiling (drag to a screen edge, Window › Move & Resize), as document windows have.
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.animationBehavior = .none
        window.backgroundColor = AppSettings.shared.chromeColor
        window.delegate = window
        window.contentView = NSHostingView(rootView: TerminalWindowContent(window: window, tree: window.tree))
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
        // The content holds the window: let go of it once closed, or every closed terminal window would stay (12-23).
        DispatchQueue.main.async { self.contentView = nil }
        AppDelegate.hideFromDockIfIdle()
    }

    func windowDidBecomeKey(_ notification: Notification) { Self.noteKey(self) }

    /// Close without the running-program question: the shell already ended, or the terminal moved to a document group.
    func closeWithoutAsking() { close() }
}

/// A terminal window: laid out as a document window is (TileArea), with an empty document tile where the document was,
/// the terminal at its usual position and size, and the workspace beside them when shown (12-10). Before, the terminal
/// filled the window and nothing showed where a document could go; a click there still left the keyboard in the terminal,
/// so ⌘N opened another terminal tab instead of a document. Opening a file brings a document back into this window's place.
private struct TerminalWindowContent: View {
    let window: NSWindow
    let tree: FileTree
    @ObservedObject private var store = TerminalStore.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        TileArea(window: window, sidebarShown: settings.showSidebar && !settings.workspaceFolders.isEmpty, ownCanvas: false,
                 showSidebar: { settings.showSidebar = true }) {
            EmptyDocument(window: window, hasTerminal: store.isOpen(window))
        } sidebar: {
            FileSidebar(documentURL: nil, tree: tree, docked: true) { settings.showSidebar = false }
        }
        .background { CanvasBackground() }
        .ignoresSafeArea()
        .frame(minWidth: 480, minHeight: 320)
        .onChange(of: store.revision, initial: true) {
            window.title = store.selected(in: window)?.displayName
                ?? settings.workspaceFolders.first.map { ($0 as NSString).lastPathComponent } ?? String(localized: "Terminal")
        }
    }
}

/// Where the document would be in a terminal window: the ways to start one. A click anywhere on it takes the keyboard
/// from the terminal, so ⌘N and ⌘T open a document, as they do with a document shown.
private struct EmptyDocument: View {
    let window: NSWindow
    let hasTerminal: Bool
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc.text").font(.system(size: 34, weight: .light)).foregroundStyle(.tertiary)
            if !settings.workspaceFolders.isEmpty {
                Text("Open a file from the workspace").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button("New Document") { NSDocumentController.shared.newDocument(nil) }
                Button("Open Document…") { NSDocumentController.shared.openDocument(nil) }
                // Hidden with ⌃` or its close button, the terminal comes back with its tabs; with none yet, one starts.
                if !hasTerminal {
                    Button(TerminalStore.shared.tabs(of: window).isEmpty ? "New Terminal" : "Show Terminal") { TerminalStore.shared.toggle(window) }
                }
            }
            .controlSize(.regular)
            if !settings.showSidebar && !settings.workspaceFolders.isEmpty {
                Button("Show Sidebar") { settings.showSidebar = true }.buttonStyle(.link).font(.system(size: 12))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { window.makeFirstResponder(nil) }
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

    /// A document was asked for while the terminal covers it: the terminal gives back half the window (12-16).
    static func makeRoomForDocument(in shown: NSWindow? = nil) {
        let settings = AppSettings.shared
        guard let window = shown ?? NSApp.keyWindow ?? NSApp.mainWindow, TerminalStore.shared.isOpen(window) else { return }
        let bottom = settings.terminalPosition == .bottom
        let side = bottom ? window.frame.height : window.frame.width - (settings.showSidebar ? settings.sidebarWidth : 0)
        guard (bottom ? settings.terminalHeight : settings.terminalWidth) > side - TileLayout.minMain else { return }
        let size = ((side - TileLayout.inset * 2) / 2).rounded()
        withAnimation(.easeOut(duration: 0.15)) { if bottom { settings.terminalHeight = size } else { settings.terminalWidth = size } }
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
/// Turned by Core Animation in the render server: a TimelineView(.animation) re-ran SwiftUI on the main thread at the
/// display's refresh rate for as long as Claude Code worked, a large share of Nib's CPU (12-10).
struct WorkingArc: View {
    var body: some View {
        ArcSpinner().accessibilityLabel(Text("Working"))
    }
}

private struct ArcSpinner: NSViewRepresentable {
    func makeNSView(context: Context) -> ArcSpinnerView { ArcSpinnerView() }
    func updateNSView(_ view: ArcSpinnerView, context: Context) {}
}

final class ArcSpinnerView: NSView {
    private let ring = CAShapeLayer()
    private let arc = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for shape in [ring, arc] {
            shape.fillColor = nil
            shape.lineWidth = 1.6
            shape.lineCap = .round
            layer?.addSublayer(shape)
        }
        arc.strokeEnd = 0.3
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let rect = bounds.insetBy(dx: 0.8, dy: 0.8)
        for shape in [ring, arc] {
            shape.frame = bounds
            shape.path = CGPath(ellipseIn: rect, transform: nil)
        }
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    /// Spins only while on screen; the animation is added again when the view comes back (a layer drops it when removed).
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        arc.removeAnimation(forKey: "spin")
        guard window != nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi
        spin.duration = 1
        spin.repeatCount = .infinity
        arc.add(spin, forKey: "spin")
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ring.strokeColor = NSColor.labelColor.withAlphaComponent(0.15).cgColor
            arc.strokeColor = NSColor.labelColor.withAlphaComponent(0.6).cgColor
        }
    }
}
