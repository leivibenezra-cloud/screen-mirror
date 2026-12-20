import Foundation
import Network

/// A tiny HTTP server that lives inside the broadcast extension.
/// The TV (or its web browser) pulls the live picture from it.
final class HTTPServer {
    struct Request {
        let method: String
        let path: String
        let headers: [String: String]
    }

    enum StreamKind { case ts, mjpeg, aac, pcm }

    enum Response {
        case data(status: String, headers: [String: String], body: Data)
        case stream(headers: [String: String], kind: StreamKind)

        static let notFound = Response.data(status: "404 Not Found", headers: ["Content-Type": "text/plain"], body: Data("not found".utf8))
    }

    final class Client {
        let connection: NWConnection
        let kind: StreamKind
        var pending = 0
        var waitingForKey: Bool
        init(connection: NWConnection, kind: StreamKind) {
            self.connection = connection
            self.kind = kind
            self.waitingForKey = (kind == .ts)
        }
    }

    let queue = DispatchQueue(label: "mirror.http")
    private(set) var port: UInt16 = 0
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]

    /// Called on `queue`.
    var handler: ((Request) -> Response)?
    /// Called on `queue` whenever a streaming client joins or leaves.
    var onClientsChanged: (() -> Void)?
    var onReady: ((UInt16) -> Void)?

    /// Drop data for a client that has this much unsent (slow Wi-Fi). Pictures are dropped early,
    /// so they never crowd out the sound.
    private func maxPending(_ kind: StreamKind) -> Int {
        switch kind {
        case .ts: return 3_000_000
        case .mjpeg: return 350_000
        case .aac: return 200_000
        case .pcm: return 400_000
        }
    }

    func start(port: UInt16 = 8080) {
        queue.async { self.listen(port: port, attempt: 0) }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for c in clients.values { c.connection.cancel() }
            clients.removeAll()
        }
    }

    func clientCount(_ kind: StreamKind) -> Int {
        clients.values.filter { $0.kind == kind }.count
    }

    /// Must be called on `queue`.
    func broadcast(_ kind: StreamKind, data: Data, isKey: Bool) {
        for client in clients.values where client.kind == kind {
            if client.waitingForKey {
                if !isKey { continue }
                client.waitingForKey = false
            }
            if client.pending > maxPending(kind) {
                // The receiver is too slow. Skip, and for video restart at the next keyframe.
                if kind == .ts { client.waitingForKey = true }
                continue
            }
            client.pending += data.count
            let size = data.count
            client.connection.send(content: data, completion: .contentProcessed { [weak self, weak client] error in
                guard let self, let client else { return }
                client.pending -= size
                if error != nil { self.remove(client) }
            })
        }
    }

    // MARK: - Internals

    private func listen(port: UInt16, attempt: Int) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let l = try? NWListener(using: params, on: nwPort) else {
            if attempt < 5 { listen(port: port + 1, attempt: attempt + 1) }
            return
        }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.port = port
                self.onReady?(port)
            case .failed:
                l?.cancel()
                if attempt < 5 { self.listen(port: port + 1, attempt: attempt + 1) }
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener = l
        l.start(queue: queue)
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        readHeader(c, buffer: Data())
    }

    private func readHeader(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self)
                self.handle(c, head: head)
            } else if error != nil || isComplete || buf.count > 16_384 {
                c.cancel()
            } else {
                self.readHeader(c, buffer: buf)
            }
        }
    }

    private func handle(_ c: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { c.cancel(); return }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let i = line.firstIndex(of: ":") else { continue }
            let key = line[line.startIndex..<i].trimmingCharacters(in: .whitespaces).lowercased()
            headers[key] = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        let method = String(parts[0]).uppercased()
        var path = String(parts[1])
        if let q = path.firstIndex(of: "?") { path = String(path[path.startIndex..<q]) }

        let response = handler?(Request(method: method, path: path, headers: headers)) ?? .notFound

        switch response {
        case let .data(status, hdrs, body):
            var h = hdrs
            h["Content-Length"] = String(body.count)
            h["Connection"] = "close"
            h["Cache-Control"] = "no-cache, no-store"
            var out = Self.head(status, h)
            if method != "HEAD" { out.append(body) }
            c.send(content: out, completion: .contentProcessed { _ in c.cancel() })

        case let .stream(hdrs, kind):
            var h = hdrs
            h["Connection"] = "close"
            h["Cache-Control"] = "no-cache, no-store"
            let out = Self.head("200 OK", h)
            if method == "HEAD" {
                c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
                return
            }
            let client = Client(connection: c, kind: kind)
            clients[ObjectIdentifier(client)] = client
            c.send(content: out, completion: .contentProcessed { _ in })
            c.stateUpdateHandler = { [weak self, weak client] state in
                switch state {
                case .failed, .cancelled:
                    if let self, let client { self.remove(client) }
                default:
                    break
                }
            }
            watchForClose(client)
            onClientsChanged?()
        }
    }

    /// Keeps reading so we notice when the TV hangs up.
    private func watchForClose(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak client] _, _, isComplete, error in
            guard let self, let client else { return }
            if isComplete || error != nil {
                self.remove(client)
            } else {
                self.watchForClose(client)
            }
        }
    }

    private func remove(_ client: Client) {
        guard clients.removeValue(forKey: ObjectIdentifier(client)) != nil else { return }
        client.connection.cancel()
        onClientsChanged?()
    }

    private static func head(_ status: String, _ headers: [String: String]) -> Data {
        var s = "HTTP/1.1 \(status)\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "\r\n"
        return Data(s.utf8)
    }
}
