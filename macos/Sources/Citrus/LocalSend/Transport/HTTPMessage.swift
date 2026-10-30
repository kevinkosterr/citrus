import Foundation

/// The little HTTP/1.1 that LocalSend's discovery needs: one request per connection, a
/// `Content-Length` body, a JSON reply. Pure data in, data out, so it tests without sockets.
struct HTTPRequest: Equatable {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String]   // lower-cased names
    var body: Data

    var contentLength: Int? { headers["content-length"].flatMap { Int($0) } }
}

struct HTTPResponse {
    var status: Int
    var body: Data
    var contentType: String

    init(status: Int, body: Data = Data(), contentType: String = "application/json") {
        self.status = status; self.body = body; self.contentType = contentType
    }

    static func json<T: Encodable>(_ value: T, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: (try? JSONEncoder().encode(value)) ?? Data())
    }

    static func message(_ text: String, status: Int) -> HTTPResponse {
        .json(["message": text], status: status)
    }

    static let reasons: [Int: String] = [
        200: "OK", 204: "No Content", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
        404: "Not Found", 409: "Conflict", 413: "Payload Too Large", 422: "Unprocessable Entity",
        429: "Too Many Requests", 500: "Internal Server Error",
    ]

    func serialized() -> Data {
        var head = "HTTP/1.1 \(status) \(HTTPResponse.reasons[status] ?? "Unknown")\r\n"
        if !body.isEmpty { head += "Content-Type: \(contentType)\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}

enum HTTPParseError: Error, Equatable {
    case malformed
    case bodyTooLarge
}

enum HTTPMessage {
    static let maxBody = 64 * 1024
    private static let headerEnd = Data("\r\n\r\n".utf8)

    /// Parses the request in `buffer`. Returns nil while more bytes are needed.
    static func parseRequest(_ buffer: Data) throws -> HTTPRequest? {
        guard let split = buffer.range(of: headerEnd) else {
            if buffer.count > maxBody { throw HTTPParseError.malformed }
            return nil
        }
        guard let headText = String(data: buffer[buffer.startIndex..<split.lowerBound], encoding: .utf8) else { throw HTTPParseError.malformed }
        var lines = headText.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count >= 2 else { throw HTTPParseError.malformed }
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw HTTPParseError.malformed }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = headers["content-length"].flatMap { Int($0) } ?? 0
        guard length >= 0 else { throw HTTPParseError.malformed }
        guard length <= maxBody else { throw HTTPParseError.bodyTooLarge }
        let bodyStart = split.upperBound
        guard buffer.endIndex - bodyStart >= length else { return nil }
        let body = Data(buffer[bodyStart..<(bodyStart + length)])

        let target = String(requestLine[1])
        var path = target, query: [String: String] = [:]
        if let q = target.firstIndex(of: "?") {
            path = String(target[..<q])
            for pair in target[target.index(after: q)...].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
                if let k = kv.first { query[k] = kv.count > 1 ? kv[1] : "" }
            }
        }
        return HTTPRequest(method: String(requestLine[0]).uppercased(), path: path, query: query, headers: headers, body: body)
    }
}
