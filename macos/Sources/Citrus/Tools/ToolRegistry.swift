import AppKit
import AVFoundation
import PDFKit
import Quartz
import Vision
import UniformTypeIdentifiers

/// The Tools wheel: file-specific edits that produce a new copy beside the original.
enum ToolRegistry {
    static func wheelItems(for urls: [URL]) -> [WheelItem] {
        guard let first = urls.first else { return [] }
        let items: [WheelItem]
        switch first.fileKind {
        case .image: items = imageTools(urls)
        case .pdf: items = pdfTools(urls)
        case .video: items = videoTools(urls)
        case .audio: items = audioTools(urls)
        default: items = []
        }
        if items.isEmpty {
            return [WheelItem(id: "none", title: "No tools", symbol: "wrench", disabledReason: "Citrus has no tools for \(first.fileKind.title.lowercased()) files yet.") { _ in }]
        }
        return items
    }

    // MARK: Images

    private static func imageTools(_ urls: [URL]) -> [WheelItem] {
        let images = urls.filter { $0.fileKind == .image }
        func each(_ id: String, _ title: String, _ symbol: String, _ suffix: String, keepExt: Bool = true, _ body: @escaping (CGImage, URL) throws -> (CGImage, UTType?)) -> WheelItem {
            WheelItem(id: id, title: title, symbol: symbol) { urls in
                for (i, u) in urls.enumerated() where u.fileKind == .image {
                    let img = try ImageIO.load(u)
                    let (result, forcedType) = try body(img, u)
                    let type = forcedType ?? outputType(for: u)
                    let out = OutputLocation.url(for: u, ext: ImageIO.filenameExtension(for: type, like: u), suffix: suffix)
                    try ImageIO.write(result, to: out, type: type, quality: Preferences.shared.imageQuality)
                    JobCenter.progress(Double(i + 1) / Double(urls.count))
                }
            }
        }
        return [
            WheelItem(id: "crop", title: "Crop", symbol: "crop") { urls in
                for u in urls where u.fileKind == .image { try await CropWindow.run(u) }
            },
            each("compress", "Compress", "arrow.down.right.and.arrow.up.left", " compressed") { img, u in
                let type: UTType = (img.alphaInfo == .none || img.alphaInfo == .noneSkipLast || img.alphaInfo == .noneSkipFirst) ? .jpeg : .heic
                let maxSide: CGFloat = 2048
                let w = CGFloat(img.width), h = CGFloat(img.height)
                let scale = min(1, maxSide / max(w, h))
                let resized = scale < 1 ? try ImageIO.transform(img, size: CGSize(width: w * scale, height: h * scale)) { c, r in c.draw(img, in: r) } : img
                return (resized, ImageConverter.writable.contains(type.identifier) ? type : .jpeg)
            },
            each("resize", "Resize ½", "arrow.down.left.and.arrow.up.right.rectangle", " small") { img, _ in
                let s = CGSize(width: max(1, img.width / 2), height: max(1, img.height / 2))
                return (try ImageIO.transform(img, size: s) { c, r in c.draw(img, in: r) }, nil)
            },
            each("rotate", "Rotate 90°", "rotate.right", " rotated") { img, _ in
                let s = CGSize(width: img.height, height: img.width)
                return (try ImageIO.transform(img, size: s) { c, r in
                    c.translateBy(x: r.midX, y: r.midY); c.rotate(by: -.pi / 2)
                    c.draw(img, in: CGRect(x: -CGFloat(img.width) / 2, y: -CGFloat(img.height) / 2, width: CGFloat(img.width), height: CGFloat(img.height)))
                }, nil)
            },
            each("flip", "Flip", "arrow.left.and.right.righttriangle.left.righttriangle.right", " flipped") { img, _ in
                (try ImageIO.transform(img) { c, r in c.translateBy(x: r.width, y: 0); c.scaleBy(x: -1, y: 1); c.draw(img, in: r) }, nil)
            },
            each("gray", "Grayscale", "circle.lefthalf.filled", " gray") { img, _ in
                let f = CIFilter(name: "CIPhotoEffectMono")!
                f.setValue(CIImage(cgImage: img), forKey: kCIInputImageKey)
                guard let o = f.outputImage, let cg = CIContext().createCGImage(o, from: o.extent) else { throw ConvertError("Filter failed") }
                return (cg, nil)
            },
            each("nobg", "Remove BG", "person.crop.rectangle.badge.plus", " cutout") { img, _ in
                (try removeBackground(img), .png)
            },
            WheelItem(id: "background", title: "Add background", symbol: "rectangle.fill.on.rectangle.fill") { urls in
                try await BackgroundWindow.run(urls)
            },
            WheelItem(id: "ocr", title: "OCR text", symbol: "doc.text.magnifyingglass") { urls in
                for (i, u) in urls.enumerated() where u.fileKind == .image {
                    let text = try recogniseText(in: try ImageIO.load(u))
                    try text.write(to: OutputLocation.url(for: u, ext: "txt"), atomically: true, encoding: .utf8)
                    JobCenter.progress(Double(i + 1) / Double(urls.count))
                }
            },
            WheelItem(id: "combine", title: "Combine to PDF", subtitle: images.count > 1 ? "\(images.count) images" : nil, symbol: "doc.on.doc",
                      disabledReason: images.count > 1 ? nil : "Drag two or more images to combine them into one PDF.") { urls in
                let sorted = urls.filter { $0.fileKind == .image }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                let pages = try sorted.map { try ImageIO.load($0) }
                try ImageIO.writePDF(pages, to: OutputLocation.url(for: sorted[0], ext: "pdf", suffix: " combined"))
            },
            each("strip", "Strip metadata", "eye.slash", " clean") { img, _ in (img, nil) },
        ]
    }

    /// Vision OCR: lines in reading order, paragraphs separated by blank lines.
    static func recogniseText(in img: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: img).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        guard !lines.isEmpty else { throw ConvertError("No text found in the image") }
        return lines.joined(separator: "\n") + "\n"
    }

    static func outputType(for url: URL) -> UTType {
        let t = url.utType ?? .png
        if ImageConverter.writable.contains(t.identifier), t != .svg { return t }
        return .png
    }

    static func removeBackground(_ img: CGImage) throws -> CGImage {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: img)
        try handler.perform([request])
        guard let result = request.results?.first else { throw ConvertError("No foreground subject found") }
        let mask = try result.generateMaskedImage(ofInstances: result.allInstances, from: handler, croppedToInstancesExtent: false)
        let ci = CIImage(cvPixelBuffer: mask)
        guard let cg = CIContext().createCGImage(ci, from: ci.extent) else { throw ConvertError("Mask render failed") }
        return cg
    }

    // MARK: PDF

    private static func pdfTools(_ urls: [URL]) -> [WheelItem] {
        var items = [
            WheelItem(id: "split", title: "Split pages", symbol: "square.split.2x1") { urls in
                for u in urls where u.fileKind == .pdf {
                    guard let doc = PDFDocument(url: u) else { throw ConvertError("Cannot open PDF") }
                    let dir = OutputLocation.uniqueFolder(for: u, suffix: " pages")
                    let base = u.deletingPathExtension().lastPathComponent
                    for i in 0..<doc.pageCount {
                        guard let page = doc.page(at: i) else { continue }
                        let single = PDFDocument(); single.insert(page, at: 0)
                        single.write(to: dir.appendingPathComponent(String(format: "%@-%03d.pdf", base, i + 1)))
                        JobCenter.progress(Double(i + 1) / Double(doc.pageCount))
                    }
                }
            },
            WheelItem(id: "compress", title: "Compress", symbol: "arrow.down.right.and.arrow.up.left") { urls in
                for u in urls where u.fileKind == .pdf {
                    guard let doc = PDFDocument(url: u) else { throw ConvertError("Cannot open PDF") }
                    let out = OutputLocation.url(for: u, ext: "pdf", suffix: " compressed")
                    // Re-rasterising images is heavy; rely on Quartz's PDF filter when present, else rewrite with PDFKit.
                    let filterURL = URL(fileURLWithPath: "/System/Library/Filters/Reduce File Size.qfilter")
                    if let filter = QuartzFilter(url: filterURL), let data = doc.dataRepresentation(options: [:]) {
                        let ctx = CGContext(consumer: CGDataConsumer(url: out as CFURL)!, mediaBox: nil, nil)!
                        filter.apply(to: ctx)
                        if let src = CGPDFDocument(CGDataProvider(data: data as CFData)!) {
                            for i in 1...max(1, src.numberOfPages) {
                                guard let p = src.page(at: i) else { continue }
                                var box = p.getBoxRect(.mediaBox)
                                ctx.beginPage(mediaBox: &box); ctx.drawPDFPage(p); ctx.endPage()
                            }
                        }
                        ctx.closePDF()
                    } else {
                        doc.write(to: out)
                    }
                }
            },
            WheelItem(id: "images", title: "Extract text", symbol: "text.viewfinder") { urls in
                for u in urls where u.fileKind == .pdf {
                    guard let doc = PDFDocument(url: u) else { throw ConvertError("Cannot open PDF") }
                    let out = OutputLocation.url(for: u, ext: "txt")
                    try (doc.string ?? "").write(to: out, atomically: true, encoding: .utf8)
                }
            },
            WheelItem(id: "rotate", title: "Rotate 90°", symbol: "rotate.right") { urls in
                for u in urls where u.fileKind == .pdf {
                    guard let doc = PDFDocument(url: u) else { throw ConvertError("Cannot open PDF") }
                    for i in 0..<doc.pageCount { doc.page(at: i)?.rotation += 90 }
                    doc.write(to: OutputLocation.url(for: u, ext: "pdf", suffix: " rotated"))
                }
            },
            WheelItem(id: "ocr", title: "OCR text", symbol: "doc.text.magnifyingglass") { urls in
                for u in urls where u.fileKind == .pdf {
                    guard let doc = PDFDocument(url: u) else { throw ConvertError("Cannot open PDF") }
                    var text = ""
                    for i in 0..<doc.pageCount {
                        guard let page = doc.page(at: i) else { continue }
                        if let own = page.string, own.trimmingCharacters(in: .whitespacesAndNewlines).count > 20 {
                            text += own   // real text layer: keep it
                        } else {
                            text += (try? recogniseText(in: try PDFTools.render(page, dpi: 200))) ?? ""
                        }
                        text += "\n\n"
                        JobCenter.progress(Double(i + 1) / Double(doc.pageCount))
                    }
                    try text.write(to: OutputLocation.url(for: u, ext: "txt", suffix: " ocr"), atomically: true, encoding: .utf8)
                }
            },
            WheelItem(id: "password", title: "Password…", symbol: "lock.doc") { urls in
                guard let password = await PasswordPrompt.ask(title: "Protect PDF", message: "Opening the copy will require this password.") else { return }
                for u in urls where u.fileKind == .pdf {
                    guard let doc = PDFDocument(url: u) else { throw ConvertError("Cannot open PDF") }
                    let out = OutputLocation.url(for: u, ext: "pdf", suffix: " locked")
                    guard doc.write(to: out, withOptions: [.userPasswordOption: password, .ownerPasswordOption: password]) else { throw ConvertError("Could not write the protected PDF") }
                }
            },
            WheelItem(id: "unlock", title: "Remove password", symbol: "lock.open.doc",
                      disabledReason: urls.contains(where: { PDFDocument(url: $0)?.isLocked == true }) ? nil : "This PDF has no password.") { urls in
                for u in urls where u.fileKind == .pdf {
                    guard let doc = PDFDocument(url: u) else { throw ConvertError("Cannot open PDF") }
                    guard doc.isLocked else { continue }
                    guard let password = await PasswordPrompt.ask(title: "Unlock \(u.lastPathComponent)", message: "Enter the PDF's password to save an unlocked copy."),
                          doc.unlock(withPassword: password) else { throw ConvertError("Wrong password") }
                    doc.write(to: OutputLocation.url(for: u, ext: "pdf", suffix: " unlocked"))
                }
            },
            WheelItem(id: "strip", title: "Strip metadata", symbol: "eye.slash") { urls in
                for u in urls where u.fileKind == .pdf {
                    guard let doc = PDFDocument(url: u) else { throw ConvertError("Cannot open PDF") }
                    doc.documentAttributes = [:]
                    doc.write(to: OutputLocation.url(for: u, ext: "pdf", suffix: " clean"))
                }
            },
        ]
        let pdfs = urls.filter { $0.fileKind == .pdf }
        items.insert(WheelItem(id: "merge", title: "Merge", subtitle: pdfs.count > 1 ? "\(pdfs.count) files" : nil, symbol: "square.stack.3d.down.right",
                               disabledReason: pdfs.count > 1 ? nil : "Drag two or more PDFs to merge them.") { urls in
            let merged = PDFDocument()
            for u in urls.filter({ $0.fileKind == .pdf }).sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                guard let d = PDFDocument(url: u) else { continue }
                for i in 0..<d.pageCount { if let p = d.page(at: i) { merged.insert(p, at: merged.pageCount) } }
            }
            let first = urls[0]
            merged.write(to: OutputLocation.url(for: first, ext: "pdf", suffix: " merged"))
        }, at: 0)
        return items
    }

    // MARK: Video

    private static func videoTools(_ urls: [URL]) -> [WheelItem] {
        [
            WheelItem(id: "trim", title: "Trim", symbol: "scissors") { urls in
                for u in urls { try await TrimWindow.run(u) }
            },
            WheelItem(id: "compress", title: "Compress", symbol: "arrow.down.right.and.arrow.up.left") { urls in
                for u in urls {
                    let out = OutputLocation.url(for: u, ext: "mp4", suffix: " compressed")
                    try await Media.export(u, out: out, preset: AVAssetExportPreset1280x720, fileType: .mp4) { JobCenter.progress($0) }
                }
            },
            WheelItem(id: "audio", title: "Extract audio", symbol: "music.note") { urls in
                for u in urls {
                    let out = OutputLocation.url(for: u, ext: "m4a")
                    try await Media.export(u, out: out, preset: AVAssetExportPresetAppleM4A, fileType: .m4a) { JobCenter.progress($0) }
                }
            },
            WheelItem(id: "mute", title: "Mute", symbol: "speaker.slash") { urls in
                for u in urls {
                    let asset = AVURLAsset(url: u)
                    let comp = AVMutableComposition()
                    guard let vt = try await asset.loadTracks(withMediaType: .video).first,
                          let ct = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw ConvertError("No video track") }
                    let dur = try await asset.load(.duration)
                    try ct.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: vt, at: .zero)
                    ct.preferredTransform = try await vt.load(.preferredTransform)
                    guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else { throw ConvertError("Export failed") }
                    let out = OutputLocation.url(for: u, ext: "mp4", suffix: " muted")
                    session.outputURL = out; session.outputFileType = .mp4
                    await session.export()
                    if let e = session.error { throw e }
                }
            },
            WheelItem(id: "frame", title: "Thumbnail", symbol: "photo") { urls in
                for u in urls {
                    let gen = AVAssetImageGenerator(asset: AVURLAsset(url: u))
                    gen.appliesPreferredTrackTransform = true
                    let (img, _) = try await gen.image(at: CMTime(seconds: 1, preferredTimescale: 600))
                    try ImageIO.write(img, to: OutputLocation.url(for: u, ext: "jpg", suffix: " frame"), type: .jpeg, quality: 0.9)
                }
            },
            WheelItem(id: "rotate", title: "Rotate 90°", symbol: "rotate.right") { urls in
                for u in urls {
                    try await Media.rotate(u, out: OutputLocation.url(for: u, ext: "mp4", suffix: " rotated")) { JobCenter.progress($0) }
                }
            },
            WheelItem(id: "strip", title: "Strip metadata", symbol: "eye.slash") { urls in
                for u in urls {
                    try await Media.stripMetadata(u, out: OutputLocation.url(for: u, ext: ExternalTools.shared.ffmpeg == nil ? "mp4" : u.pathExtension, suffix: " clean")) { JobCenter.progress($0) }
                }
            },
        ]
    }

    // MARK: Audio

    private static func audioTools(_ urls: [URL]) -> [WheelItem] {
        [
            WheelItem(id: "trim", title: "Trim", symbol: "scissors") { urls in
                for u in urls { try await TrimWindow.run(u) }
            },
            WheelItem(id: "compress", title: "Compress", subtitle: "AAC 96k", symbol: "arrow.down.right.and.arrow.up.left") { urls in
                for u in urls {
                    let out = OutputLocation.url(for: u, ext: "m4a", suffix: " compressed")
                    try await Media.transcodeAudio(u, out: out, fileType: .m4a, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 96000]) { JobCenter.progress($0) }
                }
            },
            WheelItem(id: "mono", title: "Mono", symbol: "speaker.wave.1") { urls in
                for u in urls {
                    let out = OutputLocation.url(for: u, ext: "m4a", suffix: " mono")
                    try await Media.transcodeAudio(u, out: out, fileType: .m4a, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128000]) { JobCenter.progress($0) }
                }
            },
            WheelItem(id: "normalize", title: "Normalize", symbol: "waveform.badge.plus", disabledReason: ExternalTools.shared.ffmpeg == nil ? "Needs ffmpeg." : nil) { urls in
                for u in urls {
                    let out = OutputLocation.url(for: u, ext: u.pathExtension, suffix: " normalized")
                    try await Media.ffmpeg(u, out: out, extraArgs: ["-af", "loudnorm=I=-16:TP=-1.5:LRA=11"]) { JobCenter.progress($0) }
                }
            },
            WheelItem(id: "strip", title: "Strip metadata", symbol: "eye.slash") { urls in
                for u in urls {
                    try await Media.stripMetadata(u, out: OutputLocation.url(for: u, ext: ExternalTools.shared.ffmpeg == nil ? "m4a" : u.pathExtension, suffix: " clean")) { JobCenter.progress($0) }
                }
            },
        ]
    }
}
