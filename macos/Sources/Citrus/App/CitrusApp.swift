import SwiftUI

@main
struct CitrusApp: App {
    init() {
        if CommandLineMode.runIfRequested() { exit(0) }
        guard SingleInstance.claim() else {
            fputs("Citrus is already running.\n", stderr)
            exit(0)
        }
    }

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var tools = ExternalTools.shared

    var body: some Scene {
        MenuBarExtra {
            Text("Citrus \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")")
            Text("Drag a file, hold \(Preferences.shared.convertModifier.displayName), drop.")
            Divider()
            Button("Open Float Shelf") { FloatShelf.shared.show(urls: []) }
            Divider()
            if tools.ffmpeg == nil {
                Text("ffmpeg not found (MP3, FLAC, MKV, WebM…)")
                Button("How to install ffmpeg…") {
                    NSWorkspace.shared.open(URL(string: "https://formulae.brew.sh/formula/ffmpeg")!)
                }
            } else {
                Text("ffmpeg: \(tools.ffmpeg!.path)")
            }
            Button("Re-scan external tools") { tools.scan() }
            Divider()
            SettingsLink { Text("Settings…") }
                .keyboardShortcut(",")
            Button("Quit Citrus") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        } label: {
            Image(nsImage: MenuBarIcon.image)
        }


        Settings {
            SettingsView()
        }
    }
}
