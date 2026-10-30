import AVFoundation
import SwiftUI

/// A small window to pick a start and end time, then exports that range.
enum TrimWindow {
    @MainActor
    static func run(_ url: URL) async throws {
        let duration = await Media.duration(url)
        guard duration > 0 else { throw ConvertError("Cannot read duration") }
        let range: CMTimeRange? = await withCheckedContinuation { cont in
            let model = TrimModel(duration: duration)
            var window: NSWindow!
            var finished = false
            let finish: (Bool) -> Void = { ok in
                guard !finished else { return }
                finished = true
                window.close()
                cont.resume(returning: ok ? CMTimeRange(start: CMTime(seconds: model.start, preferredTimescale: 600), end: CMTime(seconds: model.end, preferredTimescale: 600)) : nil)
            }
            let view = TrimView(model: model, fileName: url.lastPathComponent, done: finish)
            window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Trim"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            window.whenClosed { finish(false) }   // the red button cancels
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        guard let range else { return }
        let isVideo = url.fileKind == .video
        let out = OutputLocation.url(for: url, ext: isVideo ? "mp4" : "m4a", suffix: " trimmed")
        try await Media.export(url, out: out, preset: isVideo ? AVAssetExportPresetHighestQuality : AVAssetExportPresetAppleM4A,
                               fileType: isVideo ? .mp4 : .m4a, timeRange: range) { JobCenter.progress($0) }
    }
}

final class TrimModel: ObservableObject {
    let duration: Double
    @Published var start: Double = 0
    @Published var end: Double
    init(duration: Double) { self.duration = duration; end = duration }
}

struct TrimView: View {
    @ObservedObject var model: TrimModel
    let fileName: String
    let done: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(fileName).font(.headline).lineLimit(1)
            LabeledContent("Start", value: fmt(model.start))
            Slider(value: $model.start, in: 0...model.duration) { _ in if model.start > model.end { model.end = model.start } }
            LabeledContent("End", value: fmt(model.end))
            Slider(value: $model.end, in: 0...model.duration) { _ in if model.end < model.start { model.start = model.end } }
            Text("Keeps \(fmt(model.end - model.start)) of \(fmt(model.duration))").foregroundStyle(.secondary).font(.footnote)
            HStack {
                Spacer()
                Button("Cancel") { done(false) }.keyboardShortcut(.cancelAction)
                Button("Trim") { done(true) }.keyboardShortcut(.defaultAction).disabled(model.end - model.start < 0.1)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func fmt(_ t: Double) -> String {
        String(format: "%d:%02d.%d", Int(t) / 60, Int(t) % 60, Int((t - floor(t)) * 10))
    }
}
