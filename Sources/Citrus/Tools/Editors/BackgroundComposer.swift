import AppKit
import CoreImage

/// Everything the editor lets you choose. Rendering lives in `BackgroundComposer`.
struct BackgroundSettings: Equatable {
    enum Style: String, CaseIterable, Identifiable {
        case color = "Colour", gradient = "Gradient", blur = "Blurred photo", image = "Image"
        var id: String { rawValue }
    }

    enum Ratio: String, CaseIterable, Identifiable {
        case original = "Original", square = "1:1", portrait = "4:5", story = "9:16", wide = "16:9"
        var id: String { rawValue }
        /// width ÷ height, nil keeps the subject's own proportions.
        var value: CGFloat? {
            switch self {
            case .original: return nil
            case .square: return 1
            case .portrait: return 4.0 / 5.0
            case .story: return 9.0 / 16.0
            case .wide: return 16.0 / 9.0
            }
        }
    }

    var style: Style = .color
    var color = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    var gradientStart = CGColor(srgbRed: 0.98, green: 0.55, blue: 0.35, alpha: 1)
    var gradientEnd = CGColor(srgbRed: 0.96, green: 0.16, blue: 0.22, alpha: 1)
    /// Degrees, 0 = left→right, 90 = bottom→top.
    var gradientAngle: Double = 45
    /// 0…100, scaled with the canvas so the preview and the full-size output match.
    var blur: Double = 35
    var imageURL: URL?
    /// Space around the subject as a fraction of its longer side, 0…0.5.
    var padding: Double = 0.08
    var ratio: Ratio = .original
    /// Run Vision's subject lifter first, so a photo with its own background gets a new one.
    var cutout = false
    /// Corner radius as a fraction of the subject's shorter side, 0…0.25.
    var corner: Double = 0
    var shadow = false

    /// True when the output can have see-through pixels, which forces PNG.
    var hasTransparency: Bool { style == .color && color.alpha < 0.999 }
}

// MARK: - Renderer

/// Draws `subject` centred on a new canvas. Pure CoreGraphics, safe off the main thread.
enum BackgroundComposer {
    static func canvasSize(for subject: CGSize, settings: BackgroundSettings) -> CGSize {
        let pad = CGFloat(settings.padding) * max(subject.width, subject.height)
        var w = subject.width + 2 * pad, h = subject.height + 2 * pad
        if let r = settings.ratio.value {
            if w / h < r { w = h * r } else { h = w / r }
        }
        return CGSize(width: max(1, ceil(w)), height: max(1, ceil(h)))
    }

    /// - Parameters:
    ///   - subject: what goes on top (the photo, or its cutout)
    ///   - original: the untouched photo, used for the "Blurred photo" style
    ///   - backdrop: the picked image for the "Image" style
    static func render(subject: CGImage, original: CGImage, backdrop: CGImage?, settings: BackgroundSettings) throws -> CGImage {
        let subjectSize = CGSize(width: subject.width, height: subject.height)
        let size = canvasSize(for: subjectSize, settings: settings)
        let rgb = CGColorSpaceCreateDeviceRGB()
        let alpha: CGImageAlphaInfo = settings.hasTransparency ? .premultipliedLast : .noneSkipLast
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: rgb, bitmapInfo: alpha.rawValue) else {
            throw ConvertError("Cannot create a \(Int(size.width)) × \(Int(size.height)) canvas")
        }
        let canvas = CGRect(origin: .zero, size: size)

        switch settings.style {
        case .color:
            ctx.setFillColor(settings.color)
            ctx.fill(canvas)
        case .gradient:
            let colors = [settings.gradientStart, settings.gradientEnd].map { $0.converted(to: rgb, intent: .defaultIntent, options: nil) ?? $0 }
            if let g = CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: [0, 1]) {
                let a = settings.gradientAngle * .pi / 180
                let dir = CGPoint(x: cos(a), y: sin(a))
                let half = (abs(dir.x) * size.width + abs(dir.y) * size.height) / 2
                let c = CGPoint(x: canvas.midX, y: canvas.midY)
                ctx.drawLinearGradient(g, start: CGPoint(x: c.x - dir.x * half, y: c.y - dir.y * half),
                                       end: CGPoint(x: c.x + dir.x * half, y: c.y + dir.y * half), options: [])
            }
        case .blur, .image:
            let source = settings.style == .blur ? original : (backdrop ?? original)
            var filled = aspectFill(source, in: size)
            if settings.style == .blur, settings.blur > 0 {
                filled = try gaussianBlur(filled, radius: settings.blur / 1000 * max(size.width, size.height))
            }
            ctx.draw(filled, in: canvas)
        }

        let rect = CGRect(x: (size.width - subjectSize.width) / 2, y: (size.height - subjectSize.height) / 2,
                          width: subjectSize.width, height: subjectSize.height)
        let radius = CGFloat(settings.corner) * min(subjectSize.width, subjectSize.height)
        ctx.saveGState()
        if settings.shadow {
            let spread = 0.04 * max(subjectSize.width, subjectSize.height)
            ctx.setShadow(offset: CGSize(width: 0, height: -spread * 0.4), blur: spread, color: CGColor(gray: 0, alpha: 0.4))
        }
        // A transparency layer makes the shadow follow the rounded/cut-out silhouette as a whole.
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        if radius > 0 {
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.clip()
        }
        ctx.draw(subject, in: rect)
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        guard let out = ctx.makeImage() else { throw ConvertError("Render failed") }
        return out
    }

    /// Scales `img` so it covers `size`, cropping the overflow around the centre.
    static func aspectFill(_ img: CGImage, in size: CGSize) -> CGImage {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return img }
        let w = CGFloat(img.width), h = CGFloat(img.height)
        let scale = max(size.width / w, size.height / h)
        let fw = w * scale, fh = h * scale
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: (size.width - fw) / 2, y: (size.height - fh) / 2, width: fw, height: fh))
        return ctx.makeImage() ?? img
    }

    static func gaussianBlur(_ img: CGImage, radius: CGFloat) throws -> CGImage {
        let input = CIImage(cgImage: img)
        guard let f = CIFilter(name: "CIGaussianBlur") else { throw ConvertError("Blur unavailable") }
        f.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
        f.setValue(radius, forKey: kCIInputRadiusKey)
        guard let out = f.outputImage?.cropped(to: input.extent),
              let cg = CIContext().createCGImage(out, from: input.extent) else { throw ConvertError("Blur failed") }
        return cg
    }

    /// A smaller copy for live previews; the full image is only rendered on Apply.
    static func thumbnail(_ img: CGImage, maxSide: CGFloat = 1200) -> CGImage {
        let w = CGFloat(img.width), h = CGFloat(img.height)
        let scale = min(1, maxSide / max(w, h))
        guard scale < 1 else { return img }
        let size = CGSize(width: max(1, w * scale), height: max(1, h * scale))
        return (try? ImageIO.transform(img, size: size) { c, r in c.interpolationQuality = .high; c.draw(img, in: r) }) ?? img
    }
}

// MARK: - Editor model

extension BackgroundSettings {
    /// Looks used by `--demo-background` so screenshots and headless tests are repeatable.
    static func demoPreset(_ name: String) -> BackgroundSettings {
        var s = BackgroundSettings()
        switch name {
        case "gradient": s.style = .gradient; s.padding = 0.12; s.corner = 0.06; s.shadow = true
        case "blur": s.style = .blur; s.padding = 0.15; s.ratio = .square; s.corner = 0.04; s.shadow = true
        case "cutout": s.style = .gradient; s.cutout = true; s.padding = 0.05
        case "clear": s.style = .color; s.color = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0); s.padding = 0.1; s.corner = 0.1; s.shadow = true
        default: s.style = .color; s.padding = 0.1
        }
        return s
    }
}
