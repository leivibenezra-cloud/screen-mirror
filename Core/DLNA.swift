import Foundation

/// Tells a DLNA TV to play our live stream URL (UPnP AVTransport).
enum DLNA {
    static func cast(_ device: TVDevice, url: String, title: String,
                     completion: @escaping (_ ok: Bool, _ message: String) -> Void) {
        // Some TVs refuse a new URL while something is playing, so stop first and ignore the answer.
        action(device, "Stop", "") { _, _ in
            let args = "<CurrentURI>\(escape(url))</CurrentURI><CurrentURIMetaData>\(escape(didl(url: url, title: title)))</CurrentURIMetaData>"
            action(device, "SetAVTransportURI", args) { ok, message in
                guard ok else { completion(false, "SetAVTransportURI: \(message)"); return }
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
                    action(device, "Play", "<Speed>1</Speed>") { ok, message in
                        completion(ok, ok ? "" : "Play: \(message)")
                    }
                }
            }
        }
    }

    static func stop(_ device: TVDevice, completion: (() -> Void)? = nil) {
        action(device, "Stop", "") { _, _ in completion?() }
    }

    private static func action(_ device: TVDevice, _ name: String, _ args: String,
                               completion: @escaping (Bool, String) -> Void) {
        guard let url = URL(string: device.controlURL) else { completion(false, "bad address"); return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(device.serviceType)#\(name)\"", forHTTPHeaderField: "SOAPACTION")
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(name) xmlns:u="\(device.serviceType)"><InstanceID>0</InstanceID>\(args)</u:\(name)></s:Body></s:Envelope>
        """
        request.httpBody = Data(body.utf8)
        URLSession.shared.dataTask(with: request) { data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 { completion(true, ""); return }
            let detail = error?.localizedDescription
                ?? "HTTP \(code) \(String(decoding: (data ?? Data()).prefix(300), as: UTF8.self))"
            completion(false, detail)
        }.resume()
    }

    private static func didl(url: String, title: String) -> String {
        let flags = "DLNA.ORG_OP=00;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        return """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="0" parentID="-1" restricted="1"><dc:title>\(escape(title))</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo="http-get:*:video/mpeg:\(flags)">\(escape(url))</res></item></DIDL-Lite>
        """
    }

    static let contentFeatures = "DLNA.ORG_OP=00;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

/// Settings shared between the app and the broadcast extension (App Group).
enum SharedSettings {
    static let groupID = "group.com.leivi.screenmirror"
    private static var store: UserDefaults { UserDefaults(suiteName: groupID) ?? .standard }

    /// True once the user picked a TV or "browser only" in the app.
    static var hasChoice: Bool { store.object(forKey: "choiceMade") != nil }

    static var selectedDevice: TVDevice? {
        guard let data = store.data(forKey: "device") else { return nil }
        return try? JSONDecoder().decode(TVDevice.self, from: data)
    }

    static func choose(_ device: TVDevice?) {
        store.set(true, forKey: "choiceMade")
        if let device, let data = try? JSONEncoder().encode(device) {
            store.set(data, forKey: "device")
        } else {
            store.removeObject(forKey: "device")
        }
    }

    static var lastStatus: String {
        get { store.string(forKey: "status") ?? "" }
        set { store.set(newValue, forKey: "status") }
    }
}
