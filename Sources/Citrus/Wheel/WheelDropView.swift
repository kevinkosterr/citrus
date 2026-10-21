import AppKit

/// The drag destination behind the SwiftUI wheel. Maps the cursor to a slice.
final class WheelDropView: NSView {
    private let model: WheelViewModel
    var onPick: ((WheelItem) -> Void)?

    init(frame: NSRect, model: WheelViewModel) {
        self.model = model
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { update(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { update(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { model.highlighted = nil }

    private func update(_ sender: NSDraggingInfo) -> NSDragOperation {
        let p = convert(sender.draggingLocation, from: nil)
        model.highlighted = sliceIndex(at: p)
        guard model.highlighted != nil else { return [] }
        // Answer with an operation the source allows. Holding ⌘ makes AppKit narrow the source's
        // mask to .move, so always answering .copy got the drop rejected on the Tools wheel.
        let allowed = sender.draggingSourceOperationMask
        for op: NSDragOperation in [.copy, .generic, .move, .link] where allowed.contains(op) { return op }
        return allowed.isEmpty ? [] : NSDragOperation(rawValue: 1 << allowed.rawValue.trailingZeroBitCount)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let p = convert(sender.draggingLocation, from: nil)
        guard let i = sliceIndex(at: p), i < model.items.count else { return false }
        let item = model.items[i]
        if let reason = item.disabledReason {
            JobCenter.shared.notice(title: item.title, message: reason)
            return false
        }
        onPick?(item)
        return true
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
