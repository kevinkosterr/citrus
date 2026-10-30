import Foundation

struct SubtitleConverter: Converter {
    var kinds: Set<FileKind> { [.subtitle] }

    func targets(for url: URL) -> [Format] {
        let ext = url.pathExtension.lowercased()
        return [
            Format(id: "srt", title: "SRT", ext: "srt", symbol: "captions.bubble"),
            Format(id: "vtt", title: "VTT", ext: "vtt", symbol: "globe"),
            Format(id: "txt", title: "TXT", ext: "txt", symbol: "text.alignleft", subtitle: "text only"),
        ].filter { $0.ext != ext }
    }

    func convert(_ url: URL, to format: Format, progress: @escaping Progress) async throws -> [URL] {
        let text = try String(contentsOf: url, encoding: .utf8)
        let cues = Subtitles.parse(text)
        let out = OutputLocation.url(for: url, ext: format.ext)
        let s: String
        switch format.id {
        case "srt": s = Subtitles.srt(cues)
        case "vtt": s = Subtitles.vtt(cues)
        default: s = cues.map { Subtitles.plain($0.text) }.joined(separator: "\n")
        }
        try s.write(to: out, atomically: true, encoding: .utf8)
        progress(1)
        return [out]
    }
}

enum Subtitles {
    struct Cue { var start: Double; var end: Double; var text: String }

    static func parse(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        let blocks = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let ti = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[ti].components(separatedBy: "-->")
            guard parts.count == 2, let s = time(parts[0]), let e = time(parts[1]) else { continue }
            let body = lines[(ti + 1)...].joined(separator: "\n")
            cues.append(Cue(start: s, end: e, text: body))
        }
        return cues
    }

    static func time(_ raw: String) -> Double? {
        let t = raw.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        let norm = t.replacingOccurrences(of: ",", with: ".")
        let comps = norm.split(separator: ":").map(String.init)
        guard let secs = Double(comps.last ?? "") else { return nil }
        var total = secs
        if comps.count >= 2, let m = Double(comps[comps.count - 2]) { total += m * 60 }
        if comps.count >= 3, let h = Double(comps[comps.count - 3]) { total += h * 3600 }
        return total
    }

    static func stamp(_ t: Double, sep: String) -> String {
        // Work in whole milliseconds: 61.123 is not exactly representable, and truncating the
        // fraction would print it as 122 ms.
        let total = Int((max(0, t) * 1000).rounded())
        let h = total / 3_600_000, m = total % 3_600_000 / 60_000, s = total % 60_000 / 1000, ms = total % 1000
        return String(format: "%02d:%02d:%02d%@%03d", h, m, s, sep, ms)
    }

    /// Cue text without `<i>`, `<b>`, `<c.class>` and similar markup.
    static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    }

    static func srt(_ cues: [Cue]) -> String {
        cues.enumerated().map { i, c in
            "\(i + 1)\n\(stamp(c.start, sep: ",")) --> \(stamp(c.end, sep: ","))\n\(plain(c.text))\n"
        }.joined(separator: "\n")
    }

    static func vtt(_ cues: [Cue]) -> String {
        "WEBVTT\n\n" + cues.map { c in "\(stamp(c.start, sep: ".")) --> \(stamp(c.end, sep: "."))\n\(c.text)\n" }.joined(separator: "\n")
    }
}
