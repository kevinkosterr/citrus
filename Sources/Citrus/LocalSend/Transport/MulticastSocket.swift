import Foundation
import Darwin

/// A plain BSD UDP socket joined to LocalSend's multicast group on every IPv4 interface.
/// Network.framework's NWConnectionGroup joins one interface and its port-sharing is
/// undocumented, and a LocalSend app on this Mac already owns 224.0.0.167:53317.
final class MulticastSocket: @unchecked Sendable {
    struct Interface { let name: String; let address: in_addr }

    private let fd: Int32
    private let group: in_addr
    private let port: UInt16
    private let interfaces: [Interface]
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "org.citrus-app.localsend.udp")

    init(group: String = LocalSend.multicastGroup, port: UInt16 = LocalSend.defaultPort) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        self.fd = fd
        self.port = port
        var g = in_addr()
        inet_pton(AF_INET, group, &g)
        self.group = g
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0 else { let e = errno; close(fd); throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO) }
        let interfaces = MulticastSocket.ipv4Interfaces()
        self.interfaces = interfaces
        for i in interfaces {
            var req = ip_mreq(imr_multiaddr: g, imr_interface: i.address)
            if setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &req, socklen_t(MemoryLayout<ip_mreq>.size)) != 0 {
                NSLog("LocalSend: could not join multicast on %@: %d", i.name, errno)
            }
        }
        var loop: UInt8 = 1   // see our own announcement, so a LocalSend app on this Mac does too
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, 1)
    }

    deinit { stop() }

    /// Delivers each datagram with the sender's IPv4 address.
    func start(onDatagram: @escaping (Data, String) -> Void) {
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let fd = self.fd
        s.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 65535)
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) } }
            guard n > 0 else { return }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &from.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
            onDatagram(Data(buf[0..<Int(n)]), String(cString: text))
        }
        s.setCancelHandler { close(fd) }
        source = s
        s.resume()
    }

    func stop() {
        if let source { source.cancel() } else { close(fd) }
        source = nil
    }

    /// Sends to the group once per interface, so every subnet hears it.
    func send(_ data: Data) {
        var to = sockaddr_in()
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = port.bigEndian
        to.sin_addr = group
        for i in interfaces {
            var addr = i.address
            setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &addr, socklen_t(MemoryLayout<in_addr>.size))
            _ = data.withUnsafeBytes { bytes in
                withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            }
        }
    }

    /// Up, non-loopback, non-virtual IPv4 interfaces with their address and netmask.
    static func ipv4Interfaces() -> [Interface] { ipv4Addresses().map { Interface(name: $0.name, address: $0.address) } }

    struct Address { let name: String; let address: in_addr; let netmask: in_addr }

    static func ipv4Addresses() -> [Address] {
        var list: [Address] = []
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_MULTICAST != 0 else { continue }
            let name = String(cString: ifa.ifa_name)
            if name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("utun") || name.hasPrefix("ipsec") { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let mask = ifa.ifa_netmask?.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr } ?? in_addr(s_addr: in_addr_t(0x00ffffff).bigEndian)
            list.append(Address(name: name, address: addr, netmask: mask))
        }
        return list
    }

    static func string(_ a: in_addr) -> String {
        var a = a
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a, &text, socklen_t(INET_ADDRSTRLEN))
        return String(cString: text)
    }
}
