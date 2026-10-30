import AppKit

/// Watches the system drag pasteboard to notice when the user starts dragging files
/// anywhere on the Mac, and watches modifier keys while that drag lasts.
/// Uses only public APIs and needs no Accessibility permission.
@MainActor
final class DragMonitor {
    static let shared = DragMonitor()

    private let dragBoard = NSPasteboard(name: .drag)
    private var lastChangeCount = 0
    private var monitors: [Any] = []
    private var timer: Timer?
    private var endWork: DispatchWorkItem?
    /// Ticks left during which a pasteboard that changed without file URLs is read again.
    /// Some sources declare the drag first and fill in the file URLs a moment later.
    private var rereadTicks = 0

    private(set) var isDragging = false
    private(set) var currentURLs: [URL] = []
    private var shownKind: WheelKind?

    var onWheelRequested: ((WheelKind, [URL], NSPoint) -> Void)?
    var onDragEnded: (() -> Void)?

    private static let pollInterval = 1.0 / 60.0
    private static let rereadWindow = 1.0

    func start() {
        lastChangeCount = dragBoard.changeCount
        // Mouse events are a fast path; the poll below is the source of truth, because global
        // monitors do not reliably see the button go up at the end of a drag session.
        let dragged: (NSEvent) -> Void = { [weak self] _ in self?.tick() }
        let up: (NSEvent) -> Void = { [weak self] _ in self?.mouseUp() }
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged, handler: dragged) as Any)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: up) as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] e in self?.mouseUp(); return e } as Any)
        // Polling catches modifier changes (global key monitors need Accessibility) and drags
        // that start without a dragged event reaching us.
        timer = Timer.scheduledTimer(withTimeInterval: DragMonitor.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    private var leftButtonIsDown: Bool { NSEvent.pressedMouseButtons & 1 != 0 }

    private func mouseUp() {
        guard isDragging, endWork == nil else { return }
        // Give a drop on our own wheel a moment to land before we tear things down.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.endWork = nil
            guard !self.leftButtonIsDown else { return }
            self.isDragging = false
            self.shownKind = nil
            self.currentURLs = []
            self.onDragEnded?()
        }
        endWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func tick() {
        let count = dragBoard.changeCount
        if count != lastChangeCount {
            lastChangeCount = count
            rereadTicks = Int(DragMonitor.rereadWindow / DragMonitor.pollInterval)
        }
        if rereadTicks > 0 {
            rereadTicks -= 1
            if readFileURLs() { rereadTicks = 0 }
        }
        guard isDragging else { return }
        if !leftButtonIsDown {
            mouseUp()
            return
        }
        let kind = Preferences.shared.wheelKind(for: NSEvent.modifierFlags)
        if let kind, kind != shownKind {
            shownKind = kind
            onWheelRequested?(kind, currentURLs, NSEvent.mouseLocation)
        } else if kind == nil {
            // Letting go of the key arms it again: tapping it once more re-shows the wheel under
            // the cursor, also after Escape dismissed it.
            shownKind = nil
        }
    }

    /// Reads file URLs off the drag pasteboard. Returns true once it found some and a drag is tracked.
    private func readFileURLs() -> Bool {
        let urls = (dragBoard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { return false }
        endWork?.cancel()
        endWork = nil
        isDragging = true
        currentURLs = urls
        shownKind = nil
        return true
    }
}
