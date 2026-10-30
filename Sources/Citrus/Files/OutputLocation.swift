import Foundation

enum OutputLocation {
    /// Picks a destination URL for `source` with a new extension, never overwriting an existing file.
    static func url(for source: URL, ext: String, suffix: String = "") -> URL {
        let base = source.deletingPathExtension().lastPathComponent + suffix
        return unique(in: directory(for: source), base: base, ext: ext)
    }

    /// Where output for `source` goes, per the output-location preference.
    static func directory(for source: URL) -> URL {
        switch Preferences.shared.outputMode {
        case .besideOriginal: return source.deletingLastPathComponent()
        case .folder: return URL(fileURLWithPath: Preferences.shared.outputFolder, isDirectory: true)
        }
    }

    static func unique(in dir: URL, base: String, ext: String) -> URL {
        var candidate = dir.appendingPathComponent(base).appendingPathExtension(ext)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(base) \(n)")
            if !ext.isEmpty { candidate = candidate.appendingPathExtension(ext) }
            n += 1
        }
        return candidate
    }

    static func uniqueFolder(for source: URL, suffix: String) -> URL {
        let u = url(for: source, ext: "", suffix: suffix)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func tempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("Citrus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
}
