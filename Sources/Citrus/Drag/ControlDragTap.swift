import AppKit
import ApplicationServices

/// Lets a drag start while ⌃ is already held, without losing ⌃-click.
///
/// macOS apps open the context menu on a ⌃ mouse-down, so once ⌃ is held no drag can begin and
/// the Actions wheel never gets a chance. With Accessibility granted, an event tap holds back a
/// ⌃ mouse-down. If the mouse then moves, the press is replayed without ⌃ so the app under the
/// cursor starts an ordinary drag (the wheel follows, since ⌃ is still physically down). If the
/// button is released in place, the original ⌃ press and the release are replayed and the
/// context menu opens as usual, just on mouse-up instead of mouse-down.
///
/// Only the ⌃ key is treated this way, and only while a wheel is mapped to it.
@MainActor
final class ControlDragTap: ObservableObject {
    static let shared = ControlDragTap()

    private var tap: CFMachPort? { didSet { isRunning = tap != nil } }
    private var source: CFRunLoopSource?
    private var retry: Timer?

    /// The held-back ⌃ mouse-down, waiting to learn whether this is a click or a drag.
    private var pending: CGEvent?
    private var pendingPoint = CGPoint.zero
    /// True after a press was replayed as a drag; events pass untouched until the button goes up.
    private var dragging = false

    /// Stamped on every event we post, so the tap lets them through on their second pass.
    private static let marker: Int64 = 0x504C_554D   // "CITRUS"
    private static let dragThreshold: CGFloat = 4

    @Published private(set) var isRunning = false
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Asks macOS to show the Accessibility prompt for this app.
    static func requestTrust() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    /// Starts or stops the tap to match the preference and the current permission state.
    /// While the preference is on but permission is missing, re-checks every couple of seconds
    /// so granting it in System Settings takes effect without a relaunch.
    func sync() {
        let wanted = Preferences.shared.controlDragTap && Preferences.shared.usesControlWheel
        if !wanted {
            stop()
            retry?.invalidate(); retry = nil
            return
        }
        if isRunning { return }
        if ControlDragTap.isTrusted {
            retry?.invalidate(); retry = nil
            start()
        } else if retry == nil {
            NSLog("ControlDragTap: waiting for Accessibility access")
            ControlDragTap.requestTrust()
            retry = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.sync() }
            }
        }
    }

    private func start() {
        let mask: CGEventMask = (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
        let info = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: controlDragTapCallback, userInfo: info) else {
            NSLog("ControlDragTap: could not create event tap")
            return
        }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        NSLog("ControlDragTap: running")
    }

    private func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        source = nil
        tap = nil
        pending = nil
        dragging = false
    }

    // MARK: - Event handling

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        default: break
        }
        if event.getIntegerValueField(.eventSourceUserData) == ControlDragTap.marker {
            return Unmanaged.passUnretained(event)   // one of ours on its second pass
        }
        switch type {
        case .leftMouseDown:
            dragging = false
            guard pending == nil, event.flags.contains(.maskControl),
                  Preferences.shared.wheelKind(for: NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))) != nil
            else { return Unmanaged.passUnretained(event) }
            pending = event.copy()
            pendingPoint = event.location
            NSLog("ControlDragTap: holding ⌃ mouse-down at %@", NSStringFromPoint(pendingPoint))
            return nil
        case .leftMouseDragged:
            guard let held = pending else { return Unmanaged.passUnretained(event) }
            let p = event.location
            if hypot(p.x - pendingPoint.x, p.y - pendingPoint.y) < ControlDragTap.dragThreshold { return nil }
            // It is a drag: replay the press without ⌃ so the app starts dragging instead of
            // opening its menu, then let the movement through.
            pending = nil
            dragging = true
            NSLog("ControlDragTap: replaying press as a drag")
            held.flags.remove(.maskControl)
            post(held)
            return Unmanaged.passUnretained(event)
        case .leftMouseUp:
            if let held = pending {
                // A click after all: replay the ⌃ press, then the release, so the context menu opens.
                pending = nil
                NSLog("ControlDragTap: replaying press as a ⌃-click")
                post(held)
                post(event.copy())
                return nil
            }
            dragging = false
            return Unmanaged.passUnretained(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func post(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: ControlDragTap.marker)
        event.post(tap: .cghidEventTap)
    }
}

private func controlDragTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                    userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<ControlDragTap>.fromOpaque(userInfo).takeUnretainedValue()
    // The tap's run-loop source lives on the main run loop, so this already runs on the main thread.
    return MainActor.assumeIsolated { tap.handle(type: type, event: event) }
}
