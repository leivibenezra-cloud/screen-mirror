import Foundation
import Darwin

/// A TV (or other DLNA renderer) that can play a video URL.
struct TVDevice: Codable, Hashable, Identifiable {
    var name: String
    var location: String
    var controlURL: String
    var serviceType: String
    var host: String
    var id: String { controlURL }
}

/// Finds DLNA TVs on the home network.
///
/// iPhones may not send multicast without a special Apple permission, so besides the normal
/// multicast search we also ask every address on the Wi-Fi network directly (unicast).
enum Discovery {
    private static let multicast: UInt32 = 0xEFFF_FFFA // 239.255.255.250
    private static let searchTargets = [
        "urn:schemas-upnp-org:service:AVTransport:1",
        "urn:schemas-upnp-org:device:MediaRenderer:1",
    ]

    static func search(extraHosts: [String] = [], listenFor seconds: TimeInterval = 3,
                       completion: @escaping ([TVDevice]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var locations = ssdp(extraHosts: extraHosts, seconds: seconds)
            // Samsung TVs answer on a fixed address; useful when the user typed the TV's IP.
            for host in extraHosts { locations.insert("http://\(host):9197/dmr") }

            var devices: [TVDevice] = []
            let lock = NSLock()
            let group = DispatchGroup()
            for loc in locations {
                group.enter()
                describe(loc) { device in
                    if let device { lock.lock(); devices.append(device); lock.unlock() }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                var seen = Set<String>()
                let unique = devices.filter { seen.insert($0.controlURL).inserted }
                completion(unique.sorted { $0.name.localizedCompare($1.name) == .orderedAscending })
            }
        }
    }

    // MARK: - SSDP

    private static func ssdp(extraHosts: [String], seconds: TimeInterval) -> Set<String> {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr.s_addr = INADDR_ANY
        _ = withUnsafePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var bufSize: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var targets: [UInt32] = [multicast]
        targets += extraHosts.compactMap { NetUtil.parse($0) }
        if let me = NetUtil.localIPv4() {
            let prefix: UInt32 = me.mask >= 0xFFFF_FF00 ? me.mask : 0xFFFF_FF00
            let net = me.addr & prefix
            let count = ~prefix
            if count > 1 {
                for i in 1..<count {
                    let ip = net | i
                    if ip != me.addr { targets.append(ip) }
                }
            }
        }

        var found = Set<String>()
        let bufferSize = 4096
        var buf = [UInt8](repeating: 0, count: bufferSize)

        func send(to ip: UInt32, st: String) {
            let hostHeader = ip == multicast ? "239.255.255.250:1900" : "\(NetUtil.string(fromHost: ip)):1900"
            let message = "M-SEARCH * HTTP/1.1\r\nHOST: \(hostHeader)\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(st)\r\nUSER-AGENT: iOS UPnP/1.1 ScreenMirror/1.0\r\n\r\n"
            let bytes = Array(message.utf8)
            var to = sockaddr_in()
            to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            to.sin_family = sa_family_t(AF_INET)
            to.sin_port = in_port_t(1900).bigEndian
            to.sin_addr.s_addr = in_addr_t(ip.bigEndian)
            _ = withUnsafePointer(to: &to) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        func drain() {
            while true {
                let n = recv(fd, &buf, bufferSize, MSG_DONTWAIT)
                if n <= 0 { break }
                if let loc = location(in: buf[0..<n]) { found.insert(loc) }
            }
        }

        for _ in 0..<2 {
            for (i, ip) in targets.enumerated() {
                for st in searchTargets { send(to: ip, st: st) }
                if i % 16 == 15 { drain(); usleep(3_000) }
            }
            drain()
        }

        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let n = recv(fd, &buf, bufferSize, 0) // waits up to 100 ms
            if n > 0, let loc = location(in: buf[0..<n]) { found.insert(loc) }
        }
        return found
    }

    private static func location(in bytes: ArraySlice<UInt8>) -> String? {
        let text = String(decoding: bytes, as: UTF8.self)
        for line in text.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("location:") {
            let value = line.dropFirst("location:".count).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    // MARK: - Device description

    static func describe(_ location: String, completion: @escaping (TVDevice?) -> Void) {
        guard let url = URL(string: location) else { completion(nil); return }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        URLSession.shared.dataTask(with: request) { data, _, _ in
            guard let data else { completion(nil); return }
            let parser = DescriptionParser()
            let xml = XMLParser(data: data)
            xml.delegate = parser
            xml.parse()
            guard let service = parser.services.first(where: { $0.type.contains("AVTransport") }),
                  !service.control.isEmpty else { completion(nil); return }
            let base = parser.urlBase.flatMap { URL(string: $0) } ?? url
            guard let control = URL(string: service.control, relativeTo: base)?.absoluteURL else {
                completion(nil); return
            }
            completion(TVDevice(
                name: parser.friendlyName?.isEmpty == false ? parser.friendlyName! : (url.host ?? "TV"),
                location: location,
                controlURL: control.absoluteString,
                serviceType: service.type,
                host: url.host ?? ""))
        }.resume()
    }
}

private final class DescriptionParser: NSObject, XMLParserDelegate {
    var friendlyName: String?
    var urlBase: String?
    var services: [(type: String, control: String)] = []
    private var text = ""
    private var type = ""
    private var control = ""

    private func local(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
        if local(elementName) == "service" { type = ""; control = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch local(elementName) {
        case "friendlyName": if friendlyName == nil { friendlyName = value }
        case "URLBase": urlBase = value
        case "serviceType": type = value
        case "controlURL": control = value
        case "service": services.append((type, control))
        default: break
        }
        text = ""
    }
}
