import Foundation

/// What Citrus answers while it looks for devices: peers `register` with us, anyone asking
/// to send gets a polite 403 (Citrus only sends).
enum LocalSendRoutes {
    static func handler(onRegister: @escaping (LocalSend.DeviceInfo, String) -> Void, port: @escaping () -> UInt16) -> HTTPServer.Handler {
        { request, remoteHost in
            let p = LocalSend.apiPrefix
            switch (request.method, request.path) {
            case ("POST", "\(p)/register"):
                guard let info = try? JSONDecoder().decode(LocalSend.DeviceInfo.self, from: request.body) else {
                    return .message("Invalid body", status: 400)
                }
                if let remoteHost { onRegister(info, remoteHost) }
                return .json(LocalSend.ourInfo(port: port()))
            case ("GET", "\(p)/info"):
                return .json(LocalSend.ourInfo(port: port()))
            case ("POST", "\(p)/prepare-upload"), ("POST", "\(p)/prepare-download"):
                return .message("Citrus only sends files", status: 403)
            default:
                return .message("Not found", status: 404)
            }
        }
    }
}
