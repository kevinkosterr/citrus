import AppKit

/// The Actions wheel: things to do with files that aren't conversions. Works on folders and mixed selections.
enum ActionRegistry {
    static func wheelItems(for urls: [URL]) -> [WheelItem] {
        [
            WheelItem(id: "airdrop", title: "AirDrop", symbol: "airplayaudio") { urls in
                await MainActor.run {
                    guard let svc = NSSharingService(named: .sendViaAirDrop), svc.canPerform(withItems: urls) else {
                        JobCenter.shared.notice(title: "AirDrop", message: "AirDrop isn't available right now."); return
                    }
                    svc.perform(withItems: urls)
                }
            },
            WheelItem(id: "localsend", title: "LocalSend", subtitle: "nearby", symbol: "wifi",
                      nested: LocalSendWheel.devices(for:), onClose: LocalSendWheel.stop) { _ in },
            WheelItem(id: "float", title: "Float", subtitle: "shelf", symbol: "tray.and.arrow.down") { urls in
                await MainActor.run { FloatShelf.shared.show(urls: urls) }
            },
            WheelItem(id: "copy", title: "Copy", symbol: "doc.on.doc") { urls in
                await MainActor.run {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.writeObjects(urls as [NSURL])
                }
            },
            WheelItem(id: "move", title: "Move…", symbol: "folder.badge.plus") { urls in
                let dest: URL? = await MainActor.run {
                    let p = NSOpenPanel()
                    p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
                    p.prompt = "Move Here"; p.message = "Move \(urls.count) item\(urls.count == 1 ? "" : "s") to…"
                    NSApp.activate(ignoringOtherApps: true)
                    return p.runModal() == .OK ? p.url : nil
                }
                guard let dest else { return }
                for u in urls {
                    let target = OutputLocation.unique(in: dest, base: u.deletingPathExtension().lastPathComponent, ext: u.pathExtension)
                    try FileManager.default.moveItem(at: u, to: target)
                }
            },
            WheelItem(id: "path", title: "Copy Path", symbol: "text.quote") { urls in
                await MainActor.run {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
                }
            },
            WheelItem(id: "terminal", title: "Terminal", symbol: "terminal") { urls in
                let dir = urls[0].isDirectory ? urls[0] : urls[0].deletingLastPathComponent()
                await MainActor.run {
                    let term = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = true
                    if let term { NSWorkspace.shared.open([dir], withApplicationAt: term, configuration: cfg) }
                }
            },
            WheelItem(id: "reveal", title: "Reveal", symbol: "magnifyingglass") { urls in
                await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            },
            WheelItem(id: "trash", title: "Trash", symbol: "trash") { urls in
                for u in urls { try FileManager.default.trashItem(at: u, resultingItemURL: nil) }
            },
        ]
    }
}
