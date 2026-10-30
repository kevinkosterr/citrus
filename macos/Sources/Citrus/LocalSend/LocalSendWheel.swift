import AppKit

/// Turns discovered devices into wheel slices. The slice's job sends the files.
enum LocalSendWheel {
    static func devices(for urls: [URL]) -> AsyncStream<[WheelItem]> {
        AsyncStream { continuation in
            let task = Task {
                for await devices in await DeviceDiscovery.shared.start() {
                    continuation.yield(devices.map { item(for: $0) })
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func stop() { Task { await DeviceDiscovery.shared.stop() } }

    static func item(for device: LocalSendDevice) -> WheelItem {
        WheelItem(id: device.id, title: device.alias, subtitle: device.info.deviceModel,
                  symbol: (device.info.deviceType ?? .desktop).symbol) { urls in
            try await LocalSendClient.send(urls, to: device, pin: {
                await MainActor.run {
                    PasswordPrompt.ask(title: "PIN for \(device.alias)", message: "\(device.alias) asks for the PIN shown in its LocalSend settings.", placeholder: "PIN")
                }
            }, progress: { JobCenter.progress($0) })
        }
    }

    /// Four made-up devices for `--demo … devices` screenshots.
    static func demoItems() -> [WheelItem] {
        [("Pixel 8", "Google", LocalSend.DeviceType.mobile), ("Studio PC", "Windows", .desktop), ("Mum's iPad", "iPad", .mobile), ("NAS", "Linux", .server)]
            .enumerated().map { i, d in
                item(for: LocalSendDevice(host: "10.0.0.\(i + 2)", port: LocalSend.defaultPort, scheme: "https",
                                          info: .init(alias: d.0, deviceModel: d.1, deviceType: d.2, fingerprint: "demo-\(i)")))
            }
    }
}
