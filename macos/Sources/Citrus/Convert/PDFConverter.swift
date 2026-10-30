import AppKit
import PDFKit
import UniformTypeIdentifiers

struct PDFConverter: Converter {
    var kinds: Set<FileKind> { [.pdf] }

    static let formats: [Format] = [
        Format(id: "docx", title: "DOCX", ext: "docx", symbol: "doc.text"),
        Format(id: "pages", title: "Pages", ext: "pages", symbol: "doc.append"),
        Format(id: "pptx", title: "PPTX", ext: "pptx", symbol: "rectangle.on.rectangle", subtitle: "page per slide"),
        Format(id: "xlsx", title: "XLSX", ext: "xlsx", symbol: "tablecells", subtitle: "text rows"),
        Format(id: "jpg", title: "JPG", ext: "jpg", symbol: "photo", subtitle: "300 DPI"),
        Format(id: "png", title: "PNG", ext: "png", symbol: "photo.on.rectangle", subtitle: "300 DPI"),
        Format(id: "txt", title: "TXT", ext: "txt", symbol: "text.alignleft"),
        Format(id: "md", title: "Markdown", ext: "md", symbol: "number"),
        Format(id: "rtf", title: "RTF", ext: "rtf", symbol: "doc.richtext"),
        Format(id: "html", title: "HTML", ext: "html", symbol: "chevron.left.forwardslash.chevron.right"),
        Format(id: "epub", title: "EPUB", ext: "epub", symbol: "book"),
    ]

    func targets(for url: URL) -> [Format] {
        Self.formats.map { f in
            var f = f
            if f.id == "pages", !OfficeApp.pages.isInstalled { f.disabledReason = "Saving as Pages needs Pages installed." }
            return f
        }
    }

    func convert(_ url: URL, to format: Format, progress: @escaping Progress) async throws -> [URL] {
        guard let doc = PDFDocument(url: url) else { throw ConvertError("Could not open PDF") }
        if doc.isLocked { throw ConvertError("PDF is password protected") }
        switch format.id {
        case "jpg", "png":
            return try PDFTools.rasterise(doc, source: url, ext: format.ext, dpi: 300, progress: progress)
        case "pages":
            let out = OutputLocation.url(for: url, ext: "pages")
            let docx = try OutputLocation.tempDir().appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".docx")
            try Documents.write(attributed(doc, progress: progress), to: docx, formatID: "docx", title: url.deletingPathExtension().lastPathComponent)
            try await OfficeBridge.saveAsIWork(.pages, docx, out)
            return [out]
        case "pptx":
            let out = OutputLocation.url(for: url, ext: "pptx")
            var images: [CGImage] = []
            for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i) else { continue }
                images.append(try PDFTools.render(page, dpi: 150))
                progress(Double(i + 1) / Double(doc.pageCount) * 0.7)
            }
            let size = doc.page(at: 0)?.bounds(for: .mediaBox).size ?? CGSize(width: 720, height: 540)
            try PPTXWriter.write(slides: images, pageSize: size, to: out) { progress(0.7 + $0 * 0.3) }
            return [out]
        case "xlsx":
            let out = OutputLocation.url(for: url, ext: "xlsx")
            try XLSX.write(PDFTools.rows(of: doc, progress: progress), to: out)
            return [out]
        case "txt":
            let out = OutputLocation.url(for: url, ext: "txt")
            try text(of: doc, progress: progress).write(to: out, atomically: true, encoding: .utf8)
            return [out]
        case "md":
            let out = OutputLocation.url(for: url, ext: "md")
            var md = "# \(url.deletingPathExtension().lastPathComponent)\n\n"
            for i in 0..<doc.pageCount {
                md += "## Page \(i + 1)\n\n" + (doc.page(at: i)?.string ?? "") + "\n\n"
                progress(Double(i) / Double(doc.pageCount))
            }
            try md.write(to: out, atomically: true, encoding: .utf8)
            return [out]
        default:
            let attr = attributed(doc, progress: progress)
            let out = OutputLocation.url(for: url, ext: format.ext)
            try Documents.write(attr, to: out, formatID: format.id, title: url.deletingPathExtension().lastPathComponent)
            return [out]
        }
    }

    private func text(of doc: PDFDocument, progress: Progress) -> String {
        var s = ""
        for i in 0..<doc.pageCount {
            s += (doc.page(at: i)?.string ?? "") + "\n\n"
            progress(Double(i) / Double(doc.pageCount))
        }
        return s
    }

    private func attributed(_ doc: PDFDocument, progress: Progress) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for i in 0..<doc.pageCount {
            if let a = doc.page(at: i)?.attributedString {
                result.append(a)
            } else if let s = doc.page(at: i)?.string {
                result.append(NSAttributedString(string: s))
            }
            if i < doc.pageCount - 1 { result.append(NSAttributedString(string: "\n\u{0C}\n")) }
            progress(Double(i) / Double(doc.pageCount))
        }
        return result
    }
}

enum PDFTools {
    /// Turns the text of every page into spreadsheet rows: one row per line, cells split on
    /// tabs or runs of two or more spaces. Good enough for simple tabular reports.
    static func rows(of doc: PDFDocument, progress: Progress) -> Table.Rows {
        var rows: Table.Rows = []
        for i in 0..<doc.pageCount {
            for line in (doc.page(at: i)?.string ?? "").components(separatedBy: .newlines) {
                let cells = Self.cells(from: line)
                if !cells.isEmpty { rows.append(cells) }
            }
            progress(Double(i + 1) / Double(doc.pageCount))
        }
        return rows
    }

    /// One text line → cells, split on tabs or runs of two or more spaces. Blank lines give no cells.
    static func cells(from line: String) -> [String] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        return trimmed.components(separatedBy: "\t").flatMap { $0.components(separatedBy: "  ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func rasterise(_ doc: PDFDocument, source: URL, ext: String, dpi: CGFloat, progress: Progress) throws -> [URL] {
        let type: UTType = ext == "jpg" ? .jpeg : .png
        let multi = doc.pageCount > 1
        let dir = multi ? OutputLocation.uniqueFolder(for: source, suffix: " pages") : source.deletingLastPathComponent()
        var outs: [URL] = []
        let base = source.deletingPathExtension().lastPathComponent
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let img = try render(page, dpi: dpi)
            let out = multi ? dir.appendingPathComponent(String(format: "%@-%03d.%@", base, i + 1, ext)) : OutputLocation.url(for: source, ext: ext)
            try ImageIO.write(img, to: out, type: type, quality: Preferences.shared.imageQuality)
            outs.append(out)
            progress(Double(i + 1) / Double(doc.pageCount))
        }
        return multi ? [dir] : outs
    }

    static func render(_ page: PDFPage, dpi: CGFloat) throws -> CGImage {
        let bounds = page.bounds(for: .mediaBox)
        let scale = dpi / 72
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        return try ImageIO.transform(CGImage.placeholder, size: size) { ctx, rect in
            ctx.setFillColor(.white)
            ctx.fill(rect)
            ctx.scaleBy(x: scale, y: scale)
            page.draw(with: .mediaBox, to: ctx)
        }
    }
}

extension CGImage {
    /// 1×1 stand-in used when a transform only needs a canvas size.
    static let placeholder: CGImage = {
        let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }()
}
