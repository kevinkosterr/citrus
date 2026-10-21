// Renders the Citrus app icon (a citrus with a leaf on a rounded square) to Support/AppIcon.icns.
import AppKit

func render(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let inset = s * 0.08
    let bg = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset), xRadius: s * 0.2, yRadius: s * 0.2)
    NSGradient(colors: [NSColor(red: 0.30, green: 0.12, blue: 0.40, alpha: 1), NSColor(red: 0.16, green: 0.06, blue: 0.24, alpha: 1)])!.draw(in: bg, angle: -90)
    // citrus body
    let body = NSBezierPath(ovalIn: NSRect(x: s * 0.24, y: s * 0.18, width: s * 0.52, height: s * 0.50))
    NSGradient(colors: [NSColor(red: 0.76, green: 0.42, blue: 0.86, alpha: 1), NSColor(red: 0.48, green: 0.18, blue: 0.62, alpha: 1)])!.draw(in: body, relativeCenterPosition: NSPoint(x: -0.3, y: 0.4))
    // crease
    let crease = NSBezierPath()
    crease.move(to: NSPoint(x: s * 0.50, y: s * 0.66)); crease.curve(to: NSPoint(x: s * 0.50, y: s * 0.22), controlPoint1: NSPoint(x: s * 0.42, y: s * 0.52), controlPoint2: NSPoint(x: s * 0.44, y: s * 0.34))
    NSColor(white: 0, alpha: 0.18).setStroke(); crease.lineWidth = s * 0.015; crease.stroke()
    // highlight
    let hl = NSBezierPath(ovalIn: NSRect(x: s * 0.33, y: s * 0.50, width: s * 0.12, height: s * 0.08))
    NSColor(white: 1, alpha: 0.35).setFill(); hl.fill()
    // stem + leaf
    let stem = NSBezierPath(); stem.move(to: NSPoint(x: s * 0.50, y: s * 0.66)); stem.line(to: NSPoint(x: s * 0.52, y: s * 0.78))
    NSColor(red: 0.35, green: 0.22, blue: 0.12, alpha: 1).setStroke(); stem.lineWidth = s * 0.03; stem.lineCapStyle = .round; stem.stroke()
    let leaf = NSBezierPath(); leaf.move(to: NSPoint(x: s * 0.52, y: s * 0.74))
    leaf.curve(to: NSPoint(x: s * 0.72, y: s * 0.80), controlPoint1: NSPoint(x: s * 0.56, y: s * 0.84), controlPoint2: NSPoint(x: s * 0.66, y: s * 0.86))
    leaf.curve(to: NSPoint(x: s * 0.52, y: s * 0.74), controlPoint1: NSPoint(x: s * 0.66, y: s * 0.72), controlPoint2: NSPoint(x: s * 0.58, y: s * 0.70))
    NSColor(red: 0.42, green: 0.72, blue: 0.40, alpha: 1).setFill(); leaf.fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let set = out.deletingLastPathComponent().appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! render(px).representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent("icon_\(name).png"))
}
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil"); p.arguments = ["-c", "icns", set.path, "-o", out.path]
try! p.run(); p.waitUntilExit()
try? FileManager.default.removeItem(at: set)
print("wrote \(out.path)")
