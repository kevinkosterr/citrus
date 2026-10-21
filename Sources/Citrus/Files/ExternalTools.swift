import Foundation
import Combine

/// Finds optional command-line helpers. Everything core works without them.
final class ExternalTools: ObservableObject {
    static let shared = ExternalTools()
    @Published private(set) var ffmpeg: URL?
    @Published private(set) var pandoc: URL?
    @Published private(set) var unar: URL?

    private let searchDirs = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"]

    func scan() {
        let custom = Preferences.shared.ffmpegPath
        if !custom.isEmpty, FileManager.default.isExecutableFile(atPath: custom) {
            ffmpeg = URL(fileURLWithPath: custom)
        } else {
            ffmpeg = find("ffmpeg")
        }
        pandoc = find("pandoc")
        unar = find("unar") ?? find("unrar")
    }

    func find(_ name: String) -> URL? {
        for dir in searchDirs {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return URL(fileURLWithPath: p) }
        }
        return nil
    }
}
