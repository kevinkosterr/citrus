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
