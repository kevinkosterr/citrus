import AppKit
import SwiftUI
import Combine

@MainActor
final class HUDPanel {
    private var panel: NSPanel?
    private var host: NSHostingView<HUDView>?
    private var subscription: AnyCancellable?
    static let width: CGFloat = 320
    static let cornerRadius: CGFloat = 14

    func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: HUDPanel.width, height: 10),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isReleasedWhenClosed = false
            p.isMovableByWindowBackground = true
            let h = NSHostingView(rootView: HUDView())
            // The panel is sized by hand in fit(); `.preferredContentSize` alone never resized the
            // window and also stopped the view from reporting an intrinsic size (hence a 10pt toast).
            h.sizingOptions = [.intrinsicContentSize]
            p.contentView = h
            panel = p
            host = h
            // Re-fit the panel whenever a row is added, removed or changes state (a finished row
            // gains a filename line, a failed one up to three lines of error text).
            subscription = JobCenter.shared.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in DispatchQueue.main.async { self?.fit() } }
        }
        fit()
        panel?.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }

    /// Sizes the panel to its content and keeps it pinned to the bottom-right corner of the screen.
    func fit() {
        guard let p = panel, let host else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        guard size.height > 0 else { return }
        let f = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? p.frame
        p.setFrame(NSRect(x: f.maxX - size.width - 16, y: f.minY + 16, width: size.width, height: size.height), display: true)
    }

    /// Renders the toast's content view to a PNG (used by `--demo-hud`).
    func snapshot(to url: URL) {
        guard let view = panel?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

/// Frosted backdrop for the toast. A real `NSVisualEffectView` gives the text an opaque-enough
/// surface to sit on; SwiftUI's own material rendered almost fully transparent in a borderless
/// panel, so the toast was drawn straight over whatever happened to be behind the window.
struct HUDBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct HUDView: View {
    @ObservedObject var center = JobCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(center.jobs) { job in JobRow(job: job) }
        }
        .padding(.vertical, 12)
        .padding(.leading, 12)
        .padding(.trailing, 28)
        .frame(width: HUDPanel.width, alignment: .leading)
        .background(HUDBackdrop())
        .clipShape(RoundedRectangle(cornerRadius: HUDPanel.cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: HUDPanel.cornerRadius, style: .continuous)
            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            Button { center.dismissAll() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }
            .buttonStyle(.plain)
            .padding(6)
            .help("Dismiss")
        }
    }
}

struct JobRow: View {
    @ObservedObject var job: Job
    var body: some View {
        HStack(spacing: 10) {
            icon.frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)
                switch job.state {
                case .running:
                    // Drawn by hand: a system ProgressView renders in inactive grey inside a
                    // non-activating panel, which made the fill nearly invisible in light mode.
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color(nsColor: .quaternaryLabelColor))
                            Capsule().fill(Color.accentColor).frame(width: g.size.width * job.progress)
                        }
                    }
                    .frame(height: 5)
                    .padding(.top, 3)
                    .animation(.easeOut(duration: 0.2), value: job.progress)
                case .done:
                    Text(job.files.count == 1 ? job.files[0].lastPathComponent : "\(job.files.count) files")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(1).truncationMode(.middle)
                case .failed(let msg):
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if job.state == .done, let f = job.files.first {
                Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([f.deletingLastPathComponent()]) }
                    .controlSize(.small)
            }
        }
    }
    @ViewBuilder private var icon: some View {
        switch job.state {
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").font(.system(size: 16)).foregroundStyle(Color(nsColor: .systemGreen))
        case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 16)).foregroundStyle(Color(nsColor: .systemOrange))
        }
    }
}
