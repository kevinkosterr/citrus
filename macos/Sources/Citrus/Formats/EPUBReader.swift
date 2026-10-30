import AppKit
import Foundation

/// Reads an EPUB (2 or 3) into rich text without any helper tool: unpacks the container,
/// follows the OPF spine and lets AppKit's HTML importer render each chapter.
enum EPUBReader {
    static func read(_ url: URL) throws -> NSAttributedString {
        let tmp = try OutputLocation.tempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", url.path, tmp.path]
        unzip.standardError = FileHandle.nullDevice
        try unzip.run(); unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { throw ConvertError("Could not unpack EPUB") }

        // META-INF/container.xml → the OPF package file.
        let containerURL = tmp.appendingPathComponent("META-INF/container.xml")
        var opfPath = "content.opf"
        if let d = try? Data(contentsOf: containerURL), let p = AttributeScanner.first(in: d, element: "rootfile", attribute: "full-path") {
            opfPath = p
        } else if let found = find(ext: "opf", in: tmp) {
            opfPath = found.path.replacingOccurrences(of: tmp.path + "/", with: "")
        }
        let opfURL = tmp.appendingPathComponent(opfPath)
        guard let opfData = try? Data(contentsOf: opfURL) else { throw ConvertError("EPUB has no package file") }
        let package = OPFParser.parse(opfData)
        let base = opfURL.deletingLastPathComponent()

        let chapters: [URL] = package.spine.compactMap { id in
            guard let href = package.manifest[id], let decoded = href.removingPercentEncoding else { return nil }
            return base.appendingPathComponent(decoded)
        }
        guard !chapters.isEmpty else { throw ConvertError("EPUB has no readable chapters") }

        let result = NSMutableAttributedString()
        for (i, chapter) in chapters.enumerated() {
            guard let data = try? Data(contentsOf: chapter) else { continue }
            let opts: [NSAttributedString.DocumentReadingOptionKey: Any] = [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue,
                .baseURL: chapter.deletingLastPathComponent(),
            ]
            guard let a = try? NSAttributedString(data: data, options: opts, documentAttributes: nil) else { continue }
            if i > 0, result.length > 0 { result.append(NSAttributedString(string: "\n\u{0C}\n")) }
            result.append(a)
        }
        guard result.length > 0 else { throw ConvertError("EPUB chapters could not be rendered") }
        return result
    }

    private static func find(ext: String, in dir: URL) -> URL? {
        let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)
        while let u = e?.nextObject() as? URL { if u.pathExtension.lowercased() == ext { return u } }
        return nil
    }
}

/// Pulls one attribute value off the first matching element.
final class AttributeScanner: NSObject, XMLParserDelegate {
    private let element: String, attribute: String
    private var value: String?
    private init(element: String, attribute: String) { self.element = element; self.attribute = attribute }
    static func first(in data: Data, element: String, attribute: String) -> String? {
        let s = AttributeScanner(element: element, attribute: attribute)
        let p = XMLParser(data: data); p.delegate = s; p.parse()
        return s.value
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        let local = name.split(separator: ":").last.map(String.init) ?? name
        if value == nil, local == element, let v = attributes[attribute] { value = v; parser.abortParsing() }
    }
}

final class OPFParser: NSObject, XMLParserDelegate {
    struct Package { var manifest: [String: String] = [:]; var spine: [String] = [] }
    private var package = Package()
    static func parse(_ data: Data) -> Package {
        let p = OPFParser(); let x = XMLParser(data: data); x.delegate = p; x.parse(); return p.package
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        let local = name.split(separator: ":").last.map(String.init) ?? name
        switch local {
        case "item":
            if let id = a["id"], let href = a["href"], (a["media-type"] ?? "").contains("html") { package.manifest[id] = href }
        case "itemref":
            if let id = a["idref"], a["linear"]?.lowercased() != "no" { package.spine.append(id) }
        default: break
        }
    }
}
