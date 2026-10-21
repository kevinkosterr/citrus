import AppKit
import SwiftUI

/// Owns the radial overlay panel and connects it to the drag monitor.
@MainActor
final class WheelController {
    static let shared = WheelController()

    private var panel: WheelPanel?
    private var keyMonitor: Any?

    func install() {
        DragMonitor.shared.onWheelRequested = { [weak self] kind, urls, point in
            self?.show(kind: kind, urls: urls, at: point)
        }
        DragMonitor.shared.onDragEnded = { [weak self] in
            self?.dismiss()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { self?.dismiss(); return nil }   // Escape
            return e
        }
    }

    func show(kind: WheelKind, urls: [URL], at point: NSPoint) {
        let spec = WheelBuilder.build(kind: kind, urls: urls)
        if panel == nil { panel = WheelPanel() }
        panel?.present(spec: spec, at: point) { [weak self] item in
            self?.dismiss()
            JobCenter.shared.run(title: item.title, urls: urls, work: item.perform)
        }
    }

    func dismiss() {
        panel?.orderOut(nil)
    }

    func highlightForDemo(_ i: Int) { panel?.demoHighlight(i) }

    /// Renders the wheel's own content view to a PNG (no screen-recording permission needed).
    func snapshot(to url: URL) {
        guard let view = panel?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

final class WheelPanel: NSPanel {
    private let model = WheelViewModel()
    private var dropView: WheelDropView!
    static let size: CGFloat = 400

    init() {
        let s = WheelPanel.size
        super.init(contentRect: NSRect(x: 0, y: 0, width: s, height: s),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true

        dropView = WheelDropView(frame: NSRect(x: 0, y: 0, width: s, height: s), model: model)
        let hosting = NSHostingView(rootView: RadialWheelView(model: model))
        hosting.frame = dropView.bounds
        hosting.autoresizingMask = [.width, .height]
        dropView.addSubview(hosting)
        contentView = dropView
    }

    override var canBecomeKey: Bool { true }

    func demoHighlight(_ i: Int) { model.highlighted = i }

    func present(spec: WheelSpec, at point: NSPoint, onPick: @escaping (WheelItem) -> Void) {
        model.load(spec)
        dropView.onPick = onPick
        let s = WheelPanel.size
        var origin = NSPoint(x: point.x - s / 2, y: point.y - s / 2)
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) ?? NSScreen.main {
            let f = screen.visibleFrame
            origin.x = min(max(origin.x, f.minX), f.maxX - s)
            origin.y = min(max(origin.y, f.minY), f.maxY - s)
        }
        setFrameOrigin(origin)
        orderFrontRegardless()
    }
}
