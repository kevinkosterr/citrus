import SwiftUI

struct SettingsView: View {
    @ObservedObject private var prefs = Preferences.shared
    @ObservedObject private var tools = ExternalTools.shared

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gear") }
            keys.tabItem { Label("Keys", systemImage: "keyboard") }
            toolsTab.tabItem { Label("External Tools", systemImage: "wrench.and.screwdriver") }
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
            Toggle("Launch at login", isOn: $prefs.launchAtLogin)
                .disabled(Bundle.main.bundleIdentifier == nil)
            Text("Citrus never uploads your files. Every conversion runs on this Mac.")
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
        }
        .formStyle(.grouped)
    }

    private var modifierOptions: some View {
        ForEach(ModifierChoice.allCases) { Text($0.displayName).tag($0) }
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
