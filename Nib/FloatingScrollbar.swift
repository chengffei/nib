import SwiftUI

/// A floating scrollbar for a SwiftUI list, like the one the document draws (Web/src/scrollbar.js): a thin glass thumb
/// that shows while scrolling or when the pointer nears the edge, widens under the pointer, can be dragged, and fades
/// about a second after scrolling stops. The list's own scroller is hidden (`.scrollIndicators(.never)`): with a mouse
/// attached the system draws it as a thick bar with a grey track (12-09).
///
/// SwiftUI's scroll-geometry APIs do not reach a List on macOS (checked 12-09), so the list's NSScrollView is found and
/// only observed; scrolling by dragging the thumb goes through AppKit, outside SwiftUI's updates. Changing the scroll
/// view's own settings from SwiftUI made Nib crash (see FileSidebar), so nothing about it is changed here.
struct FloatingScrollbar: ViewModifier {
    @StateObject private var model = ScrollbarModel()

    func body(content: Content) -> some View {
        content
            .scrollIndicators(.never)
            .background(ScrollViewFinder(model: model))
            .overlay(alignment: .trailing) { ScrollbarTrack(model: model) }
    }
}

extension View {
    func floatingScrollbar() -> some View { modifier(FloatingScrollbar()) }
}

@MainActor
final class ScrollbarModel: ObservableObject {
    @Published var offset: CGFloat = 0
    @Published var contentHeight: CGFloat = 0
    @Published var visibleHeight: CGFloat = 0
    @Published var visible = false
    weak var scrollView: NSScrollView?
    private var hide: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []

    var scrollable: Bool { contentHeight > visibleHeight + 1 }

    func attach(_ scrollView: NSScrollView) {
        guard self.scrollView !== scrollView else { return }
        self.scrollView = scrollView
        // Selection in these lists only carries the click (FileList.picked): the system's blue flashed for two frames
        // before it was cleared (12-22). Rows draw their own hover and current marks.
        (scrollView.documentView as? NSTableView)?.selectionHighlightStyle = .none
        observers.forEach(NotificationCenter.default.removeObserver)
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        observers = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.read(scrolled: name == NSView.boundsDidChangeNotification) }
            }
        }
        read(scrolled: false)
    }

    /// Read the scroll position; called from AppKit notifications, never inside a SwiftUI update.
    func read(scrolled: Bool) {
        guard let scrollView else { return }
        let clip = scrollView.contentView
        let content = scrollView.documentView?.frame.height ?? 0
        if offset != clip.bounds.minY { offset = clip.bounds.minY }
        if contentHeight != content { contentHeight = content }
        if visibleHeight != clip.bounds.height { visibleHeight = clip.bounds.height }
        if scrolled { flash() }
    }

    /// Show now, hide a second after the last scroll (kept while hovered or dragged).
    func flash(hold: Bool = false) {
        hide?.cancel()
        if !visible { visible = true }
        guard !hold else { return }
        let work = DispatchWorkItem { [weak self] in self?.visible = false }
        hide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// Scroll so the content at `fraction` (0 top … 1 bottom of the scrollable range) is shown.
    func scroll(toFraction fraction: CGFloat) {
        guard let scrollView, scrollable else { return }
        let y = max(0, min(1, fraction)) * (contentHeight - visibleHeight)
        scrollView.contentView.scroll(to: NSPoint(x: scrollView.contentView.bounds.minX, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
}

/// Finds the list's scroll view: the nearest NSScrollView that covers this background view.
private struct ScrollViewFinder: NSViewRepresentable {
    let model: ScrollbarModel
    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.model = model
        return probe
    }
    func updateNSView(_ view: Probe, context: Context) {}

    final class Probe: NSView {
        weak var model: ScrollbarModel?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.find() }
        }

        private func find() {
            guard let window, let model else { return }
            let mine = convert(bounds, to: nil)
            var ancestor = superview
            for _ in 0..<8 {
                guard let current = ancestor else { return }
                if let scrollView = Self.scrollViews(in: current).first(where: { $0.window === window && $0.convert($0.bounds, to: nil).intersects(mine) }) {
                    model.attach(scrollView)
                    return
                }
                ancestor = current.superview
            }
        }

        private static func scrollViews(in view: NSView) -> [NSScrollView] {
            view.subviews.flatMap { sub -> [NSScrollView] in (sub as? NSScrollView).map { [$0] } ?? scrollViews(in: sub) }
        }
    }
}

/// The track along the trailing edge: 14 pt wide so the pointer can find it; the thumb is 6 pt, 9 pt under the pointer.
private struct ScrollbarTrack: View {
    @ObservedObject var model: ScrollbarModel
    @State private var hovering = false
    @State private var dragStart: (location: CGFloat, fraction: CGFloat)?

    static let pad: CGFloat = 6
    static let minThumb: CGFloat = 32

    var body: some View {
        GeometryReader { geometry in
            let track = geometry.size.height - Self.pad * 2
            let range = max(1, model.contentHeight - model.visibleHeight)
            let thumb = min(track, max(Self.minThumb, track * model.visibleHeight / max(1, model.contentHeight)))
            let fraction = min(1, max(0, model.offset / range))
            let width: CGFloat = hovering || dragStart != nil ? 9 : 6
            ZStack(alignment: .topTrailing) {
                Color.clear
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(hovering || dragStart != nil ? 0.42 : 0.3))
                    .modifier(ThumbGlass())
                    .frame(width: width, height: thumb)
                    .padding(.trailing, 3)
                    .offset(y: Self.pad + fraction * (track - thumb))
            }
            .contentShape(Rectangle())
            .opacity(model.scrollable && (model.visible || hovering || dragStart != nil) ? 1 : 0)
            .animation(.easeOut(duration: model.visible ? 0.12 : 0.4), value: model.visible)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .onHover { inside in
                hovering = inside && model.scrollable
                if hovering { model.flash(hold: true) } else { model.flash() }
            }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    guard model.scrollable, track > thumb else { return }
                    if dragStart == nil {
                        // Pressing on the thumb drags it from where it was taken; pressing the track jumps there first.
                        let top = Self.pad + fraction * (track - thumb)
                        let onThumb = value.startLocation.y >= top && value.startLocation.y <= top + thumb
                        let start = onThumb ? fraction : (value.startLocation.y - Self.pad - thumb / 2) / (track - thumb)
                        dragStart = (value.startLocation.y, start)
                    }
                    guard let dragStart else { return }
                    model.scroll(toFraction: dragStart.fraction + (value.location.y - dragStart.location) / (track - thumb))
                    model.flash(hold: true)
                }
                .onEnded { _ in
                    dragStart = nil
                    model.flash()
                })
        }
        .frame(width: 14)
        .allowsHitTesting(model.scrollable)
    }
}

/// Liquid Glass on macOS 26 (as the title bar tools), a plain translucent fill before.
private struct ThumbGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(.regular, in: Capsule(style: .continuous))
        } else {
            content
        }
    }
}
