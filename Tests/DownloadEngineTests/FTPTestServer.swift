import Foundation
import Network

/// A tiny FTP server for tests: login, TYPE, SIZE, MDTM, EPSV/PASV, REST and RETR on 127.0.0.1.
final class FTPTestServer: @unchecked Sendable {
    struct Config {
        var files: [String: Data]
        /// nil accepts any login.
        var login: (user: String, password: String)?
        var bytesPerSecond: Int?
        var modified = "20240131120000"
        var offersEPSV = true
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "ftp.test.server")
    private let lock = NSLock()
    private var _config: Config
    private var _commands: [String] = []

    var config: Config {
        get { lock.withLock { _config } }
        set { lock.withLock { _config = newValue } }
    }

    /// Every command received, passwords included (it's a test).
    var commands: [String] { lock.withLock { _commands } }

    init(_ config: Config) throws {
        _config = config
        listener = try NWListener(using: Self.localParameters())
    }

    static func localParameters() -> NWParameters {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        return params
    }

    func start() async throws -> URL {
        let port = try await Self.ready(listener, queue: queue) { [weak self] connection in self?.accept(connection) }
        return URL(string: "ftp://127.0.0.1:\(port)")!
    }

    func stop() { listener.cancel() }

    static func ready(_ listener: NWListener, queue: DispatchQueue, onConnection: @escaping (NWConnection) -> Void) async throws -> UInt16 {
        let ready = AsyncStream<UInt16> { continuation in
            listener.stateUpdateHandler = { state in
                if case .ready = state, let port = listener.port?.rawValue { continuation.yield(port); continuation.finish() }
                if case .failed = state { continuation.finish() }
            }
        }
        listener.newConnectionHandler = onConnection
        listener.start(queue: queue)
        for await port in ready { return port }
        throw URLError(.cannotConnectToHost)
    }

    /// One client's control connection.
    private final class Session {
        let control: NWConnection
        var buffer = Data()
        var user = ""
        var loggedIn = false
        var offset: Int64 = 0
        var dataListener: NWListener?
        var data: NWConnection?
        var waiting: (() -> Void)?
        init(_ control: NWConnection) { self.control = control }
    }

    private func accept(_ connection: NWConnection) {
        let session = Session(connection)
        connection.start(queue: queue)
        send(session, "220 Test FTP server ready")
        read(session)
    }

    private func send(_ session: Session, _ line: String) {
        session.control.send(content: Data((line + "\r\n").utf8), completion: .contentProcessed { _ in })
    }

    private func read(_ session: Session) {
        session.control.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data { session.buffer.append(data) }
            while let end = session.buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: session.buffer[session.buffer.startIndex..<end], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                session.buffer.removeSubrange(session.buffer.startIndex...end)
                self.handle(session, line)
            }
            if done || error != nil { session.control.cancel(); session.data?.cancel(); session.dataListener?.cancel() } else { self.read(session) }
        }
    }

    private func handle(_ session: Session, _ line: String) {
        lock.withLock { _commands.append(line) }
        let config = self.config
        let verb = line.split(separator: " ").first.map { $0.uppercased() } ?? ""
        let argument = line.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        if !session.loggedIn, !["USER", "PASS", "QUIT"].contains(verb) { return send(session, "530 Please log in") }
        switch verb {
        case "USER":
            session.user = argument
            send(session, "331 Password please")
        case "PASS":
            if let login = config.login, login.user != session.user || login.password != argument {
                send(session, "530 Login incorrect")
            } else {
                session.loggedIn = true
                send(session, "230 Logged in")
            }
        case "TYPE":
            send(session, "200 Type set")
        case "SIZE":
            if let file = config.files[argument] { send(session, "213 \(file.count)") } else { send(session, "550 No such file") }
        case "MDTM":
            send(session, config.files[argument] != nil ? "213 \(config.modified)" : "550 No such file")
        case "EPSV", "PASV":
            if verb == "EPSV" && !config.offersEPSV { return send(session, "500 EPSV not understood") }
            openData(session) { [weak self] port in
                guard let self else { return }
                self.send(session, verb == "EPSV" ? "229 Entering Extended Passive Mode (|||\(port)|)"
                                                  : "227 Entering Passive Mode (127,0,0,1,\(port / 256),\(port % 256))")
            }
        case "REST":
            session.offset = Int64(argument) ?? 0
            send(session, "350 Restarting at \(session.offset)")
        case "RETR":
            guard let file = config.files[argument] else { return send(session, "550 No such file") }
            let offset = Int(min(Int64(file.count), session.offset))
            session.offset = 0
            send(session, "150 Opening binary connection")
            let go: () -> Void = { [weak self] in self?.sendFile(session, Data(file[offset...]), rate: config.bytesPerSecond) }
            if session.data != nil { go() } else { session.waiting = go }
        case "QUIT":
            send(session, "221 Bye")
            session.control.cancel()
        default:
            send(session, "502 Not implemented")
        }
    }

    private func openData(_ session: Session, then: @escaping (UInt16) -> Void) {
        session.dataListener?.cancel()
        session.data = nil
        guard let listener = try? NWListener(using: Self.localParameters()) else { return send(session, "425 Can't open data connection") }
        session.dataListener = listener
        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port?.rawValue { then(port) }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: self.queue)
            session.data = connection
            listener.cancel()
            if let waiting = session.waiting { session.waiting = nil; waiting() }
        }
        listener.start(queue: queue)
    }

    private func sendFile(_ session: Session, _ body: Data, rate: Int?) {
        guard let data = session.data else { return }
        let chunk = 16 * 1024
        func piece(_ at: Int) {
            guard at < body.count else {
                data.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                    data.cancel()
                    session.data = nil
                    self?.send(session, "226 Transfer complete")
                })
                return
            }
            let end = min(body.count, at + chunk)
            data.send(content: body[at..<end], completion: .contentProcessed { [weak self] error in
                guard let self, error == nil, data.state == .ready else { return }
                if let rate {
                    self.queue.asyncAfter(deadline: .now() + Double(end - at) / Double(rate)) { piece(end) }
                } else {
                    piece(end)
                }
            })
        }
        piece(0)
    }
}
