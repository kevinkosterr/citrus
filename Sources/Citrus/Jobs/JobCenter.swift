import Combine
import Foundation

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
