import AppKit
import CoreImage
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Settings

/// Everything the editor lets you choose. Rendering lives in `BackgroundComposer`.
struct BackgroundSettings: Equatable {
    enum Style: String, CaseIterable, Identifiable {
        case color = "Colour", gradient = "Gradient", blur = "Blurred photo", image = "Image"
        var id: String { rawValue }
    }

    enum Ratio: String, CaseIterable, Identifiable {
        case original = "Original", square = "1:1", portrait = "4:5", story = "9:16", wide = "16:9"
        var id: String { rawValue }
        /// width ÷ height, nil keeps the subject's own proportions.
        var value: CGFloat? {
            switch self {
            case .original: return nil
            case .square: return 1
            case .portrait: return 4.0 / 5.0
            case .story: return 9.0 / 16.0
            case .wide: return 16.0 / 9.0
            }
        }
    }

    var style: Style = .color
    var color = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    var gradientStart = CGColor(srgbRed: 0.98, green: 0.55, blue: 0.35, alpha: 1)
    var gradientEnd = CGColor(srgbRed: 0.96, green: 0.16, blue: 0.22, alpha: 1)
    /// Degrees, 0 = left→right, 90 = bottom→top.
    var gradientAngle: Double = 45
    /// 0…100, scaled with the canvas so the preview and the full-size output match.
    var blur: Double = 35
    var imageURL: URL?
    /// Space around the subject as a fraction of its longer side, 0…0.5.
    var padding: Double = 0.08
    var ratio: Ratio = .original
    /// Run Vision's subject lifter first, so a photo with its own background gets a new one.
    var cutout = false
    /// Corner radius as a fraction of the subject's shorter side, 0…0.25.
    var corner: Double = 0
    var shadow = false

    /// True when the output can have see-through pixels, which forces PNG.
    var hasTransparency: Bool { style == .color && color.alpha < 0.999 }
}

// MARK: - Renderer

/// Draws `subject` centred on a new canvas. Pure CoreGraphics, safe off the main thread.
enum BackgroundComposer {
    static func canvasSize(for subject: CGSize, settings: BackgroundSettings) -> CGSize {
        let pad = CGFloat(settings.padding) * max(subject.width, subject.height)
        var w = subject.width + 2 * pad, h = subject.height + 2 * pad
        if let r = settings.ratio.value {
            if w / h < r { w = h * r } else { h = w / r }
        }
        return CGSize(width: max(1, ceil(w)), height: max(1, ceil(h)))
    }

    /// - Parameters:
    ///   - subject: what goes on top (the photo, or its cutout)
    ///   - original: the untouched photo, used for the "Blurred photo" style
    ///   - backdrop: the picked image for the "Image" style
    static func render(subject: CGImage, original: CGImage, backdrop: CGImage?, settings: BackgroundSettings) throws -> CGImage {
        let subjectSize = CGSize(width: subject.width, height: subject.height)
        let size = canvasSize(for: subjectSize, settings: settings)
        let rgb = CGColorSpaceCreateDeviceRGB()
        let alpha: CGImageAlphaInfo = settings.hasTransparency ? .premultipliedLast : .noneSkipLast
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: rgb, bitmapInfo: alpha.rawValue) else {
            throw ConvertError("Cannot create a \(Int(size.width)) × \(Int(size.height)) canvas")
        }
        let canvas = CGRect(origin: .zero, size: size)

        switch settings.style {
        case .color:
            ctx.setFillColor(settings.color)
            ctx.fill(canvas)
        case .gradient:
            let colors = [settings.gradientStart, settings.gradientEnd].map { $0.converted(to: rgb, intent: .defaultIntent, options: nil) ?? $0 }
            if let g = CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: [0, 1]) {
                let a = settings.gradientAngle * .pi / 180
                let dir = CGPoint(x: cos(a), y: sin(a))
                let half = (abs(dir.x) * size.width + abs(dir.y) * size.height) / 2
                let c = CGPoint(x: canvas.midX, y: canvas.midY)
                ctx.drawLinearGradient(g, start: CGPoint(x: c.x - dir.x * half, y: c.y - dir.y * half),
                                       end: CGPoint(x: c.x + dir.x * half, y: c.y + dir.y * half), options: [])
            }
        case .blur, .image:
            let source = settings.style == .blur ? original : (backdrop ?? original)
            var filled = aspectFill(source, in: size)
            if settings.style == .blur, settings.blur > 0 {
                filled = try gaussianBlur(filled, radius: settings.blur / 1000 * max(size.width, size.height))
            }
            ctx.draw(filled, in: canvas)
        }

        let rect = CGRect(x: (size.width - subjectSize.width) / 2, y: (size.height - subjectSize.height) / 2,
                          width: subjectSize.width, height: subjectSize.height)
        let radius = CGFloat(settings.corner) * min(subjectSize.width, subjectSize.height)
        ctx.saveGState()
        if settings.shadow {
            let spread = 0.04 * max(subjectSize.width, subjectSize.height)
            ctx.setShadow(offset: CGSize(width: 0, height: -spread * 0.4), blur: spread, color: CGColor(gray: 0, alpha: 0.4))
        }
        // A transparency layer makes the shadow follow the rounded/cut-out silhouette as a whole.
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        if radius > 0 {
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.clip()
        }
        ctx.draw(subject, in: rect)
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        guard let out = ctx.makeImage() else { throw ConvertError("Render failed") }
        return out
    }

    /// Scales `img` so it covers `size`, cropping the overflow around the centre.
    static func aspectFill(_ img: CGImage, in size: CGSize) -> CGImage {
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return img }
        let w = CGFloat(img.width), h = CGFloat(img.height)
        let scale = max(size.width / w, size.height / h)
        let fw = w * scale, fh = h * scale
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: (size.width - fw) / 2, y: (size.height - fh) / 2, width: fw, height: fh))
        return ctx.makeImage() ?? img
    }

    static func gaussianBlur(_ img: CGImage, radius: CGFloat) throws -> CGImage {
        let input = CIImage(cgImage: img)
        guard let f = CIFilter(name: "CIGaussianBlur") else { throw ConvertError("Blur unavailable") }
        f.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
        f.setValue(radius, forKey: kCIInputRadiusKey)
        guard let out = f.outputImage?.cropped(to: input.extent),
              let cg = CIContext().createCGImage(out, from: input.extent) else { throw ConvertError("Blur failed") }
        return cg
    }

    /// A smaller copy for live previews; the full image is only rendered on Apply.
    static func thumbnail(_ img: CGImage, maxSide: CGFloat = 1200) -> CGImage {
        let w = CGFloat(img.width), h = CGFloat(img.height)
        let scale = min(1, maxSide / max(w, h))
        guard scale < 1 else { return img }
        let size = CGSize(width: max(1, w * scale), height: max(1, h * scale))
        return (try? ImageIO.transform(img, size: size) { c, r in c.interpolationQuality = .high; c.draw(img, in: r) }) ?? img
    }
}

// MARK: - Editor model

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

extension BackgroundSettings {
    /// Looks used by `--demo-background` so screenshots and headless tests are repeatable.
    static func demoPreset(_ name: String) -> BackgroundSettings {
        var s = BackgroundSettings()
        switch name {
        case "gradient": s.style = .gradient; s.padding = 0.12; s.corner = 0.06; s.shadow = true
        case "blur": s.style = .blur; s.padding = 0.15; s.ratio = .square; s.corner = 0.04; s.shadow = true
        case "cutout": s.style = .gradient; s.cutout = true; s.padding = 0.05
        case "clear": s.style = .color; s.color = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0); s.padding = 0.1; s.corner = 0.1; s.shadow = true
        default: s.style = .color; s.padding = 0.1
        }
        return s
    }
}
