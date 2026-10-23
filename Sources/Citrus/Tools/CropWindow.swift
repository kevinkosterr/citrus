import SwiftUI
import UniformTypeIdentifiers

/// Drag a rectangle over the image, press Crop.
enum CropWindow {
    @MainActor
    static func run(_ url: URL) async throws {
        let img = try ImageIO.load(url)
        let rect: CGRect? = await withCheckedContinuation { cont in
            var window: NSWindow!
            var finished = false
            let finish: (CGRect?) -> Void = { r in
                guard !finished else { return }
                finished = true
                window.close()
                cont.resume(returning: r)
            }
            let view = CropView(image: img, fileName: url.lastPathComponent, done: finish)
            window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Crop"
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.center()
            window.whenClosed { finish(nil) }   // the red button cancels
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        guard let rect, let cropped = img.cropping(to: rect) else { return }
        let type = ToolRegistry.outputType(for: url)
        let out = OutputLocation.url(for: url, ext: type.preferredFilenameExtension ?? "png", suffix: " cropped")
        try ImageIO.write(cropped, to: out, type: type, quality: Preferences.shared.imageQuality)
    }
}

struct CropView: View {
    let image: CGImage
    let fileName: String
    let done: (CGRect?) -> Void
    @State private var selection: CGRect = .zero   // in view coordinates
    @State private var dragStart: CGPoint?

    var body: some View {
        VStack(spacing: 12) {
            Text("Drag to select the area to keep").font(.headline)
            GeometryReader { geo in
                let fit = fitRect(in: geo.size)
                ZStack(alignment: .topLeading) {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .frame(width: fit.width, height: fit.height)
                        .offset(x: fit.minX, y: fit.minY)
                    if selection.width > 2 {
                        Rectangle().fill(Color.black.opacity(0.45))
                            .frame(width: fit.width, height: fit.height).offset(x: fit.minX, y: fit.minY)
                            .mask(
                                Rectangle().overlay(
                                    Rectangle().frame(width: selection.width, height: selection.height)
                                        .offset(x: selection.minX, y: selection.minY).blendMode(.destinationOut)
                                ).compositingGroup()
                            )
                        Rectangle().stroke(Color.white, lineWidth: 1.5)
                            .frame(width: selection.width, height: selection.height)
                            .offset(x: selection.minX, y: selection.minY)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1).onChanged { v in
                    let s = dragStart ?? v.startLocation
                    dragStart = s
                    let p = CGPoint(x: min(max(v.location.x, fit.minX), fit.maxX), y: min(max(v.location.y, fit.minY), fit.maxY))
                    selection = CGRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(p.x - s.x), height: abs(p.y - s.y))
                }.onEnded { _ in dragStart = nil })
                .overlay(alignment: .bottom) {
                    HStack {
                        Text(sizeLabel(fit)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        Button("Cancel") { done(nil) }.keyboardShortcut(.cancelAction)
                        Button("Crop") { done(imageRect(fit)) }.keyboardShortcut(.defaultAction).disabled(selection.width < 2)
                    }
                    .padding(.top, 8)
                    .offset(y: 40)
                }
            }
            .padding(.bottom, 40)
        }
        .padding(16)
        .frame(minWidth: 520, minHeight: 440)
    }

    private func fitRect(in size: CGSize) -> CGRect {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let scale = min(size.width / w, size.height / h, 1)
        let fw = w * scale, fh = h * scale
        return CGRect(x: (size.width - fw) / 2, y: (size.height - fh) / 2, width: fw, height: fh)
    }

    private func imageRect(_ fit: CGRect) -> CGRect {
        let scale = CGFloat(image.width) / fit.width
        return CGRect(x: (selection.minX - fit.minX) * scale, y: (selection.minY - fit.minY) * scale,
                      width: selection.width * scale, height: selection.height * scale).integral
    }

    private func sizeLabel(_ fit: CGRect) -> String {
        let r = imageRect(fit)
        return selection.width < 2 ? "\(image.width) × \(image.height)" : "\(Int(r.width)) × \(Int(r.height))"
    }
}
