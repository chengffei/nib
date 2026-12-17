import AppKit
import SwiftUI

/// What the cards lie on (12-16): the desktop, blurred, in the gaps between and around them; darkened almost to black in the
/// dark theme, a pale grey in the light one. Either way the cards are lighter than it, so they stand out by depth; before,
/// the dark theme's gaps were a lighter grey than its cards and the window read flat. Text to read never sits on it: the
/// document and the terminal stay opaque. With Reduce Transparency on, the system draws the material as a plain colour.
final class CanvasView: NSVisualEffectView {
    private let tint = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .underWindowBackground
        blendingMode = .behindWindow
        // Same look when another app is in front: Nib is often read beside one.
        state = .active
        tint.wantsLayer = true
        tint.frame = bounds
        tint.autoresizingMask = [.width, .height]
        addSubview(tint)
        applyTint()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    /// Strong enough that the canvas stays deeper than the cards over any desktop, white included.
    private func applyTint() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        tint.layer?.backgroundColor = (dark ? NSColor(srgbRed: 0.02, green: 0.02, blue: 0.028, alpha: 0.8)
                                            : NSColor(srgbRed: 0.87, green: 0.88, blue: 0.90, alpha: 0.6)).cgColor
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct CanvasBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> CanvasView { CanvasView(frame: .zero) }
    func updateNSView(_ view: CanvasView, context: Context) {}
}
