import AppKit
import SwiftUI

/// Owns the radial overlay panel and connects it to the drag monitor.
@MainActor
final class WheelController {
    static let shared = WheelController()

    private var panel: WheelPanel?
    private var keyMonitor: Any?
    /// The nested wheel that is open, if any: the slice that opened it and the task feeding it.
    private struct Nested { let item: WheelItem; let task: Task<Void, Never>; let resignObserver: Any }
    private var nested: Nested?
    private static let searchTimeout: Duration = .seconds(6)

    func install() {
        DragMonitor.shared.onWheelRequested = { [weak self] kind, urls, point in
            self?.show(kind: kind, urls: urls, at: point)
        }
        DragMonitor.shared.onDragEnded = { [weak self] in
            // Some modifier keys leave the source's operation mask empty (⌃ narrows it to .link,
            // which Finder never offers), so AppKit refuses the drop and performDragOperation is
            // never called. The monitor saw the mouse go up, so pick the slice ourselves.
            self?.panel?.pickUnderCursorIfVisible()
            // That pick may just have opened a nested wheel, which stays up to be clicked.
            if self?.nested == nil { self?.dismiss() }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { self?.dismiss(); return nil }   // Escape
            return e
        }
    }

    func show(kind: WheelKind, urls: [URL], at point: NSPoint, keyboard: Bool = false) {
        NSLog("Wheel: showing %@ for %d item(s)", String(describing: kind), urls.count)
        closeNested()   // a new drag can start while a device wheel is still up
        let spec = WheelBuilder.build(kind: kind, urls: urls)
        if panel == nil {
            let p = WheelPanel()
            p.onClose = { [weak self] in self?.closeNested() }
            panel = p
        }
        panel?.present(spec: spec, at: point, keyboard: keyboard) { [weak self] item in
            self?.pick(item, urls: urls)
        }
        panel?.onSwitch = { [weak self] newKind in
            self?.show(kind: newKind, urls: urls, at: point, keyboard: keyboard)
        }
    }

    private func pick(_ item: WheelItem, urls: [URL]) {
        if let nested = item.nested {
            openNested(item, stream: nested(urls), urls: urls)
        } else {
            dismiss()
            JobCenter.shared.run(title: item.title, urls: urls, work: item.perform)
        }
    }

    /// Keeps the panel where it is and turns it into the wheel `stream` describes. It is
    /// clicked (the drag is over) or driven by the keyboard, and closes on Escape, on a click
    /// anywhere else, or when another window takes the keyboard.
    private func openNested(_ item: WheelItem, stream: AsyncStream<[WheelItem]>, urls: [URL], kind: WheelKind = .devices) {
        guard let panel else { return }
        closeNested()
        panel.swap(spec: WheelSpec(kind: kind, items: [], urls: urls)) { [weak self] picked in
            self?.pick(picked, urls: urls)
        }
        panel.model.clickMode = true
        panel.model.keyboardMode = true
        panel.model.hubStatus = "Searching…"
        panel.acceptsMouseMovedEvents = true
        panel.makeKeyAndOrderFront(nil)
        // The drop that opened this wheel may still be handing focus back to Finder; a resign in
        // that first moment is not the user clicking away, so take the keyboard again instead.
        let openedAt = Date()
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak panel] _ in
            guard let panel, panel.isVisible else { return }
            if Date().timeIntervalSince(openedAt) < 0.5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if panel.isVisible { panel.makeKeyAndOrderFront(nil) } }
            } else {
                panel.orderOut(nil)
            }
        }
        let task = Task { @MainActor [weak self, weak panel] in
            let watchdog = Task { @MainActor [weak panel] in
                try? await Task.sleep(for: WheelController.searchTimeout)
                if let panel, panel.model.items.isEmpty { panel.model.hubStatus = "No devices found" }
            }
            for await items in stream {
                guard let panel, self?.nested != nil else { break }
                panel.model.replaceItems(items)
                panel.model.hubStatus = items.isEmpty ? "Searching…" : nil
                panel.refreshHighlightUnderCursor()
            }
            watchdog.cancel()
        }
        nested = Nested(item: item, task: task, resignObserver: observer)
    }

    /// Tears the nested wheel down: once, from whichever path closed the panel.
    private func closeNested() {
        guard let n = nested else { return }
        nested = nil
        n.task.cancel()
        NotificationCenter.default.removeObserver(n.resignObserver)
        panel?.acceptsMouseMovedEvents = false
        panel?.model.clickMode = false
        panel?.model.hubStatus = nil
        n.item.onClose?()
    }

    func openNestedForTesting(_ item: WheelItem, urls: [URL]) {
        guard let nested = item.nested else { return }
        openNested(item, stream: nested(urls), urls: urls)
    }
    /// The nested wheel's slice ids, nil when none is open.
    var demoNestedItemIDs: [String]? { nested == nil ? nil : panel?.model.items.map(\.id) }

    /// Opens the Actions wheel, then a device wheel with made-up slices (used by `--demo … devices`).
    func showDevicesForDemo(urls: [URL], items: [WheelItem], at point: NSPoint) {
        show(kind: .actions, urls: urls, at: point)
        let demo = WheelItem(id: "demo", title: "Demo", symbol: "wifi") { _ in }
        openNested(demo, stream: AsyncStream { c in c.yield(items); c.finish() }, urls: urls)
    }

    /// Opens the Convert wheel for the files selected in Finder, driven by the keyboard.
    func showForKeyboard() {
        let urls = FinderSelection.urls()
        guard !urls.isEmpty else {
            JobCenter.shared.notice(title: "Nothing selected", message: "Select one or more files in Finder, then press the key again.")
            return
        }
        show(kind: .convert, urls: urls, at: NSEvent.mouseLocation, keyboard: true)
    }

    func dismiss() {
        panel?.orderOut(nil)
    }

    func highlightForDemo(_ i: Int) { panel?.demoHighlight(i) }

    /// Feeds one key press to the wheel as if typed (used by `--demo` with CITRUS_DEMO_KEYS).
    func sendKeyForDemo(_ keyCode: UInt16) {
        guard let panel, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode) else { return }
        panel.keyDown(with: e)
    }

    var demoHighlighted: Int? { panel?.model.highlighted }

    /// Swaps the glass backdrop for one that renders offscreen; call before `snapshot(to:)`.
    func prepareForSnapshot() { panel?.model.snapshotting = true }

    /// Renders the wheel's own content view to a PNG (no screen-recording permission needed).
    func snapshot(to url: URL) {
        guard let view = panel?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

final class WheelPanel: NSPanel {
    let model = WheelViewModel()
    private var dropView: WheelDropView!
    static let size: CGFloat = 400
    private var onPick: ((WheelItem) -> Void)?
    /// Called when the user holds another wheel's modifier while the wheel is keyboard-driven.
    var onSwitch: ((WheelKind) -> Void)?
    /// Called whenever the panel goes away, whatever closed it.
    var onClose: (() -> Void)?

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        // A wheel closed while growing must not leave the next one without a shadow.
        growGeneration += 1
        model.revealed = true
        hasShadow = true
        onClose?()
    }

    init() {
        let s = WheelPanel.size
        super.init(contentRect: NSRect(x: 0, y: 0, width: s, height: s),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true

        dropView = WheelDropView(frame: NSRect(x: 0, y: 0, width: s, height: s), model: model)
        let hosting = PassThroughHostingView(rootView: RadialWheelView(model: model))
        hosting.frame = dropView.bounds
        hosting.autoresizingMask = [.width, .height]
        // Explicitly clear layers so nothing paints the square around the round wheel.
        for v in [dropView!, hosting] as [NSView] {
            v.wantsLayer = true
            v.layer?.backgroundColor = .clear
            v.layer?.isOpaque = false
        }
        dropView.addSubview(hosting)
        contentView = dropView
    }

    override var canBecomeKey: Bool { true }

    func demoHighlight(_ i: Int) { model.highlighted = i }

    func refreshHighlightUnderCursor() { dropView.refreshHighlightUnderCursor() }

    func pickUnderCursorIfVisible() {
        guard isVisible else { return }
        dropView.pickUnderCursor()
    }

    func present(spec: WheelSpec, at point: NSPoint, keyboard: Bool = false, onPick: @escaping (WheelItem) -> Void) {
        model.load(spec)
        model.keyboardMode = keyboard
        self.onPick = onPick
        dropView.reset()
        dropView.onPick = onPick
        let s = WheelPanel.size
        var origin = NSPoint(x: point.x - s / 2, y: point.y - s / 2)
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) ?? NSScreen.main {
            let f = screen.visibleFrame
            origin.x = min(max(origin.x, f.minX), f.maxX - s)
            origin.y = min(max(origin.y, f.minY), f.maxY - s)
        }
        setFrameOrigin(origin)
        // Only a wheel that was not already up grows in; switching wheels swaps in place.
        let grow = !isVisible && Preferences.shared.animateWheel
        if grow { model.revealed = false; hasShadow = false }
        if keyboard {
            model.highlighted = model.items.firstIndex { $0.disabledReason == nil } ?? 0
            makeKeyAndOrderFront(nil)
        } else {
            orderFrontRegardless()
        }
        if grow { growIn() } else { invalidateShadow() }
    }

    private var growGeneration = 0

    /// Lets the hidden wheel render once, then springs it to full size. The window shadow is cast
    /// from the content's alpha when it is computed, so it is held back until the wheel is grown.
    private func growIn() {
        growGeneration += 1
        let generation = growGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == self.growGeneration else { return }
            self.model.revealed = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, generation == self.growGeneration, self.isVisible else { return }
                self.hasShadow = true
                self.invalidateShadow()
            }
        }
    }

    /// Replaces the slices in place, for a nested wheel. The drop view is not reset: the drag
    /// that opened the first wheel was handled, and must not pick again when it ends.
    func swap(spec: WheelSpec, onPick: @escaping (WheelItem) -> Void) {
        model.load(spec)
        self.onPick = onPick
        dropView.onPick = onPick
        invalidateShadow()
    }

    // MARK: Keyboard driving

    override func keyDown(with event: NSEvent) {
        guard model.keyboardMode else { return super.keyDown(with: event) }
        let n = model.items.count
        switch event.keyCode {
        case 123, 126: step(-1)                       // ← ↑
        case 124, 125: step(+1)                       // → ↓
        case 36, 76:                                  // Return, Enter
            guard let i = model.highlighted, i < n else { return }
            let item = model.items[i]
            if let reason = item.disabledReason { JobCenter.shared.notice(title: item.title, message: reason); return }
            onPick?(item)
        case 53: orderOut(nil)                        // Escape
        case 48 where model.kind != .devices: onSwitch?(nextKind(forward: !event.modifierFlags.contains(.shift)))   // Tab cycles wheels
        default: super.keyDown(with: event)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        guard model.keyboardMode, model.kind != .devices, let kind = Preferences.shared.wheelKind(for: event.modifierFlags), kind != model.kind else { return super.flagsChanged(with: event) }
        onSwitch?(kind)
    }

    private func step(_ delta: Int) {
        let n = model.items.count
        guard n > 0 else { return }
        model.highlighted = ((model.highlighted ?? 0) + delta + n) % n
    }

    private func nextKind(forward: Bool) -> WheelKind {
        let all: [WheelKind] = [.convert, .tools, .actions]
        let i = all.firstIndex(of: model.kind) ?? 0
        return all[(i + (forward ? 1 : all.count - 1)) % all.count]
    }
}

/// Lets clicks fall through to the drop view underneath. SwiftUI's `allowsHitTesting(false)`
/// only stops SwiftUI gestures; AppKit still routes mouse events to the hosting view.
final class PassThroughHostingView<V: View>: NSHostingView<V> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
