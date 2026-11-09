import AppKit
import Combine
import ServiceManagement

enum ModifierChoice: String, CaseIterable, Identifiable {
    case shift, command, control, option
    var id: String { rawValue }
    var flag: NSEvent.ModifierFlags {
        switch self {
        case .shift: return .shift
        case .command: return .command
        case .control: return .control
        case .option: return .option
        }
    }
    var displayName: String {
        switch self {
        case .shift: return "⇧ Shift"
        case .command: return "⌘ Command"
        case .control: return "⌃ Control"
        case .option: return "⌥ Option"
        }
    }
}

enum OutputMode: String, CaseIterable, Identifiable {
    case besideOriginal, folder
    var id: String { rawValue }
}

final class Preferences: ObservableObject {
    static let shared = Preferences()
    private let d = UserDefaults.standard

    @Published var convertModifier: ModifierChoice { didSet { d.set(convertModifier.rawValue, forKey: "convertModifier"); Task { @MainActor in ControlDragTap.shared.sync() } } }
    @Published var toolsModifier: ModifierChoice { didSet { d.set(toolsModifier.rawValue, forKey: "toolsModifier"); Task { @MainActor in ControlDragTap.shared.sync() } } }
    @Published var actionsModifier: ModifierChoice { didSet { d.set(actionsModifier.rawValue, forKey: "actionsModifier"); Task { @MainActor in ControlDragTap.shared.sync() } } }
    /// Hold back a ⌃ mouse-down until it is clearly a click or a drag (needs Accessibility).
    @Published var controlDragTap: Bool { didSet { d.set(controlDragTap, forKey: "controlDragTap"); Task { @MainActor in ControlDragTap.shared.sync() } } }
    @Published var hotKey: HotKeyChoice { didSet { d.set(hotKey.rawValue, forKey: "hotKey"); Task { @MainActor in HotKey.shared.apply(hotKey) } } }
    @Published var outputMode: OutputMode { didSet { d.set(outputMode.rawValue, forKey: "outputMode") } }
    @Published var outputFolder: String { didSet { d.set(outputFolder, forKey: "outputFolder") } }
    @Published var ffmpegPath: String { didSet { d.set(ffmpegPath, forKey: "ffmpegPath"); ExternalTools.shared.scan() } }
    @Published var imageQuality: Double { didSet { d.set(imageQuality, forKey: "imageQuality") } }
    /// Grow the wheel out of the cursor when it appears, instead of showing it at once.
    @Published var animateWheel: Bool { didSet { d.set(animateWheel, forKey: "animateWheel") } }
    /// Open Citrus when you log in. On by default: the first launch registers the login item,
    /// after that the toggle mirrors what macOS reports, so a change made in System Settings sticks.
    @Published var launchAtLogin: Bool { didSet { d.set(launchAtLogin, forKey: "launchAtLogin"); applyLaunchAtLogin() } }
    /// The name other LocalSend apps see; empty means this Mac's name.
    @Published var localSendAlias: String { didSet { d.set(localSendAlias, forKey: "localSendAlias") } }
    /// The port other LocalSend apps listen on (and the one Citrus prefers for its own listener).
    @Published var localSendPort: Int { didSet { d.set(localSendPort, forKey: "localSendPort") } }
    /// Whether this Mac shows up in other LocalSend apps' Nearby devices. Off, Citrus only looks.
    @Published var localSendVisible: Bool { didSet { d.set(localSendVisible, forKey: "localSendVisible") } }
    /// A random id, made once, so peers can tell Citrus apart and Citrus ignores its own announcements.
    let localSendFingerprint: String

    private init() {
        convertModifier = ModifierChoice(rawValue: d.string(forKey: "convertModifier") ?? "") ?? .shift
        toolsModifier = ModifierChoice(rawValue: d.string(forKey: "toolsModifier") ?? "") ?? .command
        actionsModifier = ModifierChoice(rawValue: d.string(forKey: "actionsModifier") ?? "") ?? .control
        controlDragTap = d.bool(forKey: "controlDragTap")
        hotKey = HotKeyChoice(rawValue: d.string(forKey: "hotKey") ?? "") ?? .controlReturn
        outputMode = OutputMode(rawValue: d.string(forKey: "outputMode") ?? "") ?? .besideOriginal
        outputFolder = d.string(forKey: "outputFolder") ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!.path
        ffmpegPath = d.string(forKey: "ffmpegPath") ?? ""
        imageQuality = d.object(forKey: "imageQuality") as? Double ?? 0.85
        animateWheel = d.object(forKey: "animateWheel") as? Bool ?? true
        localSendAlias = d.string(forKey: "localSendAlias") ?? ""
        let port = d.integer(forKey: "localSendPort")
        localSendPort = (1024...65535).contains(port) ? port : Int(LocalSend.defaultPort)
        localSendVisible = d.object(forKey: "localSendVisible") as? Bool ?? true
        if let f = d.string(forKey: "localSendFingerprint"), !f.isEmpty {
            localSendFingerprint = f
        } else {
            localSendFingerprint = LocalSend.randomFingerprint()
            d.set(localSendFingerprint, forKey: "localSendFingerprint")
        }
        if d.object(forKey: "launchAtLogin") == nil {
            launchAtLogin = true
            d.set(true, forKey: "launchAtLogin")
            applyLaunchAtLogin()
        } else {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    /// Register or unregister the login item to match `launchAtLogin`. Only works from an app bundle.
    private func applyLaunchAtLogin() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let service = SMAppService.mainApp
        do {
            if launchAtLogin, service.status != .enabled { try service.register() }
            if !launchAtLogin, service.status == .enabled { try service.unregister() }
        } catch { NSLog("Launch at login: \(error)") }
    }

    /// Whether any wheel is mapped to ⌃, the one key whose press apps treat as a right-click.
    var usesControlWheel: Bool { [convertModifier, toolsModifier, actionsModifier].contains(.control) }

    func wheelKind(for flags: NSEvent.ModifierFlags) -> WheelKind? {
        let f = flags.intersection([.shift, .command, .control, .option])
        if f == convertModifier.flag { return .convert }
        if f == toolsModifier.flag { return .tools }
        if f == actionsModifier.flag { return .actions }
        return nil
    }
}
