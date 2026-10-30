// Renders the Citrus app icon to Support/AppIcon.icns: the grapefruit wedge from
// Support/Logo.svg on a macOS-style rounded square.
// Usage, from macos/: swift scripts/make-icon.swift Support/AppIcon.icns
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let logo = NSImage(contentsOf: out.deletingLastPathComponent().appendingPathComponent("Logo.svg"))!

func render(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    // Apple's icon grid: the squircle fills ~82% of the canvas, the rest is transparent margin.
    let inset = s * 0.09
    let bg = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset), xRadius: s * 0.185, yRadius: s * 0.185)
    // A light, warm background: near-white at the top to pale cream at the bottom.
    NSGradient(colors: [NSColor(red: 1.00, green: 0.99, blue: 0.97, alpha: 1), NSColor(red: 1.00, green: 0.93, blue: 0.87, alpha: 1)])!.draw(in: bg, angle: -90)
    // The wedge, fitted by its own aspect ratio, with a soft shadow so the pale pith reads against the background.
    let aspect = logo.size.width / logo.size.height
    let width = s * 0.92, height = width / aspect
    let target = NSRect(x: (s - width) / 2, y: (s - height) / 2 - s * 0.01, width: width, height: height)
    let shadow = NSShadow()
    shadow.shadowColor = NSColor(red: 0.6, green: 0.15, blue: 0.05, alpha: 0.25)
    shadow.shadowBlurRadius = s * 0.03
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.015)
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    logo.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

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
