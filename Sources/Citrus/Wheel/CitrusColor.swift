import AppKit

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
