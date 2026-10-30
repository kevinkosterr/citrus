import Foundation
import UniformTypeIdentifiers

enum FileKind: String {
    case image, audio, video, pdf, document, slides, spreadsheet, subtitle, archive, folder, other

    var title: String {
        switch self {
        case .image: return "Image"
        case .audio: return "Audio"
        case .video: return "Video"
        case .pdf: return "PDF"
        case .document: return "Document"
        case .slides: return "Slides"
        case .spreadsheet: return "Spreadsheet"
        case .subtitle: return "Subtitles"
        case .archive: return "Archive"
        case .folder: return "Folder"
        case .other: return "File"
        }
    }
}

extension URL {
    var utType: UTType? { (try? resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: pathExtension) }

    var isDirectory: Bool { (try? resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false }

    var fileKind: FileKind {
        if isDirectory, !(utType?.conforms(to: .package) ?? false) { return .folder }
        let ext = pathExtension.lowercased()
        switch ext {
        case "srt", "vtt": return .subtitle
        case "pdf": return .pdf
        case "zip", "tar", "gz", "tgz", "rar", "7z", "bz2", "xz": return .archive
        case "csv", "tsv", "xlsx", "xls", "ods", "numbers": return .spreadsheet
        case "pptx", "ppt", "key", "odp": return .slides
        case "docx", "doc", "pages", "rtf", "rtfd", "txt", "md", "markdown", "html", "htm", "epub", "odt", "textclipping", "webarchive": return .document
        case "mkv": return .video   // macOS has no system type for Matroska
        default: break
        }
        guard let t = utType else { return .other }
        if t.conforms(to: .image) { return .image }
        if t.conforms(to: .movie) || t.conforms(to: .video) { return .video }
        if t.conforms(to: .audio) { return .audio }
        if t.conforms(to: .pdf) { return .pdf }
        if t.conforms(to: .archive) { return .archive }
        if t.conforms(to: .spreadsheet) { return .spreadsheet }
        if t.conforms(to: .presentation) { return .slides }
        if t.conforms(to: .text) || t.conforms(to: .compositeContent) { return .document }
        return .other
    }
}
