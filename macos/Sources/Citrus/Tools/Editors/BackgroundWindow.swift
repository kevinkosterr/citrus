import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Settings

/// Owns the photo and re-renders a small preview whenever the settings change.
@MainActor
final class BackgroundModel: ObservableObject {
    let fileName: String
    let fullSize: CGSize
    private let original: CGImage
    private let small: CGImage
    private var smallCutout: CGImage?
    private var backdrop: (url: URL, image: CGImage)?

    @Published var settings = BackgroundSettings() { didSet { if settings != oldValue { scheduleRender() } } }
    @Published private(set) var preview: CGImage?
    @Published private(set) var busy = false
    @Published var error: String?

    private var renderTask: Task<Void, Never>?
    private var generation = 0

    init(image: CGImage, fileName: String) {
        original = image
        small = BackgroundComposer.thumbnail(image)
        self.fileName = fileName
        fullSize = CGSize(width: image.width, height: image.height)
        scheduleRender()
    }

    var outputSize: CGSize {
        BackgroundComposer.canvasSize(for: fullSize, settings: settings)
    }

    func scheduleRender() {
        generation += 1
        let gen = generation
        let settings = settings
        let original = small
        let cutout = smallCutout
        let backdrop = backdropImage(for: settings)
        renderTask?.cancel()
        busy = true
        renderTask = Task {
            try? await Task.sleep(nanoseconds: 40_000_000)   // coalesce slider drags
            guard !Task.isCancelled else { return }
            let result: Result<(CGImage, CGImage?), Error> = await Task.detached(priority: .userInitiated) {
                do {
                    var mask = cutout
                    if settings.cutout, mask == nil { mask = try ToolRegistry.removeBackground(original) }
                    let subject = settings.cutout ? (mask ?? original) : original
                    let bd = settings.style == .image ? (backdrop ?? original) : nil
                    return .success((try BackgroundComposer.render(subject: subject, original: original, backdrop: bd, settings: settings), mask))
                } catch { return .failure(error) }
            }.value
            guard gen == generation else { return }
            busy = false
            switch result {
            case .success(let (img, mask)):
                if let mask { smallCutout = mask }
                preview = img
                error = nil
            case .failure(let e):
                error = e.localizedDescription
                if settings.cutout { self.settings.cutout = false }   // Vision found nothing: fall back to the whole photo
            }
        }
    }

    func chooseBackdrop() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Choose the image to put behind the photo"
        guard panel.runModal() == .OK, let url = panel.url, let img = try? ImageIO.load(url) else { return }
        backdrop = (url, BackgroundComposer.thumbnail(img))
        settings.imageURL = url
        settings.style = .image
    }

    private func backdropImage(for s: BackgroundSettings) -> CGImage? {
        guard s.style == .image, let url = s.imageURL else { return nil }
        if let backdrop, backdrop.url == url { return backdrop.image }
        guard let img = try? ImageIO.load(url) else { return nil }
        backdrop = (url, BackgroundComposer.thumbnail(img))
        return backdrop?.image
    }
}

// MARK: - Window

/// The "Add background" tool: opens the editor on the first image, then applies the chosen look to every image.
enum BackgroundWindow {
    /// Set while the editor is open, for `--demo-background`.
    @MainActor static var current: (window: NSWindow, model: BackgroundModel, apply: () -> Void)?

    @MainActor
    static func run(_ urls: [URL]) async throws {
        let images = urls.filter { $0.fileKind == .image }
        guard let first = images.first else { return }
        let firstImage = try ImageIO.load(first)
        let chosen: BackgroundSettings? = await withCheckedContinuation { cont in
            let model = BackgroundModel(image: firstImage, fileName: first.lastPathComponent)
            var window: NSWindow!
            var finished = false
            let finish: (BackgroundSettings?) -> Void = { s in
                guard !finished else { return }
                finished = true
                current = nil
                window.close()
                cont.resume(returning: s)
            }
            let view = BackgroundView(model: model, others: images.count - 1, done: finish)
            window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Add background"
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 860, height: 560))
            window.center()
            window.whenClosed { finish(nil) }   // the red button cancels, like the Cancel button
            current = (window, model, { finish(model.settings) })
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        guard let settings = chosen else { return }

        let backdrop = try settings.style == .image ? settings.imageURL.map { try ImageIO.load($0) } : nil
        for (i, u) in images.enumerated() {
            let img = i == 0 ? firstImage : try ImageIO.load(u)
            let subject = settings.cutout ? try ToolRegistry.removeBackground(img) : img
            let result = try BackgroundComposer.render(subject: subject, original: img, backdrop: backdrop, settings: settings)
            let type: UTType = settings.hasTransparency ? .png : ToolRegistry.outputType(for: u)
            let out = OutputLocation.url(for: u, ext: ImageIO.filenameExtension(for: type, like: u), suffix: " with background")
            try ImageIO.write(result, to: out, type: type, quality: Preferences.shared.imageQuality)
            JobCenter.progress(Double(i + 1) / Double(images.count))
        }
    }
}

// MARK: - View

struct BackgroundView: View {
    @ObservedObject var model: BackgroundModel
    let others: Int
    let done: (BackgroundSettings?) -> Void

    var body: some View {
        HStack(spacing: 0) {
            preview
            Divider()
            controls
        }
        .frame(minWidth: 760, minHeight: 500)
        .background(Color(nsColor: .windowBackgroundColor))   // opaque content, so snapshots don't depend on the window's backdrop
    }

    // The photo on its new background, over a checkerboard so a translucent colour reads as such.
    private var preview: some View {
        VStack(spacing: 10) {
            ZStack {
                Checkerboard()
                if let img = model.preview {
                    Image(decorative: img, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
                        .padding(18)
                }
                if model.busy && model.preview == nil { ProgressView() }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack {
                Text(model.fileName).lineLimit(1).truncationMode(.middle)
                if others > 0 { Text("and \(others) more").foregroundStyle(.secondary) }
                Spacer()
                Text("\(Int(model.outputSize.width)) × \(Int(model.outputSize.height))").monospacedDigit().foregroundStyle(.secondary)
                if model.busy { ProgressView().controlSize(.small) }
            }
            .font(.callout)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section("Background") {
                    Picker("Style", selection: $model.settings.style) {
                        ForEach(BackgroundSettings.Style.allCases) { Text($0.rawValue).tag($0) }
                    }
                    switch model.settings.style {
                    case .color:
                        ColorPicker("Colour", selection: cgBinding(\.color))
                        swatches
                    case .gradient:
                        ColorPicker("From", selection: cgBinding(\.gradientStart))
                        ColorPicker("To", selection: cgBinding(\.gradientEnd))
                        LabeledContent("Angle") {
                            Slider(value: $model.settings.gradientAngle, in: 0...360, step: 15) { Text("Angle") }
                                .labelsHidden()
                        }
                    case .blur:
                        LabeledContent("Blur") {
                            Slider(value: $model.settings.blur, in: 0...100) { Text("Blur") }.labelsHidden()
                        }
                    case .image:
                        LabeledContent("Image") {
                            HStack {
                                Text(model.settings.imageURL?.lastPathComponent ?? "None").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                                Spacer()
                                Button("Choose…") { model.chooseBackdrop() }
                            }
                        }
                    }
                }
                Section("Layout") {
                    Picker("Canvas", selection: $model.settings.ratio) {
                        ForEach(BackgroundSettings.Ratio.allCases) { Text($0.rawValue).tag($0) }
                    }
                    LabeledContent("Padding") {
                        Slider(value: $model.settings.padding, in: 0...0.5) { Text("Padding") }.labelsHidden()
                    }
                    LabeledContent("Corners") {
                        Slider(value: $model.settings.corner, in: 0...0.25) { Text("Corners") }.labelsHidden()
                    }
                    Toggle("Drop shadow", isOn: $model.settings.shadow)
                }
                Section("Subject") {
                    Toggle("Cut out the subject first", isOn: $model.settings.cutout)
                    Text("Lifts people, pets and objects off the photo's own background before placing them on the new one.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let e = model.error {
                        Label(e, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            Divider()
            HStack {
                Button("Reset") { model.settings = BackgroundSettings() }
                Spacer()
                Button("Cancel") { done(nil) }.keyboardShortcut(.cancelAction)
                Button(others > 0 ? "Apply to \(others + 1)" : "Apply") { done(model.settings) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.preview == nil)
            }
            .padding(14)
        }
        .frame(width: 320)
    }

    private static let presets: [(String, CGColor)] = [
        ("White", CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)),
        ("Black", CGColor(srgbRed: 0.07, green: 0.07, blue: 0.08, alpha: 1)),
        ("Grey", CGColor(srgbRed: 0.93, green: 0.93, blue: 0.94, alpha: 1)),
        ("Cream", CGColor(srgbRed: 0.98, green: 0.95, blue: 0.88, alpha: 1)),
        ("Sky", CGColor(srgbRed: 0.80, green: 0.89, blue: 0.98, alpha: 1)),
        ("Mint", CGColor(srgbRed: 0.82, green: 0.95, blue: 0.87, alpha: 1)),
        ("Citrus", CGColor(srgbRed: 0.957, green: 0.161, blue: 0.216, alpha: 1)),
        ("Clear", CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0)),
    ]

    private var swatches: some View {
        HStack(spacing: 8) {
            ForEach(Self.presets, id: \.0) { name, color in
                Button { model.settings.color = color } label: {
                    ZStack {
                        if color.alpha < 1 { Checkerboard().clipShape(Circle()) }
                        Circle().fill(Color(cgColor: color))
                        Circle().strokeBorder(Color.primary.opacity(0.2))
                        if model.settings.color == color {
                            Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(color.alpha < 1 || luminance(color) > 0.6 ? .black : .white)
                        }
                    }
                    .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(name)
            }
        }
    }

    private func luminance(_ c: CGColor) -> CGFloat {
        guard let k = c.converted(to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil)?.components, k.count >= 3 else { return 1 }
        return 0.2126 * k[0] + 0.7152 * k[1] + 0.0722 * k[2]
    }

    private func cgBinding(_ key: WritableKeyPath<BackgroundSettings, CGColor>) -> Binding<Color> {
        Binding(get: { Color(cgColor: model.settings[keyPath: key]) },
                set: { model.settings[keyPath: key] = NSColor($0).cgColor })
    }
}

/// Grey-and-white squares, the usual way to show transparency.
struct Checkerboard: View {
    var body: some View {
        Canvas { ctx, size in
            let s: CGFloat = 10
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(nsColor: .controlBackgroundColor)))
            var path = Path()
            for y in stride(from: 0, to: size.height, by: s) {
                for x in stride(from: 0, to: size.width, by: s) where Int((x + y) / s) % 2 == 0 {
                    path.addRect(CGRect(x: x, y: y, width: s, height: s))
                }
            }
            ctx.fill(path, with: .color(Color.primary.opacity(0.08)))
        }
    }
}
