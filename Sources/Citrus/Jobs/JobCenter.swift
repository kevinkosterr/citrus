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
        Task {
            do {
                try await work(job.files)
                job.progress = 1
                job.state = .done
            } catch {
                job.state = .failed(error.localizedDescription)
                NSLog("Citrus job failed: \(error)")
            }
            running = false
            current = nil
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

    func dismissAll() { jobs.removeAll(); hud.hide() }
}

@MainActor
final class HUDPanel {
    private var panel: NSPanel?

    func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 10),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: HUDView())
            host.sizingOptions = [.preferredContentSize]
            p.contentView = host
            panel = p
        }
        guard let p = panel else { return }
        p.layoutIfNeeded()
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: f.maxX - p.frame.width - 16, y: f.minY + 16))
        }
        p.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }
}

struct HUDView: View {
    @ObservedObject var center = JobCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(center.jobs) { job in JobRow(job: job) }
        }
        .padding(12)
        .frame(width: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .tint(Color(CitrusColor.accent))
        .overlay(alignment: .topTrailing) {
            Button { center.dismissAll() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.plain).padding(6)
        }
    }
}

struct JobRow: View {
    @ObservedObject var job: Job
    var body: some View {
        HStack(spacing: 10) {
            icon.frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.title).font(.system(size: 12, weight: .semibold))
                switch job.state {
                case .running:
                    ProgressView(value: job.progress).controlSize(.small)
                case .done:
                    Text(job.files.count == 1 ? job.files[0].lastPathComponent : "\(job.files.count) files").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                case .failed(let msg):
                    Text(msg).font(.caption).foregroundStyle(.red).lineLimit(3)
                }
            }
            Spacer()
            if job.state == .done, let f = job.files.first {
                Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([f.deletingLastPathComponent()]) }
                    .controlSize(.small)
            }
        }
    }
    @ViewBuilder private var icon: some View {
        switch job.state {
        case .running: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}
