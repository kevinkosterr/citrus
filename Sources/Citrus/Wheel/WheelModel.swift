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
    var tint: NSColor { CitrusColor.highlight }
    var symbol: String {
        switch self {
        case .convert: return "arrow.triangle.2.circlepath"
        case .tools: return "wrench.and.screwdriver"
        case .actions: return "bolt"
        }
    }
}

enum CitrusColor {
    /// #F42937, the citrus red the wheel is tinted with.
    private static let citrus = NSColor(srgbRed: 0.957, green: 0.161, blue: 0.216, alpha: 1)

    /// A very, very light wash of #F42937: the hovered slice and the hub.
    static let highlight = NSColor(name: "CitrusHighlight") { appearance in
        citrus.withAlphaComponent(isDark(appearance) ? 0.12 : 0.07)
    }
    /// Text and symbols drawn on the highlight: #F42937 deepened over light glass, paled over dark glass.
    static let onAccent = NSColor(name: "CitrusOnAccent") { appearance in
        isDark(appearance)
            ? citrus.blended(withFraction: 0.75, of: .white) ?? citrus
            : citrus.blended(withFraction: 0.55, of: .black) ?? citrus
    }

    private static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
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
