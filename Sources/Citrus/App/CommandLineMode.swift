import AppKit

/// Headless usage: `Citrus --convert <format> <file>…`, `Citrus --tool <id> <file>…`, `Citrus --list <file>`.
/// Handy for scripts and for testing without a mouse.
enum CommandLineMode {
    static func runIfRequested() -> Bool {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first, cmd.hasPrefix("--") || cmd == "-h" else { return false }
        switch cmd {
        case "--help", "-h":
            print(usage); exit(0)
        case "--list":
            guard args.count >= 2 else { print(usage); exit(2) }
            let url = URL(fileURLWithPath: args[1])
            ExternalTools.shared.scan()
            print("Kind: \(url.fileKind.title)")
            for kind in [WheelKind.convert, .tools, .actions] {
                let items = WheelBuilder.build(kind: kind, urls: [url]).items
                print("\(kind.title): " + items.map { $0.id + ($0.disabledReason == nil ? "" : " (unavailable)") }.joined(separator: ", "))
            }
            exit(0)
        case "--convert", "--tool":
            guard args.count >= 3 else { print(usage); exit(2) }
            let id = args[1]
            let urls = args.dropFirst(2).map { URL(fileURLWithPath: $0) }
            ExternalTools.shared.scan()
            let kind: WheelKind = cmd == "--convert" ? .convert : .tools
            guard let item = WheelBuilder.build(kind: kind, urls: urls).items.first(where: { $0.id == id }) else {
                fputs("No \(kind.title.lowercased()) item '\(id)' for these files. Try --list.\n", stderr); exit(1)
            }
            if let r = item.disabledReason { fputs("Unavailable: \(r)\n", stderr); exit(1) }
            Task {
                do {
                    try await item.perform(urls)
                    print("Done: \(item.title)")
                    exit(0)
                } catch {
                    fputs("Failed: \(error.localizedDescription)\n", stderr)
                    exit(1)
                }
            }
            RunLoop.main.run()
            return true
        case "--demo":
            // Launch normally, then show a wheel in the middle of the screen for screenshots.
            guard args.count >= 2 else { print(usage); exit(2) }
            let url = URL(fileURLWithPath: args[1])
            let kind = WheelKind(rawValue: args.count > 2 ? args[2] : "convert") ?? .convert
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if let a = ProcessInfo.processInfo.environment["CITRUS_APPEARANCE"] {
                    NSApp.appearance = NSAppearance(named: a == "light" ? .aqua : .darkAqua)
                }
                // Prefer the sharpest display so screenshots come out at 2x.
                let screen = (NSScreen.screens.max { $0.backingScaleFactor < $1.backingScaleFactor } ?? NSScreen.main!).frame
                let keyboard = ProcessInfo.processInfo.environment["CITRUS_DEMO_KEYS"] != nil
                WheelController.shared.show(kind: kind, urls: [url], at: NSPoint(x: screen.midX, y: screen.midY), keyboard: keyboard)
                if keyboard {
                    // Walk the wheel with synthetic key presses: → → then ⇥ to the next wheel, then →.
                    for code: UInt16 in [124, 124, 48, 124] { WheelController.shared.sendKeyForDemo(code) }
                } else {
                    WheelController.shared.highlightForDemo(0)
                }
                if args.count > 3 {
                    let snap = URL(fileURLWithPath: args[3])
                    WheelController.shared.prepareForSnapshot()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        WheelController.shared.snapshot(to: snap)
                        exit(0)
                    }
                }
            }
            return false
        case "--demo-background":
            // Launch normally, open the background editor on a photo, snapshot it, then apply and quit.
            guard args.count >= 2 else { print(usage); exit(2) }
            let url = URL(fileURLWithPath: args[1])
            let snap = args.count > 2 ? URL(fileURLWithPath: args[2]) : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if let a = ProcessInfo.processInfo.environment["CITRUS_APPEARANCE"] {
                    NSApp.appearance = NSAppearance(named: a == "light" ? .aqua : .darkAqua)
                }
                Task { @MainActor in
                    do { try await BackgroundWindow.run([url]); print("Done: Add background"); exit(0) }
                    catch { fputs("Failed: \(error.localizedDescription)\n", stderr); exit(1) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    guard let editor = BackgroundWindow.current else { fputs("Editor did not open\n", stderr); exit(1) }
                    if let preset = ProcessInfo.processInfo.environment["CITRUS_BACKGROUND"] {
                        editor.model.settings = BackgroundSettings.demoPreset(preset)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        if let snap, let view = editor.window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: snap)
                        }
                        if let e = editor.model.error { fputs("Editor: \(e)\n", stderr) }
                        editor.apply()
                    }
                }
            }
            return false
        case "--demo-hud":
            // Launch normally, then show the job toast with sample rows for screenshots.
            let snap = args.count > 1 ? URL(fileURLWithPath: args[1]) : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if let a = ProcessInfo.processInfo.environment["CITRUS_APPEARANCE"] {
                    NSApp.appearance = NSAppearance(named: a == "light" ? .aqua : .darkAqua)
                }
                JobCenter.shared.demo(snapshot: snap)
            }
            return false
        default:
            return false
        }
    }

    static let usage = """
    Citrus – drag-and-drop file converter for macOS

      Citrus                      launch the menu-bar app
      Citrus --list <file>        show what the wheels would offer for a file
      Citrus --convert <fmt> <file>…   e.g. --convert png photo.heic
      Citrus --tool <id> <file>…       e.g. --tool compress clip.mp4
      Citrus --demo <file> [convert|tools|actions] [snapshot.png]   show a wheel on screen (for screenshots)
      Citrus --demo-hud [snapshot.png]   show the job toast with sample rows (for screenshots)
      Citrus --demo-background <image> [snapshot.png]   open the Add background editor, snapshot it, apply
                                  CITRUS_BACKGROUND=color|gradient|blur|cutout|clear picks a preset
    """
}
