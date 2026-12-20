import Foundation
import Darwin

/// Finds this device's own IPv4 address on the home Wi-Fi.
enum NetUtil {
    struct IPv4 {
        let address: String
        /// Address and netmask in host byte order.
        let addr: UInt32
        let mask: UInt32
    }

    static func localIPv4() -> IPv4? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: IPv4?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            let ifa = p.pointee
            ptr = ifa.ifa_next
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }

            let name = String(cString: ifa.ifa_name)
            let raw = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            var rawMask: in_addr_t = 0
            if let nm = ifa.ifa_netmask {
                rawMask = nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            }
            let host = UInt32(bigEndian: raw)
            if (host & 0xFFFF_0000) == 0xA9FE_0000 { continue } // 169.254.x.x, no network

            let info = IPv4(address: string(fromNetwork: raw), addr: host, mask: UInt32(bigEndian: rawMask))
            if name == "en0" { return info }
            if fallback == nil, name.hasPrefix("en") || name.hasPrefix("bridge") { fallback = info }
        }
        return fallback
    }

    static func string(fromNetwork raw: in_addr_t) -> String {
        var addr = in_addr(s_addr: raw)
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
        return String(cString: buf)
    }

    static func string(fromHost ip: UInt32) -> String {
        string(fromNetwork: in_addr_t(ip.bigEndian))
    }

    /// Parses "192.168.1.20" into host byte order.
    static func parse(_ s: String) -> UInt32? {
        var addr = in_addr()
        guard inet_pton(AF_INET, s.trimmingCharacters(in: .whitespaces), &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }
}
