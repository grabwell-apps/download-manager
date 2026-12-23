import Foundation
import Network

/// An FTP server's answer: a three-digit code and its text.
struct FTPReply: Sendable {
    var code: Int
    var text: String
    var isPositive: Bool { (200...399).contains(code) }
}

struct FTPError: LocalizedError {
    var message: String
    var needsLogin = false
    /// Worth trying again (the connection dropped), as opposed to a refusal from the server.
    var isTransient = false
    var errorDescription: String? { message }
}

/// A minimal FTP client for downloading one file: plain FTP, binary mode, passive data connections,
/// resuming with REST. Commands and replies follow RFC 959; EPSV is from RFC 2428, SIZE/MDTM/REST from RFC 3659.
final class FTPClient: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "ftp.client")
    private var control: NWConnection?
    private var data: NWConnection?
    private var buffer = Data()
    private let lock = NSLock()
    private var cancelled = false

    let route: FTPRoute

    init(url: URL, route: FTPRoute = .direct) {
        self.url = url
        self.route = route
    }

    var host: String { url.host ?? "" }

    /// The proxy settings FTP links are probed with (the list's downloads get theirs from `NetworkOptions`).
    nonisolated(unsafe) private static var _defaultProxy: ProxySettings?
    private static let defaultLock = NSLock()
    static var defaultProxy: ProxySettings? {
        get { defaultLock.withLock { _defaultProxy } }
        set { defaultLock.withLock { _defaultProxy = newValue } }
    }

    /// The route for a server under some proxy settings (the Mac's own, read now, for `.system` or none).
    static func route(for host: String, proxy: ProxySettings?) -> FTPRoute {
        let settings = proxy ?? ProxySettings(kind: .system)
        let system = settings.kind == .system ? (CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) : nil
        return settings.ftpRoute(for: host, system: system)
    }

    /// The file's path for commands: relative to the login folder, as in RFC 1738 (%2F at the start means the root).
    var path: String {
        let raw = url.path(percentEncoded: false)
        return raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
    }

    // MARK: Connecting

    func connect(user: String, password: String) async throws {
        control = try await open(host: host, port: url.port ?? 21)
        let greeting = try await reply()
        guard greeting.isPositive else { throw FTPError(message: String(localized: "The FTP server refused the connection: \(greeting.text)")) }
        // An FTP proxy is told the server along with the name: "USER name@server" (":port" when it isn't 21).
        var login = user
        if case .ftpProxy = route { login += "@" + host + (url.port.map { $0 == 21 ? "" : ":\($0)" } ?? "") }
        var answer = try await command("USER \(login)")
        if answer.code == 331 || answer.code == 332 { answer = try await command("PASS \(password)") }
        guard answer.code == 230 || answer.code == 202 else {
            throw FTPError(message: String(localized: "The FTP server \(host) didn't accept the login (\(answer.text))."), needsLogin: answer.code == 530)
        }
        let type = try await command("TYPE I")
        guard type.isPositive else { throw FTPError(message: String(localized: "The FTP server can't send files in binary mode: \(type.text)")) }
    }

    /// The file's size and date, when the server tells them.
    func facts() async throws -> (size: Int64?, modified: Date?) {
        let size = try await command("SIZE \(path)")
        if size.code == 550 { throw FTPError(message: String(localized: "The FTP server says there is no such file: \(path)")) }
        let mdtm = try await command("MDTM \(path)")
        return (size.code == 213 ? Int64(size.text.trimmingCharacters(in: .whitespaces)) : nil,
                mdtm.code == 213 ? Self.mdtmDate(mdtm.text) : nil)
    }

    /// Opens a passive data connection, asks for the file from `offset`, and returns whether the server resumed there.
    func retrieve(from offset: Int64) async throws -> Bool {
        let port = try await passivePort()
        data = try await open(host: host, port: port)
        var resumed = false
        if offset > 0 {
            resumed = try await command("REST \(offset)").code == 350
        }
        let start = try await command("RETR \(path)")
        guard start.code == 125 || start.code == 150 else {
            throw FTPError(message: start.code == 550 ? String(localized: "The FTP server says there is no such file: \(path)")
                           : String(localized: "The FTP server didn't send the file: \(start.text)"))
        }
        return resumed
    }

    /// Next piece of the file, or nil at its end.
    func receive() async throws -> Data? {
        guard let data else { return nil }
        return try await withCheckedThrowingContinuation { continuation in
            data.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { content, _, isComplete, error in
                if let content, !content.isEmpty { continuation.resume(returning: content) }
                else if let error { continuation.resume(throwing: FTPError(message: String(localized: "The FTP connection broke: \(error.localizedDescription)"), isTransient: true)) }
                else if isComplete { continuation.resume(returning: nil) }
                else { continuation.resume(returning: Data()) }
            }
        }
    }

    /// After the file has arrived: the server's confirmation.
    func finishTransfer() async throws {
        data?.cancel()
        data = nil
        let done = try await reply()
        guard done.isPositive else { throw FTPError(message: String(localized: "The FTP server reported a problem: \(done.text)"), isTransient: true) }
    }

    func close() {
        lock.lock(); cancelled = true; lock.unlock()
        if let control { control.send(content: Data("QUIT\r\n".utf8), completion: .idempotent) }
        data?.cancel()
        control?.cancel()
    }

    // MARK: Plumbing

    private func passivePort() async throws -> Int {
        let extended = try await command("EPSV")
        if extended.code == 229, let port = Self.epsvPort(extended.text) { return port }
        let classic = try await command("PASV")
        if classic.code == 227, let port = Self.pasvPort(classic.text) { return port }
        throw FTPError(message: String(localized: "The FTP server doesn't offer a passive data connection (\(classic.text))."))
    }

    func command(_ line: String) async throws -> FTPReply {
        guard let control else { throw FTPError(message: String(localized: "Not connected."), isTransient: true) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            control.send(content: Data((line + "\r\n").utf8), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: FTPError(message: String(localized: "The FTP connection broke: \(error.localizedDescription)"), isTransient: true)) }
                else { continuation.resume() }
            })
        }
        return try await reply()
    }

    /// Reads one reply, joining multi-line ones ("123-…" up to "123 …").
    func reply() async throws -> FTPReply {
        let first = try await line()
        guard first.count >= 3, let code = Int(first.prefix(3)) else { throw FTPError(message: String(localized: "The FTP server sent an unexpected answer: \(first)")) }
        var text = String(first.dropFirst(4))
        if first.dropFirst(3).first == "-" {
            while true {
                let next = try await line()
                if next.hasPrefix("\(code) ") { text += "\n" + next.dropFirst(4); break }
                text += "\n" + next
            }
        }
        return FTPReply(code: code, text: text)
    }

    private func line() async throws -> String {
        while true {
            if let end = buffer.firstIndex(of: 0x0A) {
                let raw = buffer[buffer.startIndex..<end]
                buffer.removeSubrange(buffer.startIndex...end)
                return String(decoding: raw, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            }
            guard let control else { throw FTPError(message: String(localized: "Not connected."), isTransient: true) }
            let more: Data = try await withCheckedThrowingContinuation { continuation in
                control.receive(minimumIncompleteLength: 1, maximumLength: 8192) { content, _, isComplete, error in
                    if let content, !content.isEmpty { continuation.resume(returning: content) }
                    else if let error { continuation.resume(throwing: FTPError(message: String(localized: "The FTP connection broke: \(error.localizedDescription)"), isTransient: true)) }
                    else if isComplete { continuation.resume(throwing: FTPError(message: String(localized: "The FTP server closed the connection."), isTransient: true)) }
                    else { continuation.resume(returning: Data()) }
                }
            }
            buffer.append(more)
        }
    }

    /// A connection to the server (control or data), the way `route` says: directly, tunnelled through SOCKS, or
    /// to the FTP proxy (which also hands out the data connections, so its address is used for those too).
    private func open(host: String, port: Int) async throws -> NWConnection {
        switch route {
        case .direct:
            return try await openTCP(host: host, port: port)
        case .ftpProxy(let proxy, let proxyPort):
            return try await openTCP(host: proxy, port: control == nil ? proxyPort : port)
        case .socks(let proxy, let proxyPort, let version, let user, let password):
            let connection = try await openTCP(host: proxy, port: proxyPort)
            do {
                try await SOCKS.connect(connection, to: host, port: port, version: version, user: user, password: password)
            } catch {
                connection.cancel()
                throw error
            }
            return connection
        }
    }

    private func openTCP(host: String, port: Int) async throws -> NWConnection {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { throw FTPError(message: String(localized: "Bad FTP port \(port).")) }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 20
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: nil, tcp: tcp))
        let once = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume() }
                case .failed(let error), .waiting(let error):
                    if once.claim() {
                        connection.cancel()
                        continuation.resume(throwing: FTPError(message: String(localized: "Couldn't connect to the FTP server \(host): \(error.localizedDescription)"),
                                                               isTransient: true))
                    }
                case .cancelled:
                    if once.claim() { continuation.resume(throwing: FTPError(message: String(localized: "Stopped."), isTransient: false)) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            lock.lock(); let stop = cancelled; lock.unlock()
            if stop { connection.cancel() }
        }
        return connection
    }

    // MARK: Parsing

    /// "229 Entering Extended Passive Mode (|||6446|)"
    static func epsvPort(_ text: String) -> Int? {
        guard let open = text.firstIndex(of: "(") else { return nil }
        let inside = text[text.index(after: open)...].prefix { $0 != ")" }
        let fields = inside.split(separator: inside.first ?? "|", omittingEmptySubsequences: false)
        return fields.compactMap { Int($0) }.first
    }

    /// "227 Entering Passive Mode (127,0,0,1,25,10)": the last two numbers make the port.
    static func pasvPort(_ text: String) -> Int? {
        let numbers = text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard numbers.count >= 6 else { return nil }
        let p = numbers.suffix(2).map { $0 }
        return p[0] * 256 + p[1]
    }

    /// "20240131120000" (UTC, maybe with fractions) from MDTM.
    static func mdtmDate(_ text: String) -> Date? {
        let digits = text.trimmingCharacters(in: .whitespaces).prefix(14)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMddHHmmss"
        return f.date(from: String(digits))
    }

    /// The same date written the HTTP way, so file dates and version checks work like for web downloads.
    static func httpDateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f.string(from: date)
    }
}

/// Lets exactly one caller through (for continuations that several callbacks could resume).
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// The client side of a SOCKS proxy's handshake (RFC 1928 for version 5 without a login; SOCKS 4a for version 4),
/// on a connection already open to the proxy. Afterwards the connection reaches the server.
enum SOCKS {
    static func connect(_ connection: NWConnection, to host: String, port: Int, version: Int,
                        user: String? = nil, password: String? = nil) async throws {
        let name = Array(host.utf8.prefix(255))
        let hi = UInt8((port >> 8) & 0xFF), lo = UInt8(port & 0xFF)
        if version == 4 {
            // 4a: a made-up address 0.0.0.1 says "the name follows"; the user name (if any) is the user id.
            let id = Array((user ?? "").utf8.prefix(255)).filter { $0 != 0 }
            try await send(connection, [4, 1, hi, lo, 0, 0, 0, 1] + id + [0] + name + [0])
            let answer = try await read(connection, 8)
            guard answer[1] == 0x5A else { throw FTPError(message: String(localized: "The SOCKS proxy refused to connect to \(host) (code \(answer[1]))."), isTransient: true) }
            return
        }
        // Methods offered: no login, and user name/password when there is one (RFC 1929).
        try await send(connection, user == nil ? [5, 1, 0] : [5, 2, 0, 2])
        let method = try await read(connection, 2)
        guard method[0] == 5 else { throw FTPError(message: String(localized: "The SOCKS proxy answered in a way that isn't understood.")) }
        switch method[1] {
        case 0:
            break
        case 2 where user != nil:
            let u = Array(user!.utf8.prefix(255)), p = Array((password ?? "").utf8.prefix(255))
            try await send(connection, [1, UInt8(u.count)] + u + [UInt8(p.count)] + p)
            let answer = try await read(connection, 2)
            guard answer[1] == 0 else {
                throw FTPError(message: String(localized: "The SOCKS proxy didn't accept the user name and password (Settings › Proxy)."))
            }
        case 0xFF:
            throw FTPError(message: user == nil ? String(localized: "The SOCKS proxy wants a user name and password: add them in Settings › Proxy.")
                           : String(localized: "The SOCKS proxy accepts none of the ways to log in that \(Branding.appName) knows."))
        default:
            throw FTPError(message: String(localized: "The SOCKS proxy answered in a way that isn't understood."))
        }
        try await send(connection, [5, 1, 0, 3, UInt8(name.count)] + name + [hi, lo])
        let head = try await read(connection, 4)
        guard head[0] == 5, head[1] == 0 else {
            let reasons = [1: String(localized: "a general failure"), 2: String(localized: "its rules"), 3: String(localized: "the network being unreachable"),
                           4: String(localized: "the server being unreachable"), 5: String(localized: "the connection being refused"),
                           6: String(localized: "a time-out"), 7: String(localized: "an unsupported command"), 8: String(localized: "an unsupported address")]
            throw FTPError(message: String(localized: "The SOCKS proxy couldn't reach \(host) (\(reasons[Int(head[1])] ?? String(localized: "code \(Int(head[1]))")))."), isTransient: true)
        }
        // The address the proxy used: skip it.
        switch head[3] {
        case 1: _ = try await read(connection, 4 + 2)
        case 4: _ = try await read(connection, 16 + 2)
        case 3: let n = try await read(connection, 1); _ = try await read(connection, Int(n[0]) + 2)
        default: throw FTPError(message: String(localized: "The SOCKS proxy answered in a way that isn't understood."))
        }
    }

    private static func send(_ connection: NWConnection, _ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: FTPError(message: String(localized: "The SOCKS proxy connection broke: \(error.localizedDescription)"), isTransient: true)) }
                else { continuation.resume() }
            })
        }
    }

    private static func read(_ connection: NWConnection, _ count: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { content, _, _, error in
                if let content, content.count == count { continuation.resume(returning: [UInt8](content)) }
                else { continuation.resume(throwing: FTPError(message: error.map { String(localized: "The SOCKS proxy closed the connection: \($0.localizedDescription)") }
                                                              ?? String(localized: "The SOCKS proxy closed the connection."), isTransient: true)) }
            }
        }
    }
}

extension LinkProbe {
    /// Name, size and whether it can resume, for an ftp:// link (anonymous unless the link names a user).
    static func probeFTP(_ url: URL) async throws -> LinkInfo {
        let client = FTPClient(url: url, route: FTPClient.route(for: url.host ?? "", proxy: FTPClient.defaultProxy))
        defer { client.close() }
        try await client.connect(user: url.user(percentEncoded: false) ?? "anonymous",
                                 password: url.password(percentEncoded: false) ?? "anonymous@")
        let facts = try await client.facts()
        return LinkInfo(fileName: FileNaming.name(fromURL: url) ?? "download", size: facts.size, mimeType: nil, resumable: true,
                        etag: nil, lastModified: facts.modified.map(FTPClient.httpDateText))
    }
}

/// Downloads one file over FTP with one connection, resuming where it left off.
public final class FTPTask: Transfer, @unchecked Sendable {
    private let lock = NSLock()
    private var item: DownloadItem
    private let limiter: SpeedLimiter?
    private let ownLimiter = SpeedLimiter()
    private let names: NameRegistry
    private let network: NetworkOptions
    private let ignoresDateChanges: Bool
    private let onUpdate: (DownloadTask.Update) -> Void
    private var client: FTPClient?
    private var job: Task<Void, Never>?
    private var stopped = false
    private var lastReport = Date.distantPast
    private var samples: [(Date, Int64)] = []
    private var connection = ConnectionInfo(number: 1, start: 0, end: nil, received: 0, state: "Connecting…", isActive: true)

    public init(item: DownloadItem, limiter: SpeedLimiter?, names: NameRegistry, ignoresDateChanges: Bool = false,
                network: NetworkOptions = NetworkOptions(), onUpdate: @escaping (DownloadTask.Update) -> Void) {
        self.item = item
        self.limiter = limiter
        self.names = names
        self.network = network
        self.ignoresDateChanges = ignoresDateChanges
        self.onUpdate = onUpdate
        ownLimiter.setLimit(item.speedLimit)
    }

    public var snapshot: DownloadItem { lock.withLock { item } }

    public func start() {
        job = Task.detached { [self] in await run() }
    }

    public func pause() { stop(status: .paused, message: nil) }

    public func cancelAndDiscard() {
        stop(status: .paused, message: nil)
        try? FileManager.default.removeItem(at: snapshot.partialFile)
    }

    public func setSpeedLimit(_ bytesPerSecond: Double?, keep: Bool) {
        lock.lock()
        item.speedLimit = bytesPerSecond
        item.keepsSpeedLimit = keep
        lock.unlock()
        ownLimiter.setLimit(bytesPerSecond)
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func stop(status: DownloadStatus, message: String?, needsLogin: Bool = false) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        item.status = status
        item.errorMessage = message
        if needsLogin { item.needsLogin = true }
        if status == .paused, item.keepsSpeedLimit != true { item.speedLimit = nil }
        connection.isActive = false
        connection.state = status == .paused ? String(localized: "Paused") : String(localized: "Stopped")
        let client = client
        lock.unlock()
        client?.close()
        job?.cancel()
        report(force: true)
    }

    private func run() async {
        var attempt = 0
        while !isStopped {
            do {
                try await transfer()
                return
            } catch let error as FTPError where error.isTransient && attempt < DownloadTask.maxRetries {
                attempt += 1
                guard !isStopped else { return }
                update { $0.errorMessage = error.message + " " + String(localized: "Trying again (\(attempt) of \(DownloadTask.maxRetries))…") }
                try? await Task.sleep(nanoseconds: UInt64(min(30, 2 << attempt)) * 1_000_000_000)
            } catch let error as FTPError {
                stop(status: .failed, message: error.message, needsLogin: error.needsLogin)
                return
            } catch {
                stop(status: .failed, message: error.localizedDescription)
                return
            }
        }
    }

    private func update(_ change: (inout DownloadItem) -> Void) {
        lock.lock(); change(&item); lock.unlock()
        report(force: true)
    }

    private func transfer() async throws {
        let url = snapshot.url
        let client = FTPClient(url: url, route: FTPClient.route(for: url.host ?? "", proxy: network.proxy))
        lock.withLock { self.client = client; connection.state = "Connecting…" }
        defer { client.close() }
        if isStopped { return }
        let login = network.login?(snapshot.id, url)
        try await client.connect(user: login?.user ?? url.user(percentEncoded: false) ?? "anonymous",
                                 password: login?.password ?? url.password(percentEncoded: false) ?? "anonymous@")
        let facts = try await client.facts()
        let modified = facts.modified.map(FTPClient.httpDateText)
        let fm = FileManager.default

        let partial: URL = lock.withLock {
            if item.fileName.isEmpty {
                let name = FileNaming.sanitize(FileNaming.name(fromURL: url) ?? "") ?? "download"
                item.requestedName = name
                item.fileName = names.claim(name, in: item.folder)
            }
            // A different size or date than when it started: the file changed, start again.
            if let old = item.server, fm.fileExists(atPath: item.partialFile.path),
               (old.totalBytes != nil && facts.size != nil && old.totalBytes != facts.size)
                || (!ignoresDateChanges && old.lastModified != nil && modified != nil && old.lastModified != modified) {
                try? fm.removeItem(at: item.partialFile)
                item.streamedBytes = 0
                item.errorMessage = DownloadTask.fileChangedMessage
            }
            item.server = ServerInfo(totalBytes: facts.size, acceptsRanges: true, lastModified: modified)
            item.segments = []
            return item.partialFile
        }

        let onDisk = ((try? fm.attributesOfItem(atPath: partial.path))?[.size] as? NSNumber)?.int64Value ?? 0
        let resumed = try await client.retrieve(from: onDisk)
        let offset = resumed ? onDisk : 0
        try fm.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: partial.path) { fm.createFile(atPath: partial.path, contents: nil) }
        let file = try FileHandle(forWritingTo: partial)
        defer { try? file.close() }
        try file.truncate(atOffset: UInt64(offset))
        try file.seek(toOffset: UInt64(offset))
        lock.withLock {
            item.streamedBytes = offset
            if item.server?.acceptsRanges == true, offset == 0, onDisk > 0 { item.server?.acceptsRanges = false }
            connection = ConnectionInfo(number: 1, start: offset, end: facts.size.map { $0 - 1 }, received: 0, state: String(localized: "Receiving data…"), isActive: true)
        }
        report(force: true)

        while let chunk = try await client.receive() {
            if isStopped { return }
            guard !chunk.isEmpty else { continue }
            try file.write(contentsOf: chunk)
            lock.withLock {
                item.streamedBytes += Int64(chunk.count)
                connection.received += Int64(chunk.count)
                if item.errorMessage?.hasPrefix(DownloadTask.fileChangedMessage) != true { item.errorMessage = nil }
                samples.append((Date(), item.streamedBytes))
            }
            report(force: false)
            let wait = max(limiter?.consume(chunk.count) ?? 0, ownLimiter.consume(chunk.count))
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        }
        if isStopped { return }
        try await client.finishTransfer()
        try file.synchronize()
        let got = snapshot.streamedBytes
        if let size = facts.size, got != size {
            throw FTPError(message: String(localized: "The FTP connection ended after \(Int(got)) of \(Int(size)) bytes."), isTransient: true)
        }
        try finish()
    }

    private func finish() throws {
        lock.lock()
        let fm = FileManager.default
        // Taken before a name clash below renames the download (the unfinished file keeps the name it had).
        let partial = item.partialFile
        var destination = item.destination
        if item.replacesExisting == true, fm.fileExists(atPath: destination.path) {
            if DownloadTask.trashesReplacedFiles { try? fm.trashItem(at: destination, resultingItemURL: nil) } else { try? fm.removeItem(at: destination) }
        }
        if fm.fileExists(atPath: destination.path) {
            names.release(item.fileName, in: item.folder)
            item.fileName = names.claim(item.fileName, in: item.folder)
            destination = item.destination
        }
        do {
            try fm.createDirectory(at: item.folder, withIntermediateDirectories: true)
            try fm.moveItem(at: partial, to: destination)
        } catch {
            lock.unlock()
            stop(status: .failed, message: String(localized: "Couldn't move the finished file into place: \(error.localizedDescription)"))
            return
        }
        FileMarks.markDownloaded(destination, from: item.url, referrer: item.referrer)
        if DownloadTask.usesServerFileDate, let date = item.server?.lastModified.flatMap(DownloadTask.httpDate) {
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: destination.path)
        }
        item.status = .completed
        item.dateCompleted = Date()
        item.errorMessage = nil
        stopped = true
        connection.isActive = false
        connection.state = String(localized: "Finished its part")
        lock.unlock()
        report(force: true)
    }

    private func report(force: Bool) {
        lock.lock()
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) >= 0.25 else { lock.unlock(); return }
        lastReport = now
        samples.removeAll { now.timeIntervalSince($0.0) > 3 }
        var rate = 0.0
        if !stopped, let first = samples.first, let last = samples.last, last.0 > first.0 {
            rate = Double(last.1 - first.1) / last.0.timeIntervalSince(first.0)
        }
        let update = DownloadTask.Update(item: item, bytesPerSecond: rate, activeConnections: stopped ? 0 : 1, connections: [connection])
        lock.unlock()
        let callback = onUpdate
        DispatchQueue.main.async { callback(update) }
    }
}
