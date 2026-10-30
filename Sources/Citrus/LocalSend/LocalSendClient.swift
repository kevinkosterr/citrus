import Foundation

/// Sends files to one LocalSend device: prepare-upload (the receiver asks its user), then one
/// upload per file. Cancelling the task, or any failure, tells the receiver to forget the session.
enum LocalSendClient {
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 300      // prepare-upload waits for a human to tap Accept
        c.timeoutIntervalForResource = 24 * 3600
        c.waitsForConnectivity = false
        return URLSession(configuration: c, delegate: TrustAnyCertificate(), delegateQueue: nil)
    }()

    struct Outgoing {
        let url: URL
        let entry: LocalSend.FileEntry
    }

    /// Folders are sent as their files, named by their path inside the dropped folder.
    static func outgoing(for urls: [URL]) -> [Outgoing] {
        var list: [Outgoing] = []
        var seen: Set<String> = []
        func add(_ u: URL, name: String) {
            guard !seen.contains(name) else { return }
            seen.insert(name)
            let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            list.append(Outgoing(url: u, entry: LocalSend.FileEntry(id: UUID().uuidString, fileName: name, size: size, fileType: LocalSend.mimeType(for: u))))
        }
        for u in urls {
            if u.isDirectory {
                let root = u.standardizedFileURL
                let keys: [URLResourceKey] = [.isRegularFileKey]
                guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { continue }
                for case let f as URL in e where (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    let rel = f.standardizedFileURL.path.dropFirst(root.deletingLastPathComponent().path.count + 1)
                    add(f, name: String(rel))
                }
            } else {
                add(u, name: u.lastPathComponent)
            }
        }
        return list
    }

    /// Asks `device` to accept the files, then uploads them two at a time. `pin` is called when the
    /// receiver wants a PIN; returning nil gives up.
    static func send(_ urls: [URL], to device: LocalSendDevice, pin: @escaping () async -> String? = { nil }, progress: @escaping (Double) -> Void = { _ in }) async throws {
        let files = outgoing(for: urls)
        guard !files.isEmpty else { throw LocalSendError.nothingToSend }
        let info = LocalSend.ourInfo(port: await DeviceDiscovery.shared.listenerPort)
        let request = LocalSend.PrepareUploadRequest(info: info, files: Dictionary(uniqueKeysWithValues: files.map { ($0.entry.id, $0.entry) }))
        let body = try JSONEncoder().encode(request)

        var pinValue: String?
        var prepared: LocalSend.PrepareUploadResponse?
        for attempt in 0..<4 {
            var url = device.baseURL.appendingPathComponent("\(LocalSend.apiPrefix)/prepare-upload")
            if let pinValue { url.append(queryItems: [URLQueryItem(name: "pin", value: pinValue)]) }
            let (data, status) = try await post(url, body: body)
            switch status {
            case 200:
                guard let r = try? JSONDecoder().decode(LocalSend.PrepareUploadResponse.self, from: data) else { throw LocalSendError.badResponse }
                prepared = r
            case 204: throw LocalSendError.nothingToSend
            case 401:
                guard attempt < 3, let p = await pin(), !p.isEmpty else { throw LocalSendError.pinRequired }
                pinValue = p
                continue
            case 403: throw LocalSendError.declined(device.alias)
            case 409: throw LocalSendError.busy(device.alias)
            case 429: throw LocalSendError.tooManyRequests
            default: throw LocalSendError.server(status)
            }
            break
        }
        guard let prepared else { throw LocalSendError.pinRequired }

        let accepted = files.filter { prepared.files[$0.entry.id] != nil }
        guard !accepted.isEmpty else { throw LocalSendError.declined(device.alias) }
        let total = max(1, accepted.reduce(Int64(0)) { $0 + $1.entry.size })
        let counter = ProgressCounter(total: total, report: progress)

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                var pending = accepted[...]
                func next() {
                    guard let f = pending.popFirst(), let token = prepared.files[f.entry.id] else { return }
                    group.addTask { try await upload(f, token: token, sessionId: prepared.sessionId, to: device, counter: counter) }
                }
                next(); next()
                while try await group.next() != nil {
                    try Task.checkCancellation()
                    next()
                }
            }
            progress(1)
        } catch {
            await cancel(sessionId: prepared.sessionId, on: device)
            throw error
        }
    }

    private static func upload(_ f: Outgoing, token: String, sessionId: String, to device: LocalSendDevice, counter: ProgressCounter) async throws {
        var url = device.baseURL.appendingPathComponent("\(LocalSend.apiPrefix)/upload")
        url.append(queryItems: [URLQueryItem(name: "sessionId", value: sessionId), URLQueryItem(name: "fileId", value: f.entry.id), URLQueryItem(name: "token", value: token)])
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let delegate = TrustAnyCertificate()
        delegate.onProgress = { counter.add($0) }
        let (_, response) = try await session.upload(for: req, fromFile: f.url, delegate: delegate)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200, 204: return
        case 403: throw LocalSendError.invalidToken
        case 409: throw LocalSendError.busy(device.alias)
        case 422: throw LocalSendError.checksum
        case let code: throw LocalSendError.server(code)
        }
    }

    static func cancel(sessionId: String, on device: LocalSendDevice) async {
        var url = device.baseURL.appendingPathComponent("\(LocalSend.apiPrefix)/cancel")
        url.append(queryItems: [URLQueryItem(name: "sessionId", value: sessionId)])
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        _ = try? await session.data(for: req)
    }

    /// `POST /register` on a host the user typed, to learn who is there (used by `--localsend-send`).
    static func lookup(host: String, port: UInt16) async throws -> LocalSendDevice {
        let body = try JSONEncoder().encode(LocalSend.ourInfo(port: await DeviceDiscovery.shared.listenerPort))
        for scheme in ["https", "http"] {
            let url = URL(string: "\(scheme)://\(host):\(port)\(LocalSend.apiPrefix)/register")!
            guard let (data, status) = try? await post(url, body: body, timeout: 3), status == 200,
                  let info = try? JSONDecoder().decode(LocalSend.DeviceInfo.self, from: data) else { continue }
            return LocalSendDevice(host: host, port: port, scheme: scheme, info: info)
        }
        throw LocalSendError.unreachable("\(host):\(port)")
    }

    private static func post(_ url: URL, body: Data, timeout: TimeInterval? = nil) async throws -> (Data, Int) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        if let timeout { req.timeoutInterval = timeout }
        do {
            let (data, response) = try await session.data(for: req)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch let e as URLError where e.code == .cannotConnectToHost || e.code == .timedOut || e.code == .networkConnectionLost {
            throw LocalSendError.unreachable(url.host ?? "device")
        }
    }
}

/// Sums bytes sent across parallel uploads and reports a 0…1 fraction.
final class ProgressCounter: @unchecked Sendable {
    private var sent: Int64 = 0
    private let total: Int64
    private let report: (Double) -> Void
    private let lock = NSLock()
    init(total: Int64, report: @escaping (Double) -> Void) { self.total = total; self.report = report }
    func add(_ bytes: Int64) {
        lock.lock(); sent += bytes; let p = Double(sent) / Double(total); lock.unlock()
        report(min(1, p))
    }
}
