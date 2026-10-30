import AppKit

/// The menu bar icon: a monochrome grapefruit wedge (rind arc plus three flesh segments),
/// drawn as a template image so macOS tints it for light and dark menu bars.
enum MenuBarIcon {
    static let image: NSImage = {
        let size = NSSize(width: 22, height: 18)
        let img = NSImage(size: size, flipped: true) { rect in
            draw(in: rect)
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Citrus"
        return img
    }()

    /// Draws the wedge into `rect` (flipped coordinates, origin top-left), apex at the top,
    /// tilted 12° counterclockwise like the logo.
    static func draw(in rect: NSRect) {
        let s = rect.height
        let radius = min(s * 0.76, rect.width * 0.69)
        let tilt: CGFloat = 12
        let start: CGFloat = 45 - tilt, end: CGFloat = 135 - tilt   // sweep through 90° - tilt
        // Shift the apex so the tilted arc ends sit evenly around the middle.
        let shift = radius * (cos(start * .pi / 180) + cos(end * .pi / 180)) / 2
        let apex = NSPoint(x: rect.midX - shift, y: rect.minY + s * 0.13)

        NSColor.black.setFill()
        NSColor.black.setStroke()

        // Rind: a thick arc along the outside, without the straight sides, like the logo.
        let rind = NSBezierPath()
        rind.appendArc(withCenter: apex, radius: radius - s * 0.045, startAngle: start, endAngle: end)
        rind.lineWidth = s * 0.09
        rind.lineCapStyle = .butt
        rind.stroke()

        // Flesh: the inner sector, split into three segments by two spokes from the apex.
        let fleshRadius = radius - s * 0.19
        let flesh = NSBezierPath()
        flesh.move(to: apex)
        flesh.appendArc(withCenter: apex, radius: fleshRadius, startAngle: start, endAngle: end)
        flesh.close()
        flesh.fill()

        NSGraphicsContext.current?.compositingOperation = .destinationOut
        let gaps = NSBezierPath()
        gaps.lineWidth = s * 0.075
        for angle in [start + 30, start + 60] {
            let rad = angle * .pi / 180
            gaps.move(to: apex)
            gaps.line(to: NSPoint(x: apex.x + (fleshRadius + 1) * cos(rad), y: apex.y + (fleshRadius + 1) * sin(rad)))
        }
        gaps.stroke()
        // A small pith at the apex, where the segments meet.
        let pith = s * 0.11
        NSBezierPath(ovalIn: NSRect(x: apex.x - pith, y: apex.y - pith, width: 2 * pith, height: 2 * pith)).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
    }
}
