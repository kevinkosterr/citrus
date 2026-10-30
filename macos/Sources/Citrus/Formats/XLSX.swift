import Foundation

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
