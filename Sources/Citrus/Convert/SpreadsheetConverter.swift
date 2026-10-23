import AppKit

struct SpreadsheetConverter: Converter {
    var kinds: Set<FileKind> { [.spreadsheet] }

    static let formats: [Format] = [
        Format(id: "xlsx", title: "XLSX", ext: "xlsx", symbol: "tablecells"),
        Format(id: "csv", title: "CSV", ext: "csv", symbol: "list.bullet.rectangle"),
        Format(id: "tsv", title: "TSV", ext: "tsv", symbol: "list.bullet.indent"),
        Format(id: "md", title: "Markdown", ext: "md", symbol: "number", subtitle: "table"),
        Format(id: "html", title: "HTML", ext: "html", symbol: "chevron.left.forwardslash.chevron.right"),
        Format(id: "json", title: "JSON", ext: "json", symbol: "curlybraces"),
        Format(id: "pdf", title: "PDF", ext: "pdf", symbol: "doc"),
        Format(id: "numbers", title: "Numbers", ext: "numbers", symbol: "tablecells.badge.ellipsis"),
    ]

    func targets(for url: URL) -> [Format] {
        let ext = url.pathExtension.lowercased()
        let blocked = ["xls", "ods", "numbers"].contains(ext) ? OfficeBridge.unavailableReason(for: url) : nil
        return Self.formats.compactMap { f in
            if f.ext == ext { return nil }
            var f = f
            if f.id == "numbers", !OfficeApp.numbers.isInstalled { f.disabledReason = "Saving as Numbers needs Numbers installed." }
            if let blocked { f.disabledReason = blocked }
            return f
        }
    }

    func convert(_ url: URL, to format: Format, progress: @escaping Progress) async throws -> [URL] {
        var source = url
        if ["xls", "ods", "numbers"].contains(url.pathExtension.lowercased()) {
            source = try await OfficeBridge.xlsx(for: url)
            progress(0.3)
        }
        let out = OutputLocation.url(for: url, ext: format.ext)
        if format.id == "numbers" {
            let xlsx = source.pathExtension.lowercased() == "xlsx" ? source : try { () throws -> URL in
                let t = try OutputLocation.tempDir().appendingPathComponent("sheet.xlsx")
                try XLSX.write(try Table.read(source), to: t)
                return t
            }()
            try await OfficeBridge.saveAsIWork(.numbers, xlsx, out)
            progress(1)
            return [out]
        }
        let rows = try Table.read(source)
        progress(0.5)
        switch format.id {
        case "csv": try Table.delimited(rows, sep: ",").write(to: out, atomically: true, encoding: .utf8)
        case "tsv": try Table.delimited(rows, sep: "\t").write(to: out, atomically: true, encoding: .utf8)
        case "md": try Table.markdown(rows).write(to: out, atomically: true, encoding: .utf8)
        case "html": try Table.html(rows).write(to: out, atomically: true, encoding: .utf8)
        case "json": try Table.json(rows).write(to: out)
        case "xlsx": try XLSX.write(rows, to: out)
        case "pdf":
            let data = Data(Table.html(rows).utf8)
            let opts: [NSAttributedString.DocumentReadingOptionKey: Any] = [.documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue]
            guard let attr = try? NSAttributedString(data: data, options: opts, documentAttributes: nil) else { throw ConvertError("Could not lay out the table") }
            try PDFWriter.write(attr, to: out)
        default: throw ConvertError("Unknown format")
        }
        progress(1)
        return [out]
    }
}

enum Table {
    typealias Rows = [[String]]

    static func read(_ url: URL) throws -> Rows {
        switch url.pathExtension.lowercased() {
        case "xlsx": return try XLSX.read(url)
        case "tsv": return parseDelimited(try String(contentsOf: url, encoding: .utf8), sep: "\t")
        default:
            let text: String
            if let t = try? String(contentsOf: url, encoding: .utf8) { text = t } else { text = try String(contentsOf: url, encoding: .isoLatin1) }
            let sep: Character = text.filter { $0 == ";" }.count > text.filter { $0 == "," }.count ? ";" : ","
            return parseDelimited(text, sep: sep)
        }
    }

    /// RFC 4180-ish parser handling quotes and embedded newlines.
    static func parseDelimited(_ text: String, sep: Character) -> Rows {
        var rows: Rows = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        var it = text.makeIterator()
        var pending: Character? = nil
        func next() -> Character? { if let p = pending { pending = nil; return p }; return it.next() }
        while let c = next() {
            if inQuotes {
                if c == "\"" {
                    if let n = next() { if n == "\"" { field.append("\"") } else { inQuotes = false; pending = n } } else { inQuotes = false }
                } else { field.append(c) }
            } else if c == "\"" { inQuotes = true }
            else if c == sep { row.append(field); field = "" }
            else if c == "\n" || c == "\r" || c == "\r\n" {   // Swift reads CRLF as a single Character
                if c == "\r", let n = next(), n != "\n" { pending = n }
                row.append(field); field = ""; rows.append(row); row = []
            } else { field.append(c) }
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }

    static func delimited(_ rows: Rows, sep: String) -> String {
        rows.map { r in
            r.map { f in
                f.contains(sep) || f.contains("\"") || f.contains("\n") ? "\"" + f.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : f
            }.joined(separator: sep)
        }.joined(separator: "\n") + "\n"
    }

    static func markdown(_ rows: Rows) -> String {
        guard let head = rows.first else { return "" }
        let w = rows.map(\.count).max() ?? 0
        func line(_ r: [String]) -> String { "| " + (0..<w).map { i in (i < r.count ? r[i] : "").replacingOccurrences(of: "|", with: "\\|") }.joined(separator: " | ") + " |" }
        var s = line(head) + "\n|" + String(repeating: " --- |", count: w) + "\n"
        for r in rows.dropFirst() { s += line(r) + "\n" }
        return s
    }

    static func html(_ rows: Rows) -> String {
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") }
        var s = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><style>table{border-collapse:collapse;font-family:system-ui}td,th{border:1px solid #ccc;padding:4px 8px}</style></head><body><table>\n"
        for (i, r) in rows.enumerated() {
            let tag = i == 0 ? "th" : "td"
            s += "<tr>" + r.map { "<\(tag)>\(esc($0))</\(tag)>" }.joined() + "</tr>\n"
        }
        return s + "</table></body></html>\n"
    }

    static func json(_ rows: Rows) throws -> Data {
        guard let head = rows.first else { return Data("[]".utf8) }
        let objs: [[String: String]] = rows.dropFirst().map { r in
            var o: [String: String] = [:]
            for (i, k) in head.enumerated() { o[k.isEmpty ? "column\(i + 1)" : k] = i < r.count ? r[i] : "" }
            return o
        }
        return try JSONSerialization.data(withJSONObject: objs, options: [.prettyPrinted, .sortedKeys])
    }
}

/// Just enough of Office Open XML to round-trip plain cell values.
enum XLSX {
    static func read(_ url: URL) throws -> Table.Rows {
        let tmp = try OutputLocation.tempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", url.path, tmp.path]
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ConvertError("Could not unpack XLSX") }
        var shared: [String] = []
        if let d = try? Data(contentsOf: tmp.appendingPathComponent("xl/sharedStrings.xml")) {
            shared = SharedStringsParser.parse(d)
        }
        let sheets = (try? FileManager.default.contentsOfDirectory(at: tmp.appendingPathComponent("xl/worksheets"), includingPropertiesForKeys: nil)) ?? []
        guard let sheet = sheets.filter({ $0.pathExtension == "xml" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).first,
              let d = try? Data(contentsOf: sheet) else { throw ConvertError("XLSX has no worksheet") }
        return SheetParser.parse(d, shared: shared)
    }

    static func write(_ rows: Table.Rows, to out: URL) throws {
        let tmp = try OutputLocation.tempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default
        for d in ["_rels", "xl/worksheets", "xl/_rels"] { try fm.createDirectory(at: tmp.appendingPathComponent(d), withIntermediateDirectories: true) }
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;") }
        func col(_ i: Int) -> String { var n = i + 1, s = ""; while n > 0 { let r = (n - 1) % 26; s = String(UnicodeScalar(65 + r)!) + s; n = (n - 1) / 26 }; return s }
        var sheet = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>"
        for (ri, r) in rows.enumerated() {
            sheet += "<row r=\"\(ri + 1)\">"
            for (ci, v) in r.enumerated() where !v.isEmpty {
                let ref = "\(col(ci))\(ri + 1)"
                if Double(v) != nil, !v.hasPrefix("0") || v == "0" || v.hasPrefix("0.") {
                    sheet += "<c r=\"\(ref)\"><v>\(v)</v></c>"
                } else {
                    sheet += "<c r=\"\(ref)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(esc(v))</t></is></c>"
                }
            }
            sheet += "</row>"
        }
        sheet += "</sheetData></worksheet>"
        try sheet.write(to: tmp.appendingPathComponent("xl/worksheets/sheet1.xml"), atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>
        """.write(to: tmp.appendingPathComponent("[Content_Types].xml"), atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>
        """.write(to: tmp.appendingPathComponent("_rels/.rels"), atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>
        """.write(to: tmp.appendingPathComponent("xl/workbook.xml"), atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>
        """.write(to: tmp.appendingPathComponent("xl/_rels/workbook.xml.rels"), atomically: true, encoding: .utf8)
        try Zip.create(at: out, fromDirectory: tmp)
    }
}

final class SharedStringsParser: NSObject, XMLParserDelegate {
    private var strings: [String] = []
    private var current = ""
    private var inT = false
    private var inSI = false
    static func parse(_ d: Data) -> [String] {
        let p = SharedStringsParser(); let x = XMLParser(data: d); x.delegate = p; x.parse(); return p.strings
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        if name == "si" { inSI = true; current = "" }
        if name == "t" { inT = true }
    }
    func parser(_ parser: XMLParser, foundCharacters s: String) { if inT { current += s } }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "t" { inT = false }
        if name == "si" { strings.append(current); inSI = false }
    }
}

final class SheetParser: NSObject, XMLParserDelegate {
    private var rows: Table.Rows = []
    private var row: [String] = []
    private var shared: [String]
    private var cellType = ""
    private var cellCol = 0
    private var value = ""
    private var inV = false
    private var inT = false
    init(shared: [String]) { self.shared = shared }
    static func parse(_ d: Data, shared: [String]) -> Table.Rows {
        let p = SheetParser(shared: shared); let x = XMLParser(data: d); x.delegate = p; x.parse(); return p.rows
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        switch name {
        case "row": row = []
        case "c":
            cellType = a["t"] ?? ""; value = ""
            let letters = (a["r"] ?? "").prefix { $0.isLetter }
            // The reference is optional in the spec; without one the cell follows the previous cell.
            cellCol = letters.isEmpty ? row.count : letters.reduce(0) { $0 * 26 + Int($1.asciiValue! - 64) } - 1
        case "v": inV = true
        case "t": inT = true
        default: break
        }
    }
    func parser(_ parser: XMLParser, foundCharacters s: String) { if inV || inT { value += s } }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "v": inV = false
        case "t": inT = false
        case "c":
            var v = value
            if cellType == "s", let i = Int(value), i < shared.count { v = shared[i] }
            if cellCol >= 0 { while row.count <= cellCol { row.append("") }; row[cellCol] = v }
        case "row": rows.append(row)
        default: break
        }
    }
}
