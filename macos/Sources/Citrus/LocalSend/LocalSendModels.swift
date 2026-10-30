import Foundation
import UniformTypeIdentifiers

/// Wire types of the LocalSend protocol v2 (github.com/localsend/protocol). Citrus only sends.
enum LocalSend {
    static let defaultPort: UInt16 = 53317
    static let multicastGroup = "224.0.0.167"
    static let apiPrefix = "/api/localsend/v2"
    static let version = "2.0"

    enum DeviceType: String, Codable {
        case mobile, desktop, web, headless, server

        /// Unknown values decode as `.desktop`, as the official app does.
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = DeviceType(rawValue: raw) ?? .desktop
        }

        var symbol: String {
            switch self {
            case .mobile: return "iphone"
            case .desktop: return "desktopcomputer"
            case .web: return "globe"
            case .headless, .server: return "server.rack"
            }
        }
    }

    /// The body of an announcement, a `/register` call and `prepare-upload`'s `info`.
    struct DeviceInfo: Codable, Equatable {
        var alias: String
        var version: String = LocalSend.version
        var deviceModel: String?
        var deviceType: DeviceType? = .desktop
        var fingerprint: String
        var port: UInt16?
        var `protocol`: String?
        var download: Bool? = false
        var announce: Bool?
    }

    struct FileEntry: Codable, Equatable {
        var id: String
        var fileName: String
        var size: Int64
        var fileType: String
        var sha256: String?
        var preview: String?
    }

    struct PrepareUploadRequest: Codable {
        var info: DeviceInfo
        var files: [String: FileEntry]
    }

    struct PrepareUploadResponse: Codable {
        var sessionId: String
        var files: [String: String]
    }

    /// Our own announcement. `port` is the HTTP listener's actual port; without one (0 or nil) it is
    /// the configured port, since LocalSend rejects an info without a port.
    static func ourInfo(port: UInt16?, announce: Bool? = nil) -> DeviceInfo {
        let p = Preferences.shared
        let alias = p.localSendAlias.trimmingCharacters(in: .whitespaces)
        return DeviceInfo(alias: alias.isEmpty ? LocalSend.hostName : alias,
                          deviceModel: LocalSend.hardwareModel,
                          deviceType: .desktop,
                          fingerprint: p.localSendFingerprint,
                          port: port.flatMap { $0 == 0 ? nil : $0 } ?? UInt16(p.localSendPort),
                          protocol: "http",
                          download: false,
                          announce: announce)
    }

    static var hostName: String { Host.current().localizedName ?? "Mac" }

    static let hardwareModel: String = {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "Mac" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf)
    }()

    /// The MIME type LocalSend expects in `fileType`.
    static func mimeType(for url: URL) -> String {
        (UTType(filenameExtension: url.pathExtension)?.preferredMIMEType) ?? "application/octet-stream"
    }

    static func randomFingerprint() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}

/// A peer found on the network. Identified by fingerprint; host/port/scheme are how to reach it.
struct LocalSendDevice: Identifiable, Equatable {
    let host: String
    let port: UInt16
    /// "http" or "https"
    let scheme: String
    let info: LocalSend.DeviceInfo

    var id: String { info.fingerprint }
    var alias: String { info.alias }
    var baseURL: URL { URL(string: "\(scheme)://\(hostForURL):\(port)")! }
    private var hostForURL: String { host.contains(":") ? "[\(host)]" : host }
}

enum LocalSendError: LocalizedError, Equatable {
    case nothingToSend
    case declined(String)
    case busy(String)
    case pinRequired
    case tooManyRequests
    case invalidToken
    case checksum
    case server(Int)
    case badResponse
    case unreachable(String)

    var errorDescription: String? {
        switch self {
        case .nothingToSend: return "Nothing to send."
        case .declined(let alias): return "\(alias) declined the files."
        case .busy(let alias): return "\(alias) is busy with another transfer."
        case .pinRequired: return "A PIN is required."
        case .tooManyRequests: return "Too many attempts. Try again in a moment."
        case .invalidToken: return "The receiver rejected the upload."
        case .checksum: return "The receiver reported a checksum mismatch."
        case .server(let code): return "The receiver answered with an error (\(code))."
        case .badResponse: return "The receiver sent an unexpected reply."
        case .unreachable(let host): return "Could not reach \(host)."
        }
    }
}
