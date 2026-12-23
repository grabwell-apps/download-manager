import Foundation
import os
import Network

/// A tiny SOCKS 5 and SOCKS 4a proxy on 127.0.0.1 for tests: it records where each connection asked to go,
/// connects there and passes bytes both ways. With `login`, SOCKS 5 clients must log in (RFC 1929) and
/// SOCKS 4a clients must send the user name.
final class SOCKSTestProxy: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "socks.test.proxy")
    private let lock = NSLock()
    private var _targets: [String] = []
    private var _versions: [Int] = []
    private var _users: [String] = []
    private let login: (user: String, password: String)?

    /// A name the proxy resolves to 127.0.0.1 (and nothing else can).
    static let testHost = "socks-test.invalid"

    /// The user name each connection logged in with ("" for none).
    var users: [String] { lock.withLock { _users } }

    /// "host:port" per tunnelled connection, in order.
    var targets: [String] { lock.withLock { _targets } }
    var versions: [Int] { lock.withLock { _versions } }

    init(login: (user: String, password: String)? = nil) throws {
        self.login = login
        listener = try NWListener(using: FTPTestServer.localParameters())
    }

    func start() async throws -> Int {
        Int(try await FTPTestServer.ready(listener, queue: queue) { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            Task { await self.serve(connection) }
        })
    }

    func stop() { listener.cancel() }

    private func serve(_ client: NWConnection) async {
        do {
            let first = try await read(client, 1)[0]
            let host: String, port: Int
            var user = ""
            if first == 5 {
                let count = try await read(client, 1)[0]
                let methods = try await read(client, Int(count))
                if let login {
                    guard methods.contains(2) else { try await send(client, [5, 0xFF]); client.cancel(); return }
                    try await send(client, [5, 2])
                    _ = try await read(client, 1)
                    let u = String(decoding: try await read(client, Int(try await read(client, 1)[0])), as: UTF8.self)
                    let p = String(decoding: try await read(client, Int(try await read(client, 1)[0])), as: UTF8.self)
                    guard u == login.user, p == login.password else { try await send(client, [1, 1]); client.cancel(); return }
                    try await send(client, [1, 0])
                    user = u
                } else {
                    try await send(client, [5, 0])
                }
                let head = try await read(client, 4)
                guard head[1] == 1, head[3] == 3 else { client.cancel(); return }
                let length = try await read(client, 1)[0]
                host = String(decoding: try await read(client, Int(length)), as: UTF8.self)
                let p = try await read(client, 2)
                port = Int(p[0]) << 8 | Int(p[1])
            } else if first == 4 {
                let head = try await read(client, 7)
                port = Int(head[1]) << 8 | Int(head[2])
                user = String(decoding: try await readToZero(client), as: UTF8.self)
                host = String(decoding: try await readToZero(client), as: UTF8.self)
                if let login, user != login.user { try await send(client, [0, 0x5D, 0, 0, 0, 0, 0, 0]); client.cancel(); return }
            } else {
                client.cancel(); return
            }
            lock.withLock { _targets.append("\(host):\(port)"); _versions.append(Int(first)); _users.append(user) }
            // A made-up name only this proxy knows, so a client can't connect around it.
            let server = NWConnection(host: NWEndpoint.Host(host == Self.testHost ? "127.0.0.1" : host), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
            try await ready(server)
            try await send(client, first == 5 ? [5, 0, 0, 1, 127, 0, 0, 1, 0, 0] : [0, 0x5A, 0, 0, 0, 0, 0, 0])
            pipe(client, server)
            pipe(server, client)
        } catch {
            client.cancel()
        }
    }

    private func pipe(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            if let data, !data.isEmpty { to.send(content: data, completion: .contentProcessed { _ in }) }
            if done || error != nil {
                to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in to.cancel() })
                from.cancel()
            } else {
                self?.pipe(from, to)
            }
        }
    }

    private func ready(_ connection: NWConnection) async throws {
        let done = OSAllocatedUnfairLock(initialState: false)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                let result: Result<Void, Error>?
                switch state {
                case .ready: result = .success(())
                case .failed(let e), .waiting(let e): result = .failure(e)
                default: result = nil
                }
                guard let result, done.withLock({ was in defer { was = true }; return !was }) else { return }
                c.resume(with: result)
            }
            connection.start(queue: queue)
        }
    }

    private func read(_ connection: NWConnection, _ count: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count { c.resume(returning: [UInt8](data)) } else { c.resume(throwing: error ?? URLError(.networkConnectionLost)) }
            }
        }
    }

    private func readToZero(_ connection: NWConnection) async throws -> [UInt8] {
        var out: [UInt8] = []
        while true {
            let b = try await read(connection, 1)[0]
            if b == 0 { return out }
            out.append(b)
        }
    }

    private func send(_ connection: NWConnection, _ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            })
        }
    }
}
