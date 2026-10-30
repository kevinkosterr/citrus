import AppKit
import Foundation

/// Apps that can open proprietary office files for us. Each one is optional; Citrus only offers
/// a route when the app is installed and never touches the originals.
enum OfficeApp: String, CaseIterable {
    case pages = "com.apple.iWork.Pages"
    case numbers = "com.apple.iWork.Numbers"
    case keynote = "com.apple.iWork.Keynote"
    case powerpoint = "com.microsoft.Powerpoint"
    case excel = "com.microsoft.Excel"

    var name: String {
        switch self {
        case .pages: return "Pages"
        case .numbers: return "Numbers"
        case .keynote: return "Keynote"
        case .powerpoint: return "Microsoft PowerPoint"
        case .excel: return "Microsoft Excel"
        }
    }

    var isInstalled: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: rawValue) != nil }
}

/// Drives Pages, Numbers, Keynote, PowerPoint, Excel or LibreOffice through Apple events /
/// the command line to get a file into a format Citrus can handle natively.
enum OfficeBridge {
    // MARK: Routes

    /// A temporary PDF of a Pages, Numbers, Keynote, PowerPoint or ODF document.
    static func pdf(for url: URL, progress: Progress) async throws -> URL {
        let out = try OutputLocation.tempDir().appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".pdf")
        switch url.pathExtension.lowercased() {
        case "pages": try await iWorkOrLibre(.pages, url, out, format: "PDF", libre: "pdf")
        case "numbers": try await iWorkOrLibre(.numbers, url, out, format: "PDF", libre: "pdf")
        case "key": try await iWorkOrLibre(.keynote, url, out, format: "PDF", libre: "pdf")
        case "pptx", "ppt", "odp":
            if OfficeApp.powerpoint.isInstalled { try await powerPointToPDF(url, out) }
            else if OfficeApp.keynote.isInstalled { try await iWorkExport(.keynote, url, out, format: "PDF") }
            else if let s = ExternalTools.shared.soffice { try await libre(s, url, out, "pdf") }
            else if url.pathExtension.lowercased() == "pptx" {
                try FileManager.default.moveItem(at: try PPTXRenderer.pdf(for: url) { progress($0 * 0.6) }, to: out)
            }
            else { throw ConvertError(noRoute(for: url)) }
        default:
            guard let s = ExternalTools.shared.soffice else { throw ConvertError(noRoute(for: url)) }
            try await libre(s, url, out, "pdf")
        }
        progress(0.6)
        return out
    }

    /// A temporary DOCX of a Pages document.
    static func docx(forPages url: URL) async throws -> URL {
        let out = try OutputLocation.tempDir().appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".docx")
        try await iWorkOrLibre(.pages, url, out, format: "Microsoft Word", libre: "docx")
        return out
    }

    /// A temporary XLSX of a Numbers, XLS or ODS spreadsheet.
    static func xlsx(for url: URL) async throws -> URL {
        let out = try OutputLocation.tempDir().appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".xlsx")
        let ext = url.pathExtension.lowercased()
        if ext == "numbers" {
            try await iWorkOrLibre(.numbers, url, out, format: "Microsoft Excel", libre: "xlsx")
        } else if OfficeApp.excel.isInstalled {
            try await excelToXLSX(url, out)
        } else if ext == "xls", OfficeApp.numbers.isInstalled {
            try await iWorkExport(.numbers, url, out, format: "Microsoft Excel")
        } else if let s = ExternalTools.shared.soffice {
            try await libre(s, url, out, "xlsx")
        } else { throw ConvertError(noRoute(for: url)) }
        return out
    }

    /// A temporary PPTX of a Keynote or PowerPoint 97 deck.
    static func pptx(for url: URL) async throws -> URL {
        let out = try OutputLocation.tempDir().appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".pptx")
        let ext = url.pathExtension.lowercased()
        if ext == "key" {
            try await iWorkOrLibre(.keynote, url, out, format: "Microsoft PowerPoint", libre: "pptx")
        } else if OfficeApp.powerpoint.isInstalled {
            try await powerPoint(url, out, format: "save as presentation")
        } else if OfficeApp.keynote.isInstalled {
            try await iWorkExport(.keynote, url, out, format: "Microsoft PowerPoint")
        } else if let s = ExternalTools.shared.soffice {
            try await libre(s, url, out, "pptx")
        } else { throw ConvertError(noRoute(for: url)) }
        return out
    }

    /// Saves a DOCX / XLSX / PPTX as a native iWork document (.pages / .numbers / .key).
    static func saveAsIWork(_ app: OfficeApp, _ input: URL, _ output: URL) async throws {
        guard app.isInstalled else { throw ConvertError("Needs \(app.name).") }
        try await osascript("""
        on run argv
            tell application "\(app.name)"
                set d to open (POSIX file (item 1 of argv))
                save d in (POSIX file (item 2 of argv))
                close d saving no
            end tell
        end run
        """, [input.path, output.path])
    }

    /// nil when some installed app or helper can read this file; otherwise what to install.
    static func unavailableReason(for url: URL) -> String? {
        let ext = url.pathExtension.lowercased()
        let libre = ExternalTools.shared.soffice != nil
        switch ext {
        case "pages": return OfficeApp.pages.isInstalled || libre ? nil : "Pages documents need Pages or LibreOffice installed."
        case "numbers": return OfficeApp.numbers.isInstalled || libre ? nil : "Numbers spreadsheets need Numbers or LibreOffice installed."
        case "key": return OfficeApp.keynote.isInstalled || libre ? nil : "Keynote decks need Keynote or LibreOffice installed."
        case "ppt", "odp": return OfficeApp.powerpoint.isInstalled || OfficeApp.keynote.isInstalled || libre ? nil : "\(ext.uppercased()) decks need PowerPoint, Keynote or LibreOffice installed."
        case "pptx": return nil   // Citrus has its own renderer as a last resort
        case "xls": return OfficeApp.excel.isInstalled || OfficeApp.numbers.isInstalled || libre ? nil : "XLS needs Excel, Numbers or LibreOffice installed."
        case "ods": return OfficeApp.excel.isInstalled || libre ? nil : "ODS needs Excel or LibreOffice installed."
        default: return libre ? nil : "\(ext.uppercased()) files need LibreOffice installed."
        }
    }

    private static func noRoute(for url: URL) -> String { unavailableReason(for: url) ?? "No app can open \(url.lastPathComponent)." }

    // MARK: Drivers

    private static func iWorkOrLibre(_ app: OfficeApp, _ input: URL, _ output: URL, format: String, libre ext: String) async throws {
        if app.isInstalled { try await iWorkExport(app, input, output, format: format) }
        else if let s = ExternalTools.shared.soffice { try await libre(s, input, output, ext) }
        else { throw ConvertError(noRoute(for: input)) }
    }

    /// `format` is one of the app's export constants: PDF, Microsoft Word, Microsoft Excel, Microsoft PowerPoint, EPUB, CSV…
    static func iWorkExport(_ app: OfficeApp, _ input: URL, _ output: URL, format: String) async throws {
        let allowed = ["PDF", "Microsoft Word", "Microsoft Excel", "Microsoft PowerPoint", "EPUB", "CSV", "unformatted text", "formatted text", "slide images"]
        guard allowed.contains(format) else { throw ConvertError("Unknown \(app.name) export format") }
        try await osascript("""
        on run argv
            tell application "\(app.name)"
                set d to open (POSIX file (item 1 of argv))
                export d to (POSIX file (item 2 of argv)) as \(format)
                close d saving no
            end tell
        end run
        """, [input.path, output.path])
    }

    private static func powerPointToPDF(_ input: URL, _ output: URL) async throws {
        try await powerPoint(input, output, format: "save as PDF")
    }

    private static func powerPoint(_ input: URL, _ output: URL, format: String) async throws {
        try await osascript("""
        on run argv
            tell application "Microsoft PowerPoint"
                open (POSIX file (item 1 of argv))
                save active presentation in (POSIX file (item 2 of argv)) as \(format)
                close active presentation saving no
            end tell
        end run
        """, [input.path, output.path])
    }

    private static func excelToXLSX(_ input: URL, _ output: URL) async throws {
        try await osascript("""
        on run argv
            tell application "Microsoft Excel"
                open (POSIX file (item 1 of argv))
                save workbook as active workbook filename (POSIX file (item 2 of argv)) file format Excel XML file format with overwrite
                close active workbook saving no
            end tell
        end run
        """, [input.path, output.path])
    }

    /// LibreOffice headless: converts into the output's folder, then renames to the exact name asked for.
    private static func libre(_ soffice: URL, _ input: URL, _ output: URL, _ ext: String) async throws {
        let dir = output.deletingLastPathComponent()
        try await Shell.run(soffice.path, ["--headless", "--norestore", "--convert-to", ext, "--outdir", dir.path, input.path])
        let produced = dir.appendingPathComponent(input.deletingPathExtension().lastPathComponent).appendingPathExtension(ext)
        if produced != output {
            try? FileManager.default.removeItem(at: output)
            try FileManager.default.moveItem(at: produced, to: output)
        }
        guard FileManager.default.fileExists(atPath: output.path) else { throw ConvertError("LibreOffice produced no output") }
    }

    private static func osascript(_ script: String, _ args: [String]) async throws {
        do {
            try await Shell.run("/usr/bin/osascript", ["-e", script] + args)
        } catch let e as ShellError {
            if e.output.contains("-1743") || e.output.lowercased().contains("not allowed") {
                throw ConvertError("Citrus needs permission to control \(args.first.map { URL(fileURLWithPath: $0).pathExtension.uppercased() } ?? "the app"). Allow it under System Settings › Privacy & Security › Automation.")
            }
            throw ConvertError(e.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300).description)
        }
    }
}
