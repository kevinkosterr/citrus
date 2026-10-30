import AppKit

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
