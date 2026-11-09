import SwiftUI

struct SettingsView: View {
    @ObservedObject private var prefs = Preferences.shared
    @ObservedObject private var tools = ExternalTools.shared
    @ObservedObject private var controlTap = ControlDragTap.shared

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gear") }
            keys.tabItem { Label("Keys", systemImage: "keyboard") }
            toolsTab.tabItem { Label("External Tools", systemImage: "wrench.and.screwdriver") }
            localSend.tabItem { Label("LocalSend", systemImage: "wifi") }
        }
        .frame(width: 480, height: 320)
    }

    private var general: some View {
        Form {
            Picker("Save converted files", selection: $prefs.outputMode) {
                Text("Beside the original").tag(OutputMode.besideOriginal)
                Text("In a folder").tag(OutputMode.folder)
            }
            if prefs.outputMode == .folder {
                HStack {
                    Text(prefs.outputFolder).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose…") {
                        let p = NSOpenPanel()
                        p.canChooseDirectories = true; p.canChooseFiles = false
                        if p.runModal() == .OK, let u = p.url { prefs.outputFolder = u.path }
                    }
                }
            }
            Slider(value: $prefs.imageQuality, in: 0.3...1.0) {
                Text("Image quality \(Int(prefs.imageQuality * 100))%")
            }
            Toggle("Animate the wheel when it opens", isOn: $prefs.animateWheel)
            Toggle("Launch at login", isOn: $prefs.launchAtLogin)
                .disabled(Bundle.main.bundleIdentifier == nil)
            Text("Citrus never uploads your files. Conversions run on this Mac; LocalSend sends files straight to the device you pick, on your own network.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    private var keys: some View {
        Form {
            Picker("Convert wheel", selection: $prefs.convertModifier) { modifierOptions }
            Picker("Tools wheel", selection: $prefs.toolsModifier) { modifierOptions }
            Picker("Actions wheel", selection: $prefs.actionsModifier) { modifierOptions }
            Text("Start dragging a file, tap the key, then drop on a slice. The wheel stays open after you let go of the key. Press Escape or drop in the middle to cancel.")
                .font(.footnote).foregroundStyle(.secondary)
            Picker("Open wheel from the keyboard", selection: $prefs.hotKey) {
                ForEach(HotKeyChoice.allCases) { Text($0.displayName).tag($0) }
            }
            Text("Select files in Finder and press the key: the Convert wheel opens under the cursor. Hold the Tools or Actions key to switch wheels, use the arrow keys to choose, Return to apply and Escape to cancel.")
                .font(.footnote).foregroundStyle(.secondary)
            if prefs.usesControlWheel {
                Toggle("Let ⌃ be held before the drag starts", isOn: $prefs.controlDragTap)
                    .onChange(of: prefs.controlDragTap) { _, on in
                        if on, !ControlDragTap.isTrusted { ControlDragTap.requestTrust() }
                    }
                Text(controlDragFootnote).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var controlDragFootnote: String {
        if !prefs.controlDragTap {
            return "Off: ⌃ pressed before the click opens the context menu, so press ⌃ once the drag is under way. On: Citrus waits to see whether a ⌃ press becomes a drag. Needs Accessibility access."
        }
        if controlTap.isRunning {
            return "On. ⌃-click still opens the context menu, on release."
        }
        return "Waiting for Accessibility access: System Settings › Privacy & Security › Accessibility › Citrus."
    }

    private var modifierOptions: some View {
        ForEach(ModifierChoice.allCases) { Text($0.displayName).tag($0) }
    }

    private var localSend: some View {
        Form {
            TextField("Device name", text: $prefs.localSendAlias, prompt: Text(LocalSend.hostName))
            Toggle("Show this Mac to other devices", isOn: $prefs.localSendVisible)
            TextField("Port", value: $prefs.localSendPort, format: .number.grouping(.never))
                .onSubmit { if !(1024...65535).contains(prefs.localSendPort) { prefs.localSendPort = Int(LocalSend.defaultPort) } }
            Text("Hold the Actions key while dragging and drop on LocalSend to send files to LocalSend on Android, Windows, Linux or iOS over your own network. Citrus never receives files. Turn off showing this Mac to keep it out of other devices' Nearby devices; you can still send. The port is the one the other devices listen on; 53317 is the LocalSend default.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    private var toolsTab: some View {
        Form {
            LabeledContent("ffmpeg") {
                Text(tools.ffmpeg?.path ?? "not found").foregroundStyle(tools.ffmpeg == nil ? .red : .primary)
            }
            TextField("Custom ffmpeg path", text: $prefs.ffmpegPath, prompt: Text("/opt/homebrew/bin/ffmpeg"))
            LabeledContent("pandoc") { Text(tools.pandoc?.path ?? "not found") }
            LabeledContent("unar / unrar") { Text(tools.unar?.path ?? "not found") }
            Button("Re-scan") { tools.scan() }
            Text("ffmpeg unlocks MP3, FLAC, OGG, Opus, WMA, MKV, WebM, AVI and WMV. pandoc unlocks EPUB input and better DOCX/Markdown. unar extracts RAR archives. Install with Homebrew: brew install ffmpeg pandoc unar")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}
