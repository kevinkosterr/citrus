import AppKit
import ImageIO
import UniformTypeIdentifiers

struct ImageConverter: Converter {
    var kinds: Set<FileKind> { [.image] }

    static let writable: Set<String> = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])

    static let catalogue: [(Format, UTType?)] = [
        (Format(id: "jpg", title: "JPG", ext: "jpg", symbol: "photo"), .jpeg),
        (Format(id: "png", title: "PNG", ext: "png", symbol: "photo.on.rectangle"), .png),
        (Format(id: "webp", title: "WebP", ext: "webp", symbol: "globe"), .webP),
        (Format(id: "heic", title: "HEIC", ext: "heic", symbol: "apple.logo"), .heic),
        (Format(id: "tiff", title: "TIFF", ext: "tiff", symbol: "doc.richtext"), .tiff),
        (Format(id: "avif", title: "AVIF", ext: "avif", symbol: "a.square"), UTType("public.avif")),
        (Format(id: "bmp", title: "BMP", ext: "bmp", symbol: "square.grid.3x3"), .bmp),
        (Format(id: "gif", title: "GIF", ext: "gif", symbol: "film"), .gif),
        (Format(id: "pdf", title: "PDF", ext: "pdf", symbol: "doc.text"), nil),
    ]

    func targets(for url: URL) -> [Format] {
        let currentExt = url.pathExtension.lowercased()
        return Self.catalogue.compactMap { f, ut in
            if f.ext == currentExt || (f.id == "jpg" && currentExt == "jpeg") { return nil }
            var f = f
            if let ut, !Self.writable.contains(ut.identifier) {
                if f.id == "webp", ExternalTools.shared.cwebp != nil { f.subtitle = "cwebp" }
                else if ExternalTools.shared.ffmpeg != nil { f.subtitle = "ffmpeg" }
                else { f.disabledReason = "This macOS version cannot encode \(f.title). Install \(f.id == "webp" ? "webp" : "ffmpeg") to enable it." }
            }
            return f
        }
    }

    func convert(_ url: URL, to format: Format, progress: @escaping Progress) async throws -> [URL] {
        let image = try ImageIO.load(url)
        let out = OutputLocation.url(for: url, ext: format.ext)
        if format.id == "pdf" {
            try ImageIO.writePDF([image], to: out)
        } else {
            guard let ut = Self.catalogue.first(where: { $0.0.id == format.id })?.1 else { throw ConvertError("Unknown format") }
            if Self.writable.contains(ut.identifier) {
                try ImageIO.write(image, to: out, type: ut, quality: Preferences.shared.imageQuality)
            } else {
                // ImageIO can't encode this one here; hand it to cwebp or ffmpeg via a lossless PNG.
                let tmp = try OutputLocation.tempDir().appendingPathComponent("frame.png")
                defer { try? FileManager.default.removeItem(at: tmp.deletingLastPathComponent()) }
                try ImageIO.write(image, to: tmp, type: .png, quality: 1)
                let quality = Int(Preferences.shared.imageQuality * 100)   // libwebp: 0–100, higher is better
                if format.id == "webp", let cwebp = ExternalTools.shared.cwebp {
                    try await Shell.run(cwebp.path, ["-quiet", "-q", "\(quality)", tmp.path, "-o", out.path])
                } else {
                    try await Media.ffmpeg(tmp, out: out, extraArgs: format.id == "webp" ? ["-quality", "\(quality)"] : [], progress: { _ in })
                }
            }
        }
        progress(1)
        return [out]
    }
}

/// Small wrapper over ImageIO / CoreGraphics used by converters and tools.
enum ImageIO {
    /// The extension for a copy of `source` saved as `type`: the source's own spelling when the
    /// type is unchanged (jpg stays jpg), otherwise the type's usual one.
    static func filenameExtension(for type: UTType, like source: URL) -> String {
        if let own = source.utType, own == type, !source.pathExtension.isEmpty { return source.pathExtension }
        if type == .jpeg { return "jpg" }
        return type.preferredFilenameExtension ?? "png"
    }

    static func load(_ url: URL) throws -> CGImage {
        if url.pathExtension.lowercased() == "svg" {
            guard let ns = NSImage(contentsOf: url) else { throw ConvertError("Could not read SVG") }
            let size = ns.size.width > 0 ? ns.size : NSSize(width: 1024, height: 1024)
            let scale: CGFloat = max(1, 2048 / max(size.width, size.height))
            let px = NSSize(width: size.width * scale, height: size.height * scale)
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(px.width), pixelsHigh: Int(px.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw ConvertError("Could not rasterise SVG") }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            ns.draw(in: NSRect(origin: .zero, size: px))
            NSGraphicsContext.restoreGraphicsState()
            guard let cg = rep.cgImage else { throw ConvertError("Could not rasterise SVG") }
            return cg
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { throw ConvertError("Could not read image \(url.lastPathComponent)") }
        // Honour EXIF orientation so output isn't sideways.
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let o = props[kCGImagePropertyOrientation] as? UInt32, o != 1 {
            return oriented(img, orientation: o)
        }
        return img
    }

    static func metadata(_ url: URL) -> [CFString: Any] {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return [:] }
        return p
    }

    static func write(_ image: CGImage, to url: URL, type: UTType, quality: Double, metadata: [CFString: Any]? = nil) throws {
        var img = image
        // Formats without alpha get flattened onto white instead of turning black.
        if [UTType.jpeg, .bmp].contains(type), img.alphaInfo != .none, img.alphaInfo != .noneSkipLast, img.alphaInfo != .noneSkipFirst {
            img = flatten(img)
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw ConvertError("Cannot write \(type.preferredFilenameExtension ?? type.identifier) on this Mac")
        }
        var opts: [CFString: Any] = metadata ?? [:]
        opts[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(dest, img, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ConvertError("Encoding failed for \(url.lastPathComponent)") }
    }

    static func writePDF(_ images: [CGImage], to url: URL) throws {
        guard let consumer = CGDataConsumer(url: url as CFURL), let ctx = CGContext(consumer: consumer, mediaBox: nil, nil) else { throw ConvertError("Cannot create PDF") }
        for img in images {
            var box = CGRect(x: 0, y: 0, width: img.width, height: img.height)
            ctx.beginPage(mediaBox: &box)
            ctx.draw(img, in: box)
            ctx.endPage()
        }
        ctx.closePDF()
    }

    static func flatten(_ img: CGImage) -> CGImage {
        guard let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return img }
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return ctx.makeImage() ?? img
    }

    static func oriented(_ img: CGImage, orientation: UInt32) -> CGImage {
        let ns = NSImage(cgImage: img, size: .zero)
        let rotated: CGFloat
        var flip = false
        switch orientation {
        case 2: rotated = 0; flip = true
        case 3: rotated = 180
        case 4: rotated = 180; flip = true
        case 5: rotated = 90; flip = true
        case 6: rotated = -90
        case 7: rotated = -90; flip = true
        case 8: rotated = 90
        default: return img
        }
        let w = CGFloat(img.width), h = CGFloat(img.height)
        let swap = [5, 6, 7, 8].contains(Int(orientation))
        let outSize = swap ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        guard let ctx = CGContext(data: nil, width: Int(outSize.width), height: Int(outSize.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return img }
        ctx.translateBy(x: outSize.width / 2, y: outSize.height / 2)
        ctx.rotate(by: rotated * .pi / 180)
        if flip { ctx.scaleBy(x: -1, y: 1) }
        ctx.draw(img, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        _ = ns
        return ctx.makeImage() ?? img
    }

    static func transform(_ img: CGImage, size: CGSize? = nil, _ body: (CGContext, CGRect) -> Void) throws -> CGImage {
        let s = size ?? CGSize(width: img.width, height: img.height)
        guard let ctx = CGContext(data: nil, width: Int(s.width), height: Int(s.height), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ConvertError("Cannot create canvas") }
        ctx.interpolationQuality = .high
        body(ctx, CGRect(origin: .zero, size: s))
        guard let out = ctx.makeImage() else { throw ConvertError("Render failed") }
        return out
    }
}
