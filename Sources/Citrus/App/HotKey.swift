import AppKit
import Carbon.HIToolbox

/// Which key opens the wheel for the files selected in Finder.
enum HotKeyChoice: String, CaseIterable, Identifiable {
    case controlReturn, optionReturn, commandShiftReturn, off
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .controlReturn: return "⌃ Return"
        case .optionReturn: return "⌥ Return"
        case .commandShiftReturn: return "⇧⌘ Return"
        case .off: return "Off"
        }
    }
    var carbonModifiers: UInt32 {
        switch self {
        case .controlReturn: return UInt32(controlKey)
        case .optionReturn: return UInt32(optionKey)
        case .commandShiftReturn: return UInt32(cmdKey | shiftKey)
        case .off: return 0
        }
    }
}

/// A system-wide hotkey through Carbon's RegisterEventHotKey, which needs no Accessibility or
/// Input Monitoring permission.
@MainActor
final class HotKey {
    static let shared = HotKey()
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var onPress: (() -> Void)?

    func apply(_ choice: HotKeyChoice) {
        if let ref { UnregisterEventHotKey(ref); self.ref = nil }
        guard choice != .off else { return }
        if handler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetEventDispatcherTarget(), { _, _, _ in
                DispatchQueue.main.async { HotKey.shared.onPress?() }
                return noErr
            }, 1, &type, nil, &handler)
        }
        let id = EventHotKeyID(signature: OSType(0x504C_554D) /* CITRUS */, id: 1)
        RegisterEventHotKey(UInt32(kVK_Return), choice.carbonModifiers, id, GetEventDispatcherTarget(), 0, &ref)
    }
}

/// What is selected in the frontmost Finder window, via Apple events (Finder asks for
/// Automation permission the first time).
enum FinderSelection {
    @MainActor
    static func urls() -> [URL] {
        let script = NSAppleScript(source: """
        tell application "Finder"
            set out to ""
            repeat with f in (get selection)
                set out to out & POSIX path of (f as alias) & linefeed
            end repeat
            return out
        end tell
        """)
        var error: NSDictionary?
        guard let result = script?.executeAndReturnError(&error), let text = result.stringValue else {
            if let error { NSLog("Finder selection: \(error)") }
            return []
        }
        return text.split(separator: "\n").map { String($0) }.filter { !$0.isEmpty }.map { path in
            URL(fileURLWithPath: path.hasSuffix("/") ? String(path.dropLast()) : path)
        }
    }
}
