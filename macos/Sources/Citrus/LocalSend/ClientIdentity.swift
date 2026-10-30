import Foundation
import Security

/// The self-signed certificate Citrus shows when a LocalSend receiver asks for one. LocalSend 2.2
/// and later require a client certificate on https and abort the handshake without it.
/// Made once with /usr/bin/openssl and kept in Application Support. It must be X.509 v3 (LibreSSL
/// writes v1 unless given an extension, and the iOS app drops those), and the EC key named-curve:
/// Security cannot read LibreSSL's default explicit curve parameters.
enum ClientIdentity {
    private static let passphrase = "citrus"

    static let shared: SecIdentity? = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("Citrus")
        let p12 = dir.appendingPathComponent("localsend-client-ec.p12")
        if let identity = load(p12) { return identity }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try generate(p12)
        } catch {
            NSLog("LocalSend: could not make a client certificate: \(error)")
            return nil
        }
        return load(p12)
    }()

    private static func load(_ url: URL) -> SecIdentity? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        var options: [String: Any] = [kSecImportExportPassphrase as String: passphrase]
        if #available(macOS 15, *) { options[kSecImportToMemoryOnly as String] = true }
        var items: CFArray?
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
              let first = (items as? [[String: Any]])?.first,
              let identity = first[kSecImportItemIdentity as String] else { return nil }
        return (identity as! SecIdentity)
    }

    private static func generate(_ p12: URL) throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("citrus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let key = tmp.appendingPathComponent("key.pem").path, cert = tmp.appendingPathComponent("cert.pem").path
        try openssl(["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-pkeyopt", "ec_param_enc:named_curve", "-nodes", "-keyout", key, "-out", cert, "-days", "36500", "-subj", "/CN=Citrus", "-addext", "basicConstraints=critical,CA:FALSE"])
        try openssl(["pkcs12", "-export", "-inkey", key, "-in", cert, "-out", p12.path, "-passout", "pass:\(passphrase)"])
    }

    private static func openssl(_ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
