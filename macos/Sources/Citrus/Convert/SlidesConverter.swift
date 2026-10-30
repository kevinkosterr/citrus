import AppKit
import PDFKit

/// Keynote, PowerPoint and OpenDocument decks → PDF, JPG, PNG, PPTX or Keynote.
/// Rendering goes through whichever of PowerPoint, Keynote or LibreOffice is installed.
struct SlidesConverter: Converter {
    var kinds: Set<FileKind> { [.slides] }

    func targets(for url: URL) -> [Format] {
        let ext = url.pathExtension.lowercased()
        let blocked = OfficeBridge.unavailableReason(for: url)
        var list = [
            Format(id: "pdf", title: "PDF", ext: "pdf", symbol: "doc"),
            Format(id: "jpg", title: "JPG", ext: "jpg", symbol: "photo", subtitle: "slide per file"),
            Format(id: "png", title: "PNG", ext: "png", symbol: "photo.on.rectangle", subtitle: "slide per file"),
        ]
        if ext != "pptx" { list.append(Format(id: "pptx", title: "PPTX", ext: "pptx", symbol: "rectangle.on.rectangle")) }
        if ext != "key" {
            var key = Format(id: "key", title: "Keynote", ext: "key", symbol: "play.rectangle")
            if !OfficeApp.keynote.isInstalled { key.disabledReason = "Saving as Keynote needs Keynote installed." }
            list.append(key)
        }
        return list.map { f in var f = f; if let blocked, f.disabledReason == nil { f.disabledReason = blocked }; return f }
    }

    func convert(_ url: URL, to format: Format, progress: @escaping Progress) async throws -> [URL] {
        switch format.id {
        case "pptx":
            let out = OutputLocation.url(for: url, ext: "pptx")
            try FileManager.default.moveItem(at: try await OfficeBridge.pptx(for: url), to: out)
            progress(1)
            return [out]
        case "key":
            let out = OutputLocation.url(for: url, ext: "key")
            let pptx = url.pathExtension.lowercased() == "pptx" ? url : try await OfficeBridge.pptx(for: url)
            try await OfficeBridge.saveAsIWork(.keynote, pptx, out)
            progress(1)
            return [out]
        default:
            let pdf = try await Self.pdf(for: url, progress: progress)
            if format.id == "pdf" {
                let out = OutputLocation.url(for: url, ext: "pdf")
                try FileManager.default.moveItem(at: pdf, to: out)
                progress(1)
                return [out]
            }
            guard let doc = PDFDocument(url: pdf) else { throw ConvertError("Could not render the deck") }
            return try PDFTools.rasterise(doc, source: url, ext: format.ext, dpi: 150) { progress(0.6 + $0 * 0.4) }
        }
    }

    /// A temporary PDF of the deck.
    static func pdf(for url: URL, progress: @escaping Progress) async throws -> URL {
        try await OfficeBridge.pdf(for: url, progress: progress)
    }
}
