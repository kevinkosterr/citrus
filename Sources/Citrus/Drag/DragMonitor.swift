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
    private var mouseIsDown = false

    private(set) var isDragging = false
    private(set) var currentURLs: [URL] = []
    private var shownKind: WheelKind?

    var onWheelRequested: ((WheelKind, [URL], NSPoint) -> Void)?
    var onDragEnded: (() -> Void)?

    func start() {
        lastChangeCount = dragBoard.changeCount
        let down: (NSEvent) -> Void = { [weak self] _ in self?.mouseDown() }
        let dragged: (NSEvent) -> Void = { [weak self] _ in self?.tick() }
        let up: (NSEvent) -> Void = { [weak self] _ in self?.mouseUp() }
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: down) as Any)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged, handler: dragged) as Any)
        monitors.append(NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: up) as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] e in self?.mouseUp(); return e } as Any)
        // Polling catches modifier changes and drags that start without a dragged event reaching us.
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    private func mouseDown() { mouseIsDown = true }

    private func mouseUp() {
        mouseIsDown = false
        guard isDragging else { return }
        // Give a drop on our own wheel a moment to land before we tear things down.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, !self.mouseIsDown else { return }
            self.isDragging = false
            self.shownKind = nil
            self.currentURLs = []
            self.onDragEnded?()
        }
    }

    private func tick() {
        let count = dragBoard.changeCount
        if count != lastChangeCount {
            lastChangeCount = count
            let urls = (dragBoard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            if !urls.isEmpty {
                isDragging = true
                currentURLs = urls
                shownKind = nil
            }
        }
        guard isDragging else { return }
        if let kind = Preferences.shared.wheelKind(for: NSEvent.modifierFlags), kind != shownKind {
            shownKind = kind
            onWheelRequested?(kind, currentURLs, NSEvent.mouseLocation)
        }
    }
}
