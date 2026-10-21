import AppKit
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Behave as a menu-bar agent even when launched outside a bundle (swift run).
        NSApp.setActivationPolicy(.accessory)
        ExternalTools.shared.scan()
        WheelController.shared.install()
        DragMonitor.shared.start()
        HotKey.shared.onPress = { WheelController.shared.showForKeyboard() }
        HotKey.shared.apply(Preferences.shared.hotKey)
        ControlDragTap.shared.sync()
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
