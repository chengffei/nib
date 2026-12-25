import SwiftUI

/// The git branch icon: two commits on a line and a third branching off it. SF Symbols has only arrow.triangle.branch,
/// two arrows that read as a fork in the road, heavier than the outlined icons beside it. Drawn on a 14 pt square to
/// match an SF Symbol of 13 pt, as a template image so that menus, buttons and text colour it.
enum BranchIcon {
    static func image(size: CGFloat = 13, weight: CGFloat = 1.15) -> Image { Image(nsImage: nsImage(size: size, weight: weight)) }

    static func nsImage(size: CGFloat, weight: CGFloat) -> NSImage {
        let scale = size / 13
        let image = NSImage(size: NSSize(width: 14 * scale, height: 14 * scale), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: scale, y: scale)
            context.setLineWidth(weight)
            context.setLineCap(.round)
            let left: CGFloat = 3.5, right: CGFloat = 10.5, top: CGFloat = 3, bottom: CGFloat = 11, joint: CGFloat = 7.5, r: CGFloat = 1.75
            for centre in [CGPoint(x: left, y: top), CGPoint(x: left, y: bottom), CGPoint(x: right, y: top)] {
                context.addEllipse(in: CGRect(x: centre.x - r, y: centre.y - r, width: r * 2, height: r * 2))
            }
            context.move(to: CGPoint(x: left, y: top + r))
            context.addLine(to: CGPoint(x: left, y: bottom - r))
            context.move(to: CGPoint(x: right, y: top + r))
            context.addArc(tangent1End: CGPoint(x: right, y: joint), tangent2End: CGPoint(x: left, y: joint), radius: 2.25)
            context.addLine(to: CGPoint(x: left, y: joint))
            context.strokePath()
            return true
        }
        image.isTemplate = true
        return image
    }
}
