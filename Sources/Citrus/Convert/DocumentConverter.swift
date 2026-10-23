import AppKit
import UniformTypeIdentifiers

struct DocumentConverter: Converter {
    var kinds: Set<FileKind> { [.document] }

    static let formats: [Format] = [
        Format(id: "docx", title: "DOCX", ext: "docx", symbol: "doc.text"),
        Format(id: "pdf", title: "PDF", ext: "pdf", symbol: "doc"),
        Format(id: "md", title: "Markdown", ext: "md", symbol: "number"),
        Format(id: "txt", title: "TXT", ext: "txt", symbol: "text.alignleft"),
        Format(id: "rtf", title: "RTF", ext: "rtf", symbol: "doc.richtext"),
        Format(id: "html", title: "HTML", ext: "html", symbol: "chevron.left.forwardslash.chevron.right"),
        Format(id: "epub", title: "EPUB", ext: "epub", symbol: "book"),
        Format(id: "odt", title: "ODT", ext: "odt", symbol: "doc.plaintext"),
        Format(id: "pages", title: "Pages", ext: "pages", symbol: "doc.append"),
    ]

    func targets(for url: URL) -> [Format] {
        let ext = url.pathExtension.lowercased()
        let blocked = OfficeBridge.unavailableReason(for: url)
        return Self.formats.compactMap { f in
            if f.ext == ext || (ext == "markdown" && f.id == "md") || (ext == "htm" && f.id == "html") { return nil }
            var f = f
            if f.id == "pages", !OfficeApp.pages.isInstalled { f.disabledReason = "Saving as Pages needs Pages installed." }
            if ext == "pages", let blocked { f.disabledReason = blocked }
            return f
        }
    }

    func convert(_ url: URL, to format: Format, progress: @escaping Progress) async throws -> [URL] {
        let out = OutputLocation.url(for: url, ext: format.ext)
        if url.pathExtension.lowercased() == "epub", let pandoc = ExternalTools.shared.pandoc, ["docx", "md", "odt"].contains(format.id) {
            // pandoc keeps more structure for these; everything else goes through the native reader.
            try await Shell.run(pandoc.path, [url.path, "-o", out.path])
            progress(1)
            return [out]
        }
        var source = url
        if url.pathExtension.lowercased() == "pages" {
            // Let Pages (or LibreOffice) hand us something AppKit can read.
            if format.id == "pdf" {
                let pdf = try await OfficeBridge.pdf(for: url, progress: progress)
                try FileManager.default.moveItem(at: pdf, to: out)
                progress(1)
                return [out]
            }
            source = try await OfficeBridge.docx(forPages: url)
            progress(0.3)
        }
        if format.id == "pages" {
            let docx = source.pathExtension.lowercased() == "docx" ? source : try Documents.tempDOCX(from: source)
            try await OfficeBridge.saveAsIWork(.pages, docx, out)
            progress(1)
            return [out]
        }
        let attr = try Documents.read(source)
        progress(0.4)
        try Documents.write(attr, to: out, formatID: format.id, title: url.deletingPathExtension().lastPathComponent)
        progress(1)
        return [out]
    }
}

/// Reading and writing rich text in many formats, built on NSAttributedString.
enum Documents {
    /// A DOCX in a temporary folder, as the lingua franca for apps that cannot read our source directly.
    static func tempDOCX(from url: URL) throws -> URL {
        let out = try OutputLocation.tempDir().appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".docx")
        try write(try read(url), to: out, formatID: "docx", title: url.deletingPathExtension().lastPathComponent)
        return out
    }

    static func read(_ url: URL) throws -> NSAttributedString {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "epub":
            return try EPUBReader.read(url)
        case "md", "markdown":
            let text = try String(contentsOf: url, encoding: .utf8)
            return try markdownToAttributed(text)
        case "txt", "textclipping":
            let text: String
            if let t = try? String(contentsOf: url, encoding: .utf8) { text = t } else { text = try String(contentsOf: url, encoding: .isoLatin1) }
            return NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)])
        default:
            var opts: [NSAttributedString.DocumentReadingOptionKey: Any] = [:]
            if ext == "html" || ext == "htm" { opts[.documentType] = NSAttributedString.DocumentType.html }
            if ext == "rtfd" {
                let w = try FileWrapper(url: url)
                guard let a = NSAttributedString(rtfdFileWrapper: w, documentAttributes: nil) else { throw ConvertError("Could not read RTFD") }
                return a
            }
            do {
                return try NSAttributedString(url: url, options: opts, documentAttributes: nil)
            } catch {
                throw ConvertError("Could not read \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    static func write(_ attr: NSAttributedString, to out: URL, formatID: String, title: String) throws {
        switch formatID {
        case "txt":
            try attr.string.write(to: out, atomically: true, encoding: .utf8)
        case "md":
            try attributedToMarkdown(attr).write(to: out, atomically: true, encoding: .utf8)
        case "pdf":
            try PDFWriter.write(attr, to: out)
        case "epub":
            try EPUBWriter.write(attr, title: title, to: out)
        default:
            let type: NSAttributedString.DocumentType
            switch formatID {
            case "docx": type = .officeOpenXML
            case "doc": type = .docFormat
            case "rtf": type = .rtf
            case "html": type = .html
            case "odt": type = .openDocument
            default: throw ConvertError("Unknown document format \(formatID)")
            }
            let range = NSRange(location: 0, length: attr.length)
            var attrs: [NSAttributedString.DocumentAttributeKey: Any] = [.documentType: type, .title: title]
            if type == .html { attrs[.characterEncoding] = String.Encoding.utf8.rawValue }
            let data = try attr.data(from: range, documentAttributes: attrs)
            try data.write(to: out)
        }
    }

    // MARK: Markdown

    static func markdownToAttributed(_ md: String) throws -> NSAttributedString {
        var opts = AttributedString.MarkdownParsingOptions()
        opts.interpretedSyntax = .full
        opts.failurePolicy = .returnPartiallyParsedIfPossible
        let parsed = try AttributedString(markdown: md, options: opts)
        let result = NSMutableAttributedString()
        let body = NSFont.systemFont(ofSize: 12)
        var lastBlockID: Int? = nil
        for run in parsed.runs {
            let text = String(parsed[run.range].characters)
            var font = body
            var attrs: [NSAttributedString.Key: Any] = [:]
            var prefix = ""
            if let intent = run.presentationIntent {
                let blockID = intent.components.first?.identity
                let newBlock = blockID != lastBlockID
                for comp in intent.components {
                    switch comp.kind {
                    case .header(let level):
                        font = NSFont.boldSystemFont(ofSize: [28, 22, 18, 16, 14, 13][min(5, max(0, level - 1))])
                    case .codeBlock:
                        font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
                    case .listItem(let ordinal):
                        if newBlock { prefix = "\(ordinal). " }
                    case .unorderedList:
                        if newBlock, prefix.hasSuffix(". ") { prefix = "• " }
                    case .blockQuote:
                        attrs[.foregroundColor] = NSColor.secondaryLabelColor
                    default: break
                    }
                }
                if newBlock, result.length > 0 { result.append(NSAttributedString(string: "\n", attributes: [.font: body])) }
                lastBlockID = blockID
            }
            if let inline = run.inlinePresentationIntent {
                var traits: NSFontDescriptor.SymbolicTraits = []
                if inline.contains(.stronglyEmphasized) { traits.insert(.bold) }
                if inline.contains(.emphasized) { traits.insert(.italic) }
                if inline.contains(.code) { font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular) }
                if !traits.isEmpty, let d = font.fontDescriptor.withSymbolicTraits(traits) as NSFontDescriptor?, let f = NSFont(descriptor: d, size: font.pointSize) { font = f }
                if inline.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            if let link = run.link { attrs[.link] = link }
            attrs[.font] = font
            result.append(NSAttributedString(string: prefix + text, attributes: attrs))
        }
        return result
    }

    static func attributedToMarkdown(_ attr: NSAttributedString) -> String {
        var out = ""
        let s = attr.string as NSString
        s.enumerateSubstrings(in: NSRange(location: 0, length: s.length), options: .byParagraphs) { para, range, _, _ in
            guard let para else { return }
            if para.trimmingCharacters(in: .whitespaces).isEmpty { out += "\n"; return }
            var line = ""
            var headingSize: CGFloat = 0
            attr.enumerateAttributes(in: range, options: []) { attrs, r, _ in
                var t = s.substring(with: r)
                if let f = attrs[.font] as? NSFont {
                    let traits = f.fontDescriptor.symbolicTraits
                    if f.pointSize >= 15, traits.contains(.bold) { headingSize = max(headingSize, f.pointSize) }
                    else if !t.trimmingCharacters(in: .whitespaces).isEmpty {
                        if traits.contains(.bold) && traits.contains(.italic) { t = "***\(t)***" }
                        else if traits.contains(.bold) { t = "**\(t)**" }
                        else if traits.contains(.italic) { t = "*\(t)*" }
                        else if traits.contains(.monoSpace) { t = "`\(t)`" }
                    }
                }
                if let link = attrs[.link] { t = "[\(t)](\(link))" }
                line += t
            }
            if headingSize >= 26 { out += "# \(line)\n\n" }
            else if headingSize >= 20 { out += "## \(line)\n\n" }
            else if headingSize > 0 { out += "### \(line)\n\n" }
            else { out += line + "\n\n" }
        }
        return out.replacingOccurrences(of: "\n\n\n", with: "\n\n")
    }
}

/// Paginates rich text onto US Letter pages.
enum PDFWriter {
    static func write(_ attr: NSAttributedString, to url: URL) throws {
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let inset: CGFloat = 54
        let textRect = page.insetBy(dx: inset, dy: inset)
        let storage = NSTextStorage(attributedString: attr)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        guard let consumer = CGDataConsumer(url: url as CFURL), let ctx = CGContext(consumer: consumer, mediaBox: nil, nil) else { throw ConvertError("Cannot create PDF") }
        var glyphIndex = 0
        var containers: [NSTextContainer] = []
        repeat {
            let tc = NSTextContainer(size: textRect.size)
            layout.addTextContainer(tc)
            containers.append(tc)
            glyphIndex = NSMaxRange(layout.glyphRange(for: tc))
        } while glyphIndex < layout.numberOfGlyphs && containers.count < 2000
        for tc in containers {
            var box = page
            ctx.beginPage(mediaBox: &box)
            let ns = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ns
            // Flip so text draws top-down.
            ctx.translateBy(x: 0, y: page.height)
            ctx.scaleBy(x: 1, y: -1)
            let range = layout.glyphRange(for: tc)
            layout.drawBackground(forGlyphRange: range, at: textRect.origin)
            layout.drawGlyphs(forGlyphRange: range, at: textRect.origin)
            NSGraphicsContext.restoreGraphicsState()
            ctx.endPage()
        }
        ctx.closePDF()
    }
}

/// Produces a minimal, valid EPUB 3 from rich text.
enum EPUBWriter {
    static func write(_ attr: NSAttributedString, title: String, to url: URL) throws {
        let tmp = try OutputLocation.tempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        try fm.createDirectory(at: tmp.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tmp.appendingPathComponent("OEBPS"), withIntermediateDirectories: true)
        try "application/epub+zip".write(to: tmp.appendingPathComponent("mimetype"), atomically: true, encoding: .utf8)
        let container = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """
        try container.write(to: tmp.appendingPathComponent("META-INF/container.xml"), atomically: true, encoding: .utf8)
        let htmlData = try attr.data(from: NSRange(location: 0, length: attr.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue, .excludedElements: ["font", "span"]])
        var html = String(decoding: htmlData, as: UTF8.self)
        // Make it XHTML-ish: self-close <br> and <meta>, drop doctype.
        html = html.replacingOccurrences(of: "<br>", with: "<br/>")
        html = html.replacingOccurrences(of: #"<meta[^>]*>"#, with: "", options: .regularExpression)
        html = html.replacingOccurrences(of: #"<!DOCTYPE[^>]*>"#, with: "", options: .regularExpression)
        html = html.replacingOccurrences(of: #"<\?xml[^>]*\?>"#, with: "", options: .regularExpression)
        html = html.replacingOccurrences(of: "<html>", with: "<html xmlns=\"http://www.w3.org/1999/xhtml\">")
        html = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" + html.trimmingCharacters(in: .whitespacesAndNewlines)
        try html.write(to: tmp.appendingPathComponent("OEBPS/chapter1.xhtml"), atomically: true, encoding: .utf8)
        let safeTitle = title.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="id">urn:uuid:\(UUID().uuidString)</dc:identifier>
            <dc:title>\(safeTitle)</dc:title>
            <dc:language>en</dc:language>
            <meta property="dcterms:modified">\(ISO8601DateFormatter().string(from: Date()))</meta>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="c1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="c1"/></spine>
        </package>
        """
        try opf.write(to: tmp.appendingPathComponent("OEBPS/content.opf"), atomically: true, encoding: .utf8)
        let nav = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>\(safeTitle)</title></head>
        <body><nav epub:type="toc"><ol><li><a href="chapter1.xhtml">\(safeTitle)</a></li></ol></nav></body></html>
        """
        try nav.write(to: tmp.appendingPathComponent("OEBPS/nav.xhtml"), atomically: true, encoding: .utf8)
        // mimetype must be first and stored uncompressed.
        try Zip.create(at: url, fromDirectory: tmp, storedFirst: "mimetype")
    }
}

enum Zip {
    /// Synchronous zip using /usr/bin/zip, run from inside `dir` so paths are relative.
    static func create(at out: URL, fromDirectory dir: URL, storedFirst: String? = nil) throws {
        try? FileManager.default.removeItem(at: out)
        func zip(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            p.currentDirectoryURL = dir
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            if p.terminationStatus != 0 { throw ConvertError("zip failed (\(p.terminationStatus))") }
        }
        if let first = storedFirst {
            try zip(["-X", "-0", out.path, first])
            try zip(["-X", "-r", out.path, ".", "-x", first])
        } else {
            try zip(["-X", "-r", out.path, "."])
        }
    }
}
