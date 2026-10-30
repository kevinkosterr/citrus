import Foundation
import Testing
@testable import Citrus

extension Serial {
    struct LocalSendModelsTests {
        @Test func announcementRoundTripsTheProtocolExample() throws {
            let json = """
            {"alias":"Nice Orange","version":"2.0","deviceModel":"Samsung","deviceType":"mobile","fingerprint":"random string","port":53317,"protocol":"https","download":true,"announce":true}
            """
            let info = try JSONDecoder().decode(LocalSend.DeviceInfo.self, from: Data(json.utf8))
            #expect(info.alias == "Nice Orange"); #expect(info.deviceType == .mobile); #expect(info.port == 53317)
            #expect(info.protocol == "https"); #expect(info.announce == true)
            let again = try JSONDecoder().decode(LocalSend.DeviceInfo.self, from: JSONEncoder().encode(info))
            #expect(again == info)
        }

        @Test func unknownDeviceTypeFallsBackToDesktop() throws {
            let info = try JSONDecoder().decode(LocalSend.DeviceInfo.self, from: Data(#"{"alias":"x","version":"2.0","fingerprint":"f","deviceType":"toaster"}"#.utf8))
            #expect(info.deviceType == .desktop)
        }

        @Test func prepareUploadBodyMatchesTheProtocol() throws {
            let entry = LocalSend.FileEntry(id: "some file id", fileName: "my image.jpg", size: 324242, fileType: "image/jpeg")
            let req = LocalSend.PrepareUploadRequest(info: LocalSend.ourInfo(port: 1234), files: ["some file id": entry])
            let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(req)) as! [String: Any]
            let files = obj["files"] as! [String: [String: Any]]
            #expect(files["some file id"]?["fileName"] as? String == "my image.jpg")
            #expect(files["some file id"]?["size"] as? Int == 324242)
            #expect((obj["info"] as! [String: Any])["port"] as? Int == 1234)
            let resp = try JSONDecoder().decode(LocalSend.PrepareUploadResponse.self, from: Data(#"{"sessionId":"s","files":{"some file id":"tok"}}"#.utf8))
            #expect(resp.files["some file id"] == "tok")
        }

        @Test func mimeTypes() {
            #expect(LocalSend.mimeType(for: URL(fileURLWithPath: "/a.png")) == "image/png")
            #expect(LocalSend.mimeType(for: URL(fileURLWithPath: "/a.pdf")) == "application/pdf")
            #expect(LocalSend.mimeType(for: URL(fileURLWithPath: "/a.xyzunknown")) == "application/octet-stream")
        }

        @Test func ourInfoUsesTheMacNameUnlessAnAliasIsSet() {
            let saved = Preferences.shared.localSendAlias
            defer { Preferences.shared.localSendAlias = saved }
            Preferences.shared.localSendAlias = ""
            #expect(LocalSend.ourInfo(port: 1).alias == LocalSend.hostName)
            Preferences.shared.localSendAlias = "Citrus Test"
            let info = LocalSend.ourInfo(port: 1, announce: true)
            #expect(info.alias == "Citrus Test"); #expect(info.protocol == "http"); #expect(info.announce == true)
            #expect(info.fingerprint == Preferences.shared.localSendFingerprint)
            #expect(Preferences.shared.localSendFingerprint.count == 64)
        }

        @Test func deviceURLAndErrors() {
            let d = LocalSendDevice(host: "10.0.0.5", port: 53317, scheme: "https", info: .init(alias: "Phone", fingerprint: "f"))
            #expect(d.baseURL.absoluteString == "https://10.0.0.5:53317")
            #expect(d.id == "f")
            #expect(LocalSendError.declined("Phone").localizedDescription == "Phone declined the files.")
        }
    }

    struct HTTPMessageTests {
        @Test func parsesRequestLineHeadersQueryAndBody() throws {
            let raw = Data("POST /api/localsend/v2/upload?sessionId=s%201&fileId=f&token=t HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nContent-Type: text/plain\r\n\r\nhello".utf8)
            let r = try #require(try HTTPMessage.parseRequest(raw))
            #expect(r.method == "POST"); #expect(r.path == "/api/localsend/v2/upload")
            #expect(r.query == ["sessionId": "s 1", "fileId": "f", "token": "t"])
            #expect(r.headers["content-type"] == "text/plain")
            #expect(String(decoding: r.body, as: UTF8.self) == "hello")
        }

        @Test func waitsForMoreBytes() throws {
            let full = Data("GET /x HTTP/1.1\r\nContent-Length: 4\r\n\r\nabcd".utf8)
            #expect(try HTTPMessage.parseRequest(full.prefix(10)) == nil, "headers incomplete")
            #expect(try HTTPMessage.parseRequest(full.dropLast(2)) == nil, "body incomplete")
            #expect(try HTTPMessage.parseRequest(full)?.body == Data("abcd".utf8))
            #expect(try HTTPMessage.parseRequest(Data("GET /x HTTP/1.1\r\n\r\n".utf8))?.body.isEmpty == true, "no Content-Length means no body")
        }

        @Test func rejectsGarbageAndHugeBodies() {
            #expect(throws: HTTPParseError.malformed) { try HTTPMessage.parseRequest(Data("nonsense\r\n\r\n".utf8)) }
            #expect(throws: HTTPParseError.bodyTooLarge) { try HTTPMessage.parseRequest(Data("POST / HTTP/1.1\r\nContent-Length: 999999\r\n\r\n".utf8)) }
        }

        @Test func serializesResponses() {
            let r = HTTPResponse.message("nope", status: 403).serialized()
            let text = String(decoding: r, as: UTF8.self)
            #expect(text.hasPrefix("HTTP/1.1 403 Forbidden\r\n"))
            #expect(text.contains("Content-Type: application/json\r\n"))
            #expect(text.contains("Connection: close\r\n\r\n{\"message\":\"nope\"}"))
            #expect(String(decoding: HTTPResponse(status: 204).serialized(), as: UTF8.self) == "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
    }

    /// Loopback: the real server with a fake receiver's handler on an ephemeral port.
    final class LocalSendTransferTests: CitrusTestCase {
        /// A LocalSend receiver as the tests need it: accepts (or declines) and stores uploads in `received`.
        final class FakeReceiver: @unchecked Sendable {
            var received: [String: Data] = [:]
            var prepareCalls = 0
            var cancelled = false
            var pin: String?
            var declineWith: Int?
            var acceptOnly: Set<String>?
            var tokens: [String: String] = [:]
            var names: [String: String] = [:]
            var holdUploads = false
            let lock = NSLock()
            let info = LocalSend.DeviceInfo(alias: "Fake Phone", deviceModel: "Pixel", deviceType: .mobile, fingerprint: "fake-fp", port: 1, protocol: "http", download: false)

            var handler: HTTPServer.Handler {
                { [self] req, _ in
                    if holdUploads, req.path.hasSuffix("/upload") { try? await Task.sleep(for: .milliseconds(300)) }
                    return respond(req)
                }
            }

            private func respond(_ req: HTTPRequest) -> HTTPResponse {
                lock.lock(); defer { lock.unlock() }
                let p = LocalSend.apiPrefix
                    switch (req.method, req.path) {
                    case ("POST", "\(p)/register"): return .json(info)
                    case ("POST", "\(p)/prepare-upload"):
                        prepareCalls += 1
                        if let pin, req.query["pin"] != pin { return .message("PIN required", status: 401) }
                        if let declineWith { return HTTPResponse(status: declineWith) }
                        guard let body = try? JSONDecoder().decode(LocalSend.PrepareUploadRequest.self, from: req.body) else { return .message("bad", status: 400) }
                        var files: [String: String] = [:]
                        for (id, f) in body.files where acceptOnly?.contains(f.fileName) ?? true {
                            files[id] = "tok-\(id)"; tokens[id] = "tok-\(id)"; names[id] = f.fileName
                        }
                        return .json(LocalSend.PrepareUploadResponse(sessionId: "sess", files: files))
                    case ("POST", "\(p)/upload"):
                        guard req.query["sessionId"] == "sess", let id = req.query["fileId"], tokens[id] == req.query["token"] else { return .message("bad token", status: 403) }
                        received[names[id]!] = req.body
                        return HTTPResponse(status: 200)
                    case ("POST", "\(p)/cancel"):
                        cancelled = true
                        return HTTPResponse(status: 200)
                    default: return .message("nf", status: 404)
                    }
            }
        }

        let receiver = FakeReceiver()
        var server: HTTPServer!
        var device: LocalSendDevice!

        func startReceiver() async throws {
            server = HTTPServer(port: 0, handler: receiver.handler)
            try await server.start()
            device = LocalSendDevice(host: "127.0.0.1", port: await server.actualPort, scheme: "http", info: receiver.info)
        }

        isolated deinit { let s = server; Task { await s?.stop() } }

        @Test func twoFilesArriveIntactWithProgress() async throws {
            try await startReceiver()
            let a = write("hello", "a.txt"), b = write(Data((0..<20000).map { UInt8($0 % 251) }), "b.bin")
            var progress: [Double] = []
            try await LocalSendClient.send([a, b], to: device, progress: { progress.append($0) })
            #expect(receiver.received["a.txt"] == Data("hello".utf8))
            #expect(receiver.received["b.bin"] == (try Data(contentsOf: b)))
            #expect(progress.last == 1)
            #expect(!receiver.cancelled)
        }

        @Test func pinIsAskedThenRetried() async throws {
            receiver.pin = "1234"
            try await startReceiver()
            var asked = 0
            try await LocalSendClient.send([write("x", "p.txt")], to: device, pin: { asked += 1; return "1234" })
            #expect(asked == 1); #expect(receiver.prepareCalls == 2)
            #expect(receiver.received["p.txt"] == Data("x".utf8))
        }

        @Test func givingUpOnThePinThrows() async throws {
            receiver.pin = "1234"
            try await startReceiver()
            await #expect(throws: LocalSendError.pinRequired) {
                try await LocalSendClient.send([write("x", "p.txt")], to: device, pin: { nil })
            }
        }

        @Test func statusCodesMapToErrors() async throws {
            try await startReceiver()
            let f = write("x", "s.txt")
            for (code, err) in [(403, LocalSendError.declined("Fake Phone")), (409, .busy("Fake Phone")), (204, .nothingToSend), (429, .tooManyRequests), (500, .server(500))] {
                receiver.declineWith = code
                await #expect(throws: err) { try await LocalSendClient.send([f], to: device) }
            }
        }

        @Test func onlyAcceptedFilesAreUploaded() async throws {
            receiver.acceptOnly = ["keep.txt"]
            try await startReceiver()
            try await LocalSendClient.send([write("1", "keep.txt"), write("2", "skip.txt")], to: device)
            #expect(receiver.received.keys.sorted() == ["keep.txt"])
            receiver.acceptOnly = []
            await #expect(throws: LocalSendError.declined("Fake Phone")) { try await LocalSendClient.send([write("3", "none.txt")], to: device) }
        }

        @Test func foldersAreSentAsTheirFilesWithRelativeNames() async throws {
            try await startReceiver()
            let folder = dir.appendingPathComponent("Trip", isDirectory: true)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("day1"), withIntermediateDirectories: true)
            try "a".write(to: folder.appendingPathComponent("day1/a.txt"), atomically: true, encoding: .utf8)
            try "b".write(to: folder.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
            let names = LocalSendClient.outgoing(for: [folder]).map(\.entry.fileName).sorted()
            #expect(names == ["Trip/b.txt", "Trip/day1/a.txt"])
            try await LocalSendClient.send([folder], to: device)
            #expect(receiver.received["Trip/day1/a.txt"] == Data("a".utf8))
        }

        @Test func cancellingTellsTheReceiver() async throws {
            receiver.holdUploads = true
            try await startReceiver()
            let f = write(String(repeating: "z", count: 100_000), "big.txt")
            let task = Task { try await LocalSendClient.send([f, f, f], to: device) }
            try await Task.sleep(for: .milliseconds(100))
            task.cancel()
            await #expect(throws: (any Error).self) { try await task.value }
            #expect(receiver.cancelled)
        }

        @Test func lookupFindsAHostByAddress() async throws {
            try await startReceiver()
            let d = try await LocalSendClient.lookup(host: "127.0.0.1", port: await server.actualPort)
            #expect(d.alias == "Fake Phone"); #expect(d.scheme == "http")
            await #expect(throws: LocalSendError.unreachable("127.0.0.1:1")) { _ = try await LocalSendClient.lookup(host: "127.0.0.1", port: 1) }
        }

        @Test func citrusRoutesAnswerRegisterAndRefuseUploads() async throws {
            var registered: [(LocalSend.DeviceInfo, String)] = []
            var port: UInt16 = 0
            let s = HTTPServer(port: 0, handler: LocalSendRoutes.handler(onRegister: { registered.append(($0, $1)) }, port: { port }))
            try await s.start()
            port = await s.actualPort
            defer { Task { await s.stop() } }
            let base = URL(string: "http://127.0.0.1:\(port)\(LocalSend.apiPrefix)")!
            func call(_ method: String, _ path: String, body: Data? = nil) async throws -> (Int, Data) {
                var r = URLRequest(url: base.appendingPathComponent(path)); r.httpMethod = method; r.httpBody = body
                let (d, resp) = try await URLSession.shared.data(for: r)
                return ((resp as! HTTPURLResponse).statusCode, d)
            }
            let (code, data) = try await call("POST", "register", body: JSONEncoder().encode(receiver.info))
            #expect(code == 200)
            #expect(try JSONDecoder().decode(LocalSend.DeviceInfo.self, from: data).port == port)
            #expect(registered.count == 1); #expect(registered.first?.0.alias == "Fake Phone"); #expect(registered.first?.1 == "127.0.0.1")
            #expect(try await call("GET", "info").0 == 200)
            #expect(try await call("POST", "prepare-upload", body: Data("{}".utf8)).0 == 403)
            #expect(try await call("GET", "nothing").0 == 404)
            #expect(try await call("POST", "register", body: Data("junk".utf8)).0 == 400)
        }

        @Test func discoveryStreamsRegisteredDevicesWithoutOurselves() async throws {
            let disco = DeviceDiscovery()
            await disco.setLoopbackOnly()
            let stream = await disco.start()
            let port = await disco.listenerPort
            #expect(port != 0)
            var iterator = stream.makeAsyncIterator()
            var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(LocalSend.apiPrefix)/register")!)
            r.httpMethod = "POST"
            r.httpBody = try JSONEncoder().encode(receiver.info)
            _ = try await URLSession.shared.data(for: r)
            let first = await iterator.next()
            #expect(first?.map(\.alias) == ["Fake Phone"])
            #expect(first?.first?.host == "127.0.0.1")
            #expect(first?.first?.port == UInt16(Preferences.shared.localSendPort), "register carries no port, so the configured one is assumed")
            // Our own fingerprint is ignored; a second device sorts by alias; a repeat is no change.
            await disco.found(LocalSend.ourInfo(port: 1), host: "127.0.0.9", port: 1, scheme: "http")
            await disco.found(.init(alias: "Alpha", fingerprint: "a"), host: "10.0.0.2", port: 2, scheme: "https")
            let second = await iterator.next()
            #expect(second?.map(\.alias) == ["Alpha", "Fake Phone"])
            await disco.found(.init(alias: "Alpha", fingerprint: "a"), host: "10.0.0.2", port: 2, scheme: "https")
            await disco.found(.init(alias: "Alpha", fingerprint: "a"), host: "10.0.0.3", port: 2, scheme: "https")
            #expect(await iterator.next()?.first?.host == "10.0.0.3", "the newest address wins")
            await disco.stop()
            #expect(await iterator.next() == nil, "stop ends the stream")
        }
    }
}
