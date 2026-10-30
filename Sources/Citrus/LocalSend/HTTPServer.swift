import Foundation
import Network

/// A one-request-per-connection HTTP server on Network.framework. The LocalSend discovery
/// routes and the tests' fake receiver are both just handlers.
actor HTTPServer {
    typealias Handler = (HTTPRequest, _ remoteHost: String?) async -> HTTPResponse

    private let requestedPort: UInt16
    private let handler: Handler
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private(set) var actualPort: UInt16 = 0
    private static let queue = DispatchQueue(label: "org.citrus-app.localsend.http")

    /// `port` 0 means any free port. A taken port falls back to any free one, too.
    init(port: UInt16, handler: @escaping Handler) {
        requestedPort = port
        self.handler = handler
    }

    func start() async throws {
        do {
            try await listen(on: requestedPort)
        } catch let e as NWError where requestedPort != 0 && e == .posix(.EADDRINUSE) {
            NSLog("LocalSend: port %d is taken, using any free port", Int(requestedPort))
            try await listen(on: 0)
        }
    }

    private func listen(on port: UInt16) async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        l.newConnectionHandler = { [weak self] c in Task { await self?.accept(c) } }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceResumer(cont)
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: once.resume(nil)
                case .failed(let e):
                    if !once.resume(e) { NSLog("LocalSend listener failed: \(e)") }
                    Task { await self?.stop() }
                case .cancelled: once.resume(CancellationError())
                default: break
                }
            }
            l.start(queue: HTTPServer.queue)
        }
        listener = l
        actualPort = l.port?.rawValue ?? port
    }

    func stop() {
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        for c in connections.values { c.cancel() }
        connections.removeAll()
    }

    private func accept(_ c: NWConnection) {
        connections[ObjectIdentifier(c)] = c
        c.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { await self?.forget(c) } }
            if case .cancelled = state { Task { await self?.forget(c) } }
        }
        c.start(queue: HTTPServer.queue)
        read(c, buffer: Data())
    }

    private func forget(_ c: NWConnection) { connections.removeValue(forKey: ObjectIdentifier(c)) }

    private nonisolated func read(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf += data }
            do {
                if let request = try HTTPMessage.parseRequest(buf) {
                    Task { await self.respond(to: request, on: c) }
                    return
                }
            } catch let e as HTTPParseError {
                self.send(e == .bodyTooLarge ? .message("Body too large", status: 413) : .message("Bad request", status: 400), on: c)
                return
            } catch { c.cancel(); return }
            if isComplete || error != nil { c.cancel(); return }
            self.read(c, buffer: buf)
        }
    }

    private func respond(to request: HTTPRequest, on c: NWConnection) async {
        let host: String?
        if case .hostPort(let h, _)? = c.currentPath?.remoteEndpoint { host = HTTPServer.string(for: h) } else { host = nil }
        let response = await handler(request, host)
        send(response, on: c)
    }

    private nonisolated func send(_ r: HTTPResponse, on c: NWConnection) {
        c.send(content: r.serialized(), completion: .contentProcessed { _ in c.cancel() })
    }

    /// "192.168.1.2%en0" → "192.168.1.2"
    static func string(for host: NWEndpoint.Host) -> String {
        let s: String
        switch host {
        case .ipv4(let a): s = "\(a)"
        case .ipv6(let a): s = "\(a)"
        case .name(let n, _): s = n
        @unknown default: s = "\(host)"
        }
        return s.split(separator: "%").first.map(String.init) ?? s
    }
}

/// Resumes a continuation at most once, from whichever callback gets there first.
final class OnceResumer: @unchecked Sendable {
    private var cont: CheckedContinuation<Void, Error>?
    private let lock = NSLock()
    init(_ c: CheckedContinuation<Void, Error>) { cont = c }
    /// Returns false when it had already been resumed.
    @discardableResult
    func resume(_ error: Error?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let c = cont else { return false }
        cont = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
        return true
    }
}
