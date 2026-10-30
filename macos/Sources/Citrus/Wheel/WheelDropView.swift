import AppKit

/// The drag destination behind the SwiftUI wheel. Maps the cursor to a slice.
final class WheelDropView: NSView {
    private let model: WheelViewModel
    var onPick: ((WheelItem) -> Void)?
    /// Set once a drop (or the drag monitor's fallback) has been handled for this presentation,
    /// so the two paths never run the same slice twice.
    private(set) var didHandleDrop = false

    func reset() { didHandleDrop = false }

    init(frame: NSRect, model: WheelViewModel) {
        self.model = model
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    // MARK: Clicking (nested wheels)

    /// The first click on a window that is not key would otherwise only bring it forward.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard model.clickMode else { return super.mouseUp(with: event) }
        pick(at: convert(event.locationInWindow, from: nil))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas { removeTrackingArea(a) }
        // .activeAlways: Citrus is a background agent, so the wheel is hovered while another app is active.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        guard model.clickMode else { return }
        model.highlighted = sliceIndex(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        if model.clickMode { model.highlighted = nil }
    }

    /// Re-reads the slice under the mouse, after the slices changed under it.
    func refreshHighlightUnderCursor() {
        guard model.clickMode, let window else { return }
        model.highlighted = sliceIndex(at: convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { update(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { update(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { model.highlighted = nil }

    private func update(_ sender: NSDraggingInfo) -> NSDragOperation {
        let p = convert(sender.draggingLocation, from: nil)
        model.highlighted = sliceIndex(at: p)
        guard model.highlighted != nil else { return [] }
        // Answer with an operation the source allows. Modifier keys make AppKit narrow the
        // source's mask (⌘ to .generic/.move, ⌃ to .link), so always answering .copy got the
        // drop rejected on the Tools wheel.
        let allowed = sender.draggingSourceOperationMask
        for op: NSDragOperation in [.copy, .generic, .move, .link] where allowed.contains(op) { return op }
        if !allowed.isEmpty { return NSDragOperation(rawValue: 1 << allowed.rawValue.trailingZeroBitCount) }
        // Nothing left in the mask (Finder offers no .link, so holding ⌃ empties it). AppKit will
        // refuse the drop, but WheelController picks the slice under the cursor itself when the
        // drag monitor sees the mouse go up, so the drop still lands.
        return .generic
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if didHandleDrop { return true }
        return pick(at: convert(sender.draggingLocation, from: nil))
    }

    /// Picks the slice under a point in this view's coordinates. Returns true when an item ran.
    /// Called from AppKit's drop and from WheelController when the drag ends without one.
    @discardableResult
    func pick(at p: NSPoint) -> Bool {
        guard let i = sliceIndex(at: p), i < model.items.count else { return false }
        didHandleDrop = true
        let item = model.items[i]
        if let reason = item.disabledReason {
            JobCenter.shared.notice(title: item.title, message: reason)
            return false
        }
        onPick?(item)
        return true
    }

    /// Picks the slice under the current mouse location, unless a drop was already handled.
    func pickUnderCursor() {
        guard !didHandleDrop, let window else { return }
        let p = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        pick(at: p)
    }

    /// Geometry shared with RadialWheelView: slice 0 is centred at 12 o'clock, going clockwise.
    func sliceIndex(at p: NSPoint) -> Int? {
        let n = model.items.count
        guard n > 0 else { return nil }
        let c = NSPoint(x: bounds.midX, y: bounds.midY)
        let dx = p.x - c.x, dy = p.y - c.y
        let r = hypot(dx, dy)
        guard r >= WheelGeometry.innerRadius, r <= WheelGeometry.outerRadius else { return nil }
        var deg = atan2(dy, dx) * 180 / .pi          // flipped view: clockwise positive, 0 = 3 o'clock
        deg += 90                                     // 0 = 12 o'clock
        let step = 360.0 / Double(n)
        deg += step / 2
        deg = deg.truncatingRemainder(dividingBy: 360)
        if deg < 0 { deg += 360 }
        return Int(deg / step) % n
    }
}

enum WheelGeometry {
    static let outerRadius: CGFloat = 190
    static let innerRadius: CGFloat = 70
}
