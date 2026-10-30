import AppKit
import SwiftUI
import Combine
import UserNotifications

final class Job: ObservableObject, Identifiable {
    let id = UUID()
    let title: String
    let files: [URL]
    @Published var progress: Double = 0
    @Published var state: State = .running
    enum State: Equatable { case running, done, failed(String) }
    init(title: String, files: [URL]) { self.title = title; self.files = files }
}

/// Runs wheel actions one after another and shows a progress HUD.
@MainActor
final class JobCenter: ObservableObject {
    static let shared = JobCenter()
    @Published var jobs: [Job] = []
    private(set) var current: Job?
    private var queue: [(Job, ([URL]) async throws -> Void)] = []
    private var running = false
    private var currentTask: Task<Void, Never>?
    private let hud = HUDPanel()

    func run(title: String, urls: [URL], work: @escaping ([URL]) async throws -> Void) {
        let job = Job(title: title, files: urls)
        jobs.append(job)
        queue.append((job, work))
        hud.show()
        pump()
    }

    /// Safe to call from any thread; updates the running job's progress bar.
    nonisolated static func progress(_ p: Double) {
        DispatchQueue.main.async { JobCenter.shared.current?.progress = min(1, max(0, p)) }
    }

    func notice(title: String, message: String) {
        let job = Job(title: title, files: [])
        job.state = .failed(message)
        jobs.append(job)
        hud.show()
        scheduleHide()
    }

    private func pump() {
        guard !running, let (job, work) = queue.first else { return }
        queue.removeFirst()
        running = true
        current = job
        currentTask = Task {
            do {
                try await work(job.files)
                job.progress = 1
                job.state = .done
            } catch {
                job.state = .failed(error.localizedDescription)
                NSLog("Citrus job failed: \(error)")
            }
            hud.fit()   // the row just gained a filename or error line
            running = false
            current = nil
            currentTask = nil
            scheduleHide()
            pump()
        }
    }

    private func scheduleHide() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, !self.running, self.queue.isEmpty else { return }
            if !self.jobs.contains(where: { if case .failed = $0.state { return true }; return false }) {
                self.hud.hide()
                self.jobs.removeAll()
            }
        }
    }

    /// The HUD's ✕: hides the toast and cancels the running job (transfers stop; converters finish on their own).
    func dismissAll() { currentTask?.cancel(); jobs.removeAll(); hud.hide() }

    /// Shows a sample toast (used by `--demo-hud`).
    func demo(snapshot: URL?) {
        let done = Job(title: "Convert to PNG", files: [URL(fileURLWithPath: "/tmp/holiday-photo-from-the-beach.heic")])
        done.progress = 1; done.state = .done
        let running = Job(title: "Compress video", files: [URL(fileURLWithPath: "/tmp/clip.mp4")])
        running.progress = 0.42
        let failed = Job(title: "Convert to DOCX", files: [URL(fileURLWithPath: "/tmp/notes.md")])
        failed.state = .failed("pandoc is not installed. Install it with Homebrew to convert documents.")
        jobs = [done, running, failed]
        hud.show()
        if let snapshot {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self.hud.snapshot(to: snapshot)
                exit(0)
            }
        }
    }
}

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
