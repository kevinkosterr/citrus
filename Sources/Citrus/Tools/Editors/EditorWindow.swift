import AppKit

extension NSWindow {
    /// Runs `handler` once when the window closes, however that happens: the editor's own buttons,
    /// the red title-bar button or ⌘W. Tool windows resume a continuation from here, so a job never
    /// stays "running" forever and blocks the queue behind it.
    func whenClosed(_ handler: @escaping @MainActor () -> Void) {
        var token: NSObjectProtocol?
        token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: self, queue: .main) { _ in
            if let token { NotificationCenter.default.removeObserver(token) }
            token = nil
            MainActor.assumeIsolated(handler)
        }
    }
}
