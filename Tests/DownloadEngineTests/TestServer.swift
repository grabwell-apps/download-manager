import Foundation
import Network

/// A tiny HTTP/1.1 server on 127.0.0.1 for engine tests. One request per connection.
final class TestServer: @unchecked Sendable {
    struct Config {
        var body: Data
        var supportsRanges = true
        var etag: String? = "\"v1\""
        var contentDisposition: String?
        var contentType = "application/octet-stream"
        /// Per-connection send rate; nil sends as fast as possible.
        var bytesPerSecond: Int?
        /// Answer 503 to connections beyond this many at once.
        var maxConnections: Int?
        /// Bodies for specific paths (without the query); other paths get `body`.
        var routes: [String: Data] = [:]
        /// Content types for specific paths; others get `contentType`.
        var routeTypes: [String: String] = [:]
        /// Answer 404 for paths not in `routes` (a small web site rather than one file).
        var onlyRoutes = false
        /// Require this Basic login ("user:password"); otherwise answer 401.
        var basicLogin: String?
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.server")
    private let lock = NSLock()
    private var _config: Config
    private var _requests: [(path: String, range: String?, ifRange: String?)] = []
    private var open = 0

    var config: Config {
        get { lock.lock(); defer { lock.unlock() }; return _config }
        set { lock.lock(); _config = newValue; lock.unlock() }
    }

    var requests: [(path: String, range: String?, ifRange: String?)] {
        lock.lock(); defer { lock.unlock() }; return _requests
    }

    init(_ config: Config) throws {
        _config = config
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start() async throws -> URL {
        let ready = AsyncStream<UInt16> { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                if case .ready = state, let port = self?.listener.port?.rawValue { continuation.yield(port); continuation.finish() }
                if case .failed = state { continuation.finish() }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        for await port in ready { return URL(string: "http://127.0.0.1:\(port)")! }
        throw URLError(.cannotConnectToHost)
    }

    func stop() { listener.cancel() }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHead(connection, buffer: Data())
    }

    private func receiveHead(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(connection, head: String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            } else if done || error != nil {
                connection.cancel()
            } else {
                self.receiveHead(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let config = self.config
        lock.lock()
        _requests.append((path, headers["range"], headers["if-range"]))
        open += 1
        let tooMany = config.maxConnections.map { open > $0 } ?? false
        lock.unlock()

        if let login = config.basicLogin, headers["authorization"] != "Basic " + Data(login.utf8).base64EncodedString() {
            send(connection, head: "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"test\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                 body: Data(), rate: nil)
            return
        }
        if path.hasPrefix("/missing") || tooMany {
            let status = tooMany ? "503 Service Unavailable" : "404 Not Found"
            send(connection, head: "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", body: Data(), rate: nil)
            return
        }

        let routePath = String(path.split(separator: "?", maxSplits: 1).first ?? "")
        if config.onlyRoutes, config.routes[routePath] == nil {
            send(connection, head: "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", body: Data(), rate: nil)
            return
        }
        let body = config.routes[routePath] ?? config.body
        let contentType = config.routeTypes[routePath] ?? config.contentType
        var status = "200 OK"
        var slice = body[...]
        var extra = ""
        if config.supportsRanges, let range = headers["range"], range.hasPrefix("bytes="),
           headers["if-range"] == nil || headers["if-range"] == config.etag {
            let spec = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            var start = Int(spec[0]) ?? 0
            var end = spec.count > 1 && !spec[1].isEmpty ? min(Int(spec[1])!, body.count - 1) : body.count - 1
            if spec[0].isEmpty, spec.count > 1, let suffix = Int(spec[1]) {
                // "bytes=-N": the last N bytes.
                start = max(0, body.count - suffix)
                end = body.count - 1
            }
            if start >= body.count {
                send(connection, head: "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(body.count)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", body: Data(), rate: nil)
                return
            }
            status = "206 Partial Content"
            slice = body[start...end]
            extra += "Content-Range: bytes \(start)-\(end)/\(body.count)\r\n"
        }
        if config.supportsRanges { extra += "Accept-Ranges: bytes\r\n" }
        if let etag = config.etag { extra += "ETag: \(etag)\r\n" }
        if let cd = config.contentDisposition { extra += "Content-Disposition: \(cd)\r\n" }
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(slice.count)\r\n\(extra)Connection: close\r\n\r\n"
        send(connection, head: head, body: Data(slice), rate: config.bytesPerSecond)
    }

    private func send(_ connection: NWConnection, head: String, body: Data, rate: Int?) {
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            guard error == nil else { self?.close(connection); return }
            self?.sendBody(connection, body: body, offset: 0, rate: rate)
        })
    }

    private func sendBody(_ connection: NWConnection, body: Data, offset: Int, rate: Int?) {
        guard offset < body.count else {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.close(connection)
            })
            return
        }
        let chunk = rate.map { max(1024, $0 / 20) } ?? 256 * 1024
        let end = min(body.count, offset + chunk)
        connection.send(content: body.subdata(in: offset..<end), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            guard error == nil else { self.close(connection); return }
            if rate != nil {
                self.queue.asyncAfter(deadline: .now() + 0.05) { self.sendBody(connection, body: body, offset: end, rate: rate) }
            } else {
                self.sendBody(connection, body: body, offset: end, rate: rate)
            }
        })
    }

    private func close(_ connection: NWConnection) {
        connection.cancel()
        lock.lock(); open -= 1; lock.unlock()
    }
}

/// Deterministic test bytes.
func testBytes(_ count: Int, seed: UInt8 = 7) -> Data {
    var data = Data(count: count)
    var x = UInt32(seed) | 0x1000
    data.withUnsafeMutableBytes { raw in
        for i in 0..<count {
            x = x &* 1_664_525 &+ 1_013_904_223
            raw[i] = UInt8(truncatingIfNeeded: x >> 24)
        }
    }
    return data
}
