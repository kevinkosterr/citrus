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
    var tint: NSColor {
        switch self {
        case .convert: return NSColor(red: 0.55, green: 0.27, blue: 0.68, alpha: 1)   // citrus
        case .tools: return NSColor(red: 0.20, green: 0.52, blue: 0.62, alpha: 1)     // teal
        case .actions: return NSColor(red: 0.85, green: 0.45, blue: 0.25, alpha: 1)   // amber
        }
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
