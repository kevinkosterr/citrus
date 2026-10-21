import Foundation
import UniformTypeIdentifiers

/// A target format a file can be turned into.
struct Format: Hashable, Identifiable {
    let id: String          // e.g. "png"
    let title: String       // label on the wheel
    let ext: String
    let symbol: String
    var subtitle: String? = nil
    var disabledReason: String? = nil
}

struct ConvertError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

typealias Progress = (Double) -> Void

protocol Converter {
    var kinds: Set<FileKind> { get }
    func targets(for url: URL) -> [Format]
    /// Returns the files it produced.
    func convert(_ url: URL, to format: Format, progress: @escaping Progress) async throws -> [URL]
}

enum ConverterRegistry {
    static let all: [Converter] = [
        ImageConverter(), MediaConverter(), PDFConverter(), DocumentConverter(),
        SpreadsheetConverter(), SlidesConverter(), SubtitleConverter(), ArchiveConverter(),
    ]

    static func converter(for url: URL) -> Converter? {
        let k = url.fileKind
        return all.first { $0.kinds.contains(k) }
    }

    static func wheelItems(for urls: [URL]) -> [WheelItem] {
        guard let first = urls.first, let conv = converter(for: first) else {
            return [WheelItem(id: "none", title: "No conversions", symbol: "questionmark.circle", disabledReason: "Citrus has no converter for this file type yet.") { _ in }]
        }
        // Offer formats every dragged file of the same kind supports.
        var formats = conv.targets(for: first)
        for u in urls.dropFirst() where u.fileKind == first.fileKind {
            let other = Set(conv.targets(for: u).map(\.id))
            formats = formats.filter { other.contains($0.id) }
        }
        if formats.isEmpty {
            return [WheelItem(id: "none", title: "Nothing to do", symbol: "questionmark.circle", disabledReason: "No shared target for these files.") { _ in }]
        }
        return formats.map { f in
            WheelItem(id: f.id, title: f.title, subtitle: f.subtitle, symbol: f.symbol, disabledReason: f.disabledReason) { urls in
                for u in urls where u.fileKind == first.fileKind {
                    _ = try await conv.convert(u, to: f) { p in JobCenter.progress(p) }
                }
            }
        }
    }
}
