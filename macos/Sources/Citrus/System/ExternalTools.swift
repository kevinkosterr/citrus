import Foundation
import Combine

/// Finds optional command-line helpers. Everything core works without them.
final class ExternalTools: ObservableObject {
    static let shared = ExternalTools()
    @Published private(set) var ffmpeg: URL?
    /// libwebp's encoder (`brew install webp`). Homebrew's ffmpeg is built without libwebp.
    @Published private(set) var cwebp: URL?
    @Published private(set) var pandoc: URL?
    @Published private(set) var unar: URL?
    @Published private(set) var soffice: URL?

    private let searchDirs = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"]

    func scan() {
        let custom = Preferences.shared.ffmpegPath
        if !custom.isEmpty, FileManager.default.isExecutableFile(atPath: custom) {
            ffmpeg = URL(fileURLWithPath: custom)
        } else {
            ffmpeg = find("ffmpeg")
        }
        cwebp = find("cwebp")
        pandoc = find("pandoc")
        unar = find("unar") ?? find("unrar")
        soffice = find("soffice") ?? ["/Applications/LibreOffice.app", NSHomeDirectory() + "/Applications/LibreOffice.app"]
            .map { URL(fileURLWithPath: $0 + "/Contents/MacOS/soffice") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func find(_ name: String) -> URL? {
        for dir in searchDirs {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return URL(fileURLWithPath: p) }
        }
        return nil
    }
}
