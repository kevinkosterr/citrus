import AppKit

enum WheelKind: String {
    case convert, tools, actions

    var title: String {
        switch self {
        case .convert: return "Convert"
        case .tools: return "Tools"
        case .actions: return "Actions"
        }
    }
    /// The wheels are told apart by their hub label, not by colour: the accent is always citrus.
    var tint: NSColor { CitrusColor.accent }
    var symbol: String {
        switch self {
        case .convert: return "arrow.triangle.2.circlepath"
        case .tools: return "wrench.and.screwdriver"
        case .actions: return "bolt"
        }
    }
}

enum CitrusColor {
    /// Muted citrus accent that adapts to the system appearance: deeper in light mode, lighter in dark mode so it stays legible on the material ring. Kept low in saturation so it reads as a tint rather than a highlighter.
    static let accent = NSColor(name: "CitrusAccent") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.56, green: 0.42, blue: 0.66, alpha: 1)
            : NSColor(red: 0.45, green: 0.30, blue: 0.55, alpha: 1)
    }
}

/// One slice of a wheel.
struct WheelItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let symbol: String
    /// nil = available; otherwise a short reason the slice is greyed out.
    let disabledReason: String?
    let perform: ([URL]) async throws -> Void

    init(id: String, title: String, subtitle: String? = nil, symbol: String, disabledReason: String? = nil, perform: @escaping ([URL]) async throws -> Void) {
        self.id = id; self.title = title; self.subtitle = subtitle; self.symbol = symbol
        self.disabledReason = disabledReason; self.perform = perform
    }
}

struct WheelSpec {
    let kind: WheelKind
    let items: [WheelItem]
    let urls: [URL]
}

enum WheelBuilder {
    static func build(kind: WheelKind, urls: [URL]) -> WheelSpec {
        let items: [WheelItem]
        switch kind {
        case .convert: items = ConverterRegistry.wheelItems(for: urls)
        case .tools: items = ToolRegistry.wheelItems(for: urls)
        case .actions: items = ActionRegistry.wheelItems(for: urls)
        }
        return WheelSpec(kind: kind, items: items, urls: urls)
    }
}
