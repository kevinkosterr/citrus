import Foundation

/// Finds LocalSend devices: announces on multicast, listens for replies and other apps'
/// announcements, and falls back to knocking on every address of the subnet.
actor DeviceDiscovery {
    static let shared = DeviceDiscovery()

    /// Tests keep discovery on loopback: no multicast, no subnet knocking.
    private var multicastEnabled = true
    private var scanEnabled = true
    func setLoopbackOnly() { multicastEnabled = false; scanEnabled = false }

    private var server: HTTPServer?
    private var socket: MulticastSocket?
    private var devices: [String: LocalSendDevice] = [:]
    private var continuation: AsyncStream<[LocalSendDevice]>.Continuation?
    private var tasks: [Task<Void, Never>] = []
    private let scanSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 1.5
        c.timeoutIntervalForResource = 3
        c.waitsForConnectivity = false
        return URLSession(configuration: c, delegate: TrustAnyCertificate(), delegateQueue: nil)
    }()

    var listenerPort: UInt16 { get async { await server?.actualPort ?? 0 } }
    var current: [LocalSendDevice] { sorted() }

    /// Starts everything and streams the full, sorted device list on every change.
    /// Only one consumer at a time; `stop()` ends the stream.
    func start() async -> AsyncStream<[LocalSendDevice]> {
        await stop()
        let (stream, cont) = AsyncStream<[LocalSendDevice]>.makeStream()
        continuation = cont
        devices = [:]
        // Hidden: no listener and no announcement, the two ways peers learn about us.
        let visible = Preferences.shared.localSendVisible

        if visible {
            let s = HTTPServer(port: UInt16(Preferences.shared.localSendPort), handler: LocalSendRoutes.handler(
                onRegister: { [weak self] info, host in Task { await self?.found(info, host: host, port: nil, scheme: nil) } },
                port: { [weak self] in self?.portSync ?? 0 }))
            do { try await s.start(); server = s; portSync = await s.actualPort } catch { NSLog("LocalSend: listener failed: \(error)") }
        } else {
            portSync = 0
        }

        if multicastEnabled { startMulticast(announce: visible) }
        if scanEnabled {
            // Hidden, nobody answers an announcement, so always scan.
            tasks.append(Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                if visible, await !self.devices.isEmpty { return }
                await self.scanSubnets(register: visible)
            })
        }
        return stream
    }

    /// Port of our own listener, readable from the server's queue.
    private nonisolated(unsafe) var portSync: UInt16 = 0

    func stop() async {
        for t in tasks { t.cancel() }
        tasks = []
        socket?.stop(); socket = nil
        await server?.stop(); server = nil
        continuation?.finish(); continuation = nil
    }

    // MARK: Multicast

    private func startMulticast(announce: Bool) {
        do {
            let sock = try MulticastSocket()
            sock.start { [weak self] data, host in Task { await self?.received(data, from: host) } }
            socket = sock
            guard announce else { return }
            let announcement = try JSONEncoder().encode(LocalSend.ourInfo(port: portSync, announce: true))
            tasks.append(Task { [weak self] in
                for delay in [0.0, 0.5, 1.0] {
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self else { return }
                    await self.socket?.send(announcement)
                }
            })
        } catch {
            NSLog("LocalSend: multicast unavailable: \(error)")
        }
    }

    private func received(_ data: Data, from host: String) {
        guard let info = try? JSONDecoder().decode(LocalSend.DeviceInfo.self, from: data) else { return }
        // Peers that announce themselves, or answer our announcement, are both reachable at `port`.
        found(info, host: host, port: info.port, scheme: info.protocol)
    }

    // MARK: Subnet scan

    private func scanSubnets(register: Bool) async {
        var hosts: [String] = []
        for a in MulticastSocket.ipv4Addresses() {
            let ip = UInt32(bigEndian: a.address.s_addr), mask = UInt32(bigEndian: a.netmask.s_addr)
            // Keep it to a /24 even on wider masks: 254 knocks is plenty.
            let base = ip & max(mask, 0xffffff00)
            for h in 1..<255 where base | UInt32(h) != ip {
                hosts.append(MulticastSocket.string(in_addr(s_addr: (base | UInt32(h)).bigEndian)))
            }
        }
        let port = UInt16(Preferences.shared.localSendPort)
        await withTaskGroup(of: Void.self) { group in
            var pending = hosts[...]
            for _ in 0..<min(32, pending.count) { if let h = pending.popFirst() { group.addTask { await self.knock(h, port: port, register: register) } } }
            for await _ in group {
                if Task.isCancelled { break }
                if let h = pending.popFirst() { group.addTask { await self.knock(h, port: port, register: register) } }
            }
        }
    }

    /// `POST /register` on a host, https first (the LocalSend default), then http. Without
    /// `register` it asks `GET /info` instead, which tells the peer nothing about us.
    private func knock(_ host: String, port: UInt16, register: Bool) async {
        guard let body = try? JSONEncoder().encode(LocalSend.ourInfo(port: portSync)) else { return }
        for scheme in ["https", "http"] {
            var req = URLRequest(url: URL(string: "\(scheme)://\(host):\(port)\(LocalSend.apiPrefix)/\(register ? "register" : "info")")!)
            if register {
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = body
            }
            guard let (data, response) = try? await scanSession.data(for: req),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let info = try? JSONDecoder().decode(LocalSend.DeviceInfo.self, from: data) else { continue }
            found(info, host: host, port: port, scheme: scheme)
            return
        }
    }

    // MARK: Merging

    /// Also used by `LocalSendClient` for `--localsend-send host`.
    func found(_ info: LocalSend.DeviceInfo, host: String, port: UInt16?, scheme: String?) {
        guard info.fingerprint != Preferences.shared.localSendFingerprint else { return }
        let old = devices[info.fingerprint]
        let device = LocalSendDevice(host: host,
                                     port: port ?? old?.port ?? UInt16(Preferences.shared.localSendPort),
                                     scheme: scheme ?? old?.scheme ?? "https",
                                     info: info)
        guard device != old else { return }
        devices[info.fingerprint] = device
        continuation?.yield(sorted())
    }

    private func sorted() -> [LocalSendDevice] {
        Array(devices.values.sorted { ($0.alias.lowercased(), $0.id) < ($1.alias.lowercased(), $1.id) }.prefix(12))
    }
}

/// LocalSend peers use self-signed certificates and identify themselves by fingerprint, so
/// the client trusts whatever certificate the server shows, as the official app does, and
/// answers a request for a client certificate with `ClientIdentity`.
final class TrustAnyCertificate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    var onProgress: ((Int64) -> Void)?

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        if method == NSURLAuthenticationMethodServerTrust, let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else if method == NSURLAuthenticationMethodClientCertificate, let identity = ClientIdentity.shared {
            completionHandler(.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        onProgress?(bytesSent)
    }
}
