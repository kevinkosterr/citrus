import AppKit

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
