import Foundation

/// A shared bandwidth budget (token bucket). Thread-safe.
public final class SpeedLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytesPerSecond: Double?
    private var tokens: Double = 0
    private var last = Date()

    public init(bytesPerSecond: Double? = nil) {
        self.bytesPerSecond = bytesPerSecond
    }

    /// nil turns the limit off.
    public func setLimit(_ value: Double?) {
        lock.lock(); defer { lock.unlock() }
        bytesPerSecond = value.flatMap { $0 > 0 ? $0 : nil }
        tokens = 0
        last = Date()
    }

    public var limit: Double? {
        lock.lock(); defer { lock.unlock() }
        return bytesPerSecond
    }

    /// Takes `bytes` from the budget and returns how long the caller should wait before reading more.
    public func consume(_ bytes: Int, now: Date = Date()) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        guard let rate = bytesPerSecond else { return 0 }
        tokens = min(rate, tokens + now.timeIntervalSince(last) * rate) // at most one second of burst
        last = now
        tokens -= Double(bytes)
        return tokens < 0 ? -tokens / rate : 0
    }
}

/// File paths claimed by downloads, so two downloads of "setup.dmg" into one folder never share a file.
/// Thread-safe: downloads claim names from their own queues.
public final class NameRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed: Set<String> = []

    public init() {}

    /// Picks a free variant of `name` in `folder` (checking the disk too) and claims it.
    public func claim(_ name: String, in folder: URL) -> String {
        lock.lock(); defer { lock.unlock() }
        let taken = Set(claimed.compactMap { path -> String? in
            let url = URL(fileURLWithPath: path)
            return url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path ? url.lastPathComponent : nil
        })
        let unique = FileNaming.unique(name, in: folder, reserved: taken)
        claimed.insert(folder.appendingPathComponent(unique).standardizedFileURL.path)
        return unique
    }

    /// Records a name that is already decided (e.g. downloads loaded from disk).
    public func reserve(_ name: String, in folder: URL) {
        guard !name.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        claimed.insert(folder.appendingPathComponent(name).standardizedFileURL.path)
    }

    public func release(_ name: String, in folder: URL) {
        lock.lock(); defer { lock.unlock() }
        claimed.remove(folder.appendingPathComponent(name).standardizedFileURL.path)
    }
}

/// Rolling transfer rate over the last few seconds.
struct SpeedMeter {
    private var samples: [(Date, Int64)] = []
    private let window: TimeInterval = 3

    mutating func add(_ bytes: Int64, at now: Date = Date()) {
        samples.append((now, bytes))
        samples.removeAll { now.timeIntervalSince($0.0) > window }
    }

    func rate(at now: Date = Date()) -> Double {
        let recent = samples.filter { now.timeIntervalSince($0.0) <= window }
        guard let first = recent.first else { return 0 }
        let span = max(1, now.timeIntervalSince(first.0))
        return Double(recent.reduce(0) { $0 + $1.1 }) / span
    }
}

/// Runs one download: opens connections, writes ranges into one preallocated file, resumes and retries.
/// All state lives on a private serial queue; callbacks arrive on the main queue.
public final class DownloadTask: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public struct Update: Sendable {
        public var item: DownloadItem
        public var bytesPerSecond: Double
        public var activeConnections: Int
        public var connections: [ConnectionInfo] = []
    }

    public static let maxRetries = 5
    /// Shown when the server's file changed mid-download; also matched against to keep it visible.
    static var fileChangedMessage: String { String(localized: "The file changed on the server; starting again.") }
    static var speedLimitWaitText: String { String(localized: "Waiting for the speed limit…") }
    /// User-Agent for downloads that don't bring their own (e.g. added by hand). nil: the system's.
    nonisolated(unsafe) public static var userAgent: String?

    private let queue = DispatchQueue(label: "download-engine.task")
    private var session: URLSession?
    private var item: DownloadItem
    private let limiter: SpeedLimiter?
    /// This download's own limit (`item.speedLimit`).
    private let ownLimiter = SpeedLimiter()
    private let network: NetworkOptions
    private var ticker: DispatchSourceTimer?
    private let ignoresDateChanges: Bool
    private let names: NameRegistry
    private let onUpdate: (Update) -> Void
    private var file: FileHandle?
    private var meter = SpeedMeter()
    private var lastReport = Date.distantPast
    private var stopped = true
    private var failures = 0
    /// Connections we actually use: lowered when a server turns extra connections away.
    private var connectionCap = 1

    private struct Worker {
        let task: URLSessionDataTask
        /// Its row in the connections table.
        var number: Int
        /// nil for the first request, which decides the file name and whether ranges work.
        var segment: Int?
        var isProbe: Bool
        var expectedStart: Int64
        /// Last byte this request asked for (nil: to the end).
        var requestEnd: Int64?
        var finishedSegment = false
        var accepted = false
    }

    private var workers: [Int: Worker] = [:]
    /// Connections table: one row per connection number, kept after it ends to show how it ended.
    private var slots: [Int: ConnectionInfo] = [:]

    public init(item: DownloadItem, limiter: SpeedLimiter?, names: NameRegistry = NameRegistry(),
                ignoresDateChanges: Bool = false, network: NetworkOptions = NetworkOptions(), onUpdate: @escaping (Update) -> Void) {
        self.network = network
        self.item = item
        self.limiter = limiter
        self.names = names
        self.ignoresDateChanges = ignoresDateChanges
        self.onUpdate = onUpdate
    }

    /// Sets this download's own speed limit while it runs (nil: none).
    public func setSpeedLimit(_ bytesPerSecond: Double?, keep: Bool) {
        queue.async { [self] in
            item.speedLimit = bytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
            item.keepsSpeedLimit = keep
            ownLimiter.setLimit(item.speedLimit)
            report(force: true)
        }
    }

    // MARK: - Control

    public func start() {
        queue.async { [self] in
            guard stopped else { return }
            stopped = false
            failures = 0
            connectionCap = max(1, item.maxConnections)
            item.status = .downloading
            item.errorMessage = nil
            item.needsLogin = nil
            item.dateLastTry = Date()
            ownLimiter.setLimit(item.speedLimit)
            slots = [:]
            startTicking()
            makeSession()
            beginTransfer()
            report(force: true)
        }
    }

    /// Stops all connections and keeps what was downloaded.
    public func pause() {
        queue.sync {
            guard !stopped else { return }
            stop(status: .paused, message: nil)
        }
    }

    /// Stops and removes the partial file.
    public func cancelAndDiscard() {
        queue.sync {
            if !stopped { stop(status: .paused, message: nil) }
            try? FileManager.default.removeItem(at: item.partialFile)
        }
    }

    public var snapshot: DownloadItem { queue.sync { item } }

    // MARK: - Starting connections

    private func makeSession() {
        let config = network.configuration()
        config.httpMaximumConnectionsPerHost = max(1, item.maxConnections)
        config.timeoutIntervalForRequest = 30
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = queue
        session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
    }

    private func beginTransfer() {
        let ranged = item.server?.acceptsRanges == true && item.totalBytes != nil && !item.segments.isEmpty
        if ranged, FileManager.default.fileExists(atPath: item.partialFile.path), openFile(truncateTo: nil) {
            fillConnections()
        } else {
            // Fresh start, or a stream that can't be resumed.
            item.segments = []
            item.streamedBytes = 0
            launch(segment: nil, probe: true, from: 0, to: nil)
        }
    }

    private func request(from start: Int64, to end: Int64?, validator: String?) -> URLRequest {
        var r = URLRequest(url: item.url)
        r.setValue("bytes=\(start)-\(end.map(String.init) ?? "")", forHTTPHeaderField: "Range")
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let validator { r.setValue(validator, forHTTPHeaderField: "If-Range") }
        if item.headers.keys.contains(where: { $0.lowercased() == "user-agent" }) == false, let agent = DownloadTask.userAgent {
            r.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
        if let referrer = item.referrer { r.setValue(referrer, forHTTPHeaderField: "Referer") }
        for (k, v) in item.headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    private func launch(segment: Int?, probe: Bool, from start: Int64, to end: Int64?) {
        guard let session else { return }
        var end = end
        if let cap = item.maxRequestBytes, cap > 0 { end = min(end ?? Int64.max, start + cap - 1) }
        // Under a speed limit, ask for about a second's worth at a time: the system reads ahead while a
        // connection waits, and a small request keeps that read-ahead (and real network use) small.
        if let cap = limitedRequestBytes, probe || item.server?.acceptsRanges == true {
            end = min(end ?? Int64.max, start + cap - 1)
        }
        let validator = probe ? nil : item.server?.validator(ignoringDateChanges: ignoresDateChanges)
        let task = session.dataTask(with: request(from: start, to: end, validator: validator))
        let used = Set(workers.values.map(\.number))
        let number = (1...).first { !used.contains($0) }!
        workers[task.taskIdentifier] = Worker(task: task, number: number, segment: segment, isProbe: probe, expectedStart: start, requestEnd: end)
        let previous = slots[number].map { $0.start == start ? $0.received : 0 } ?? 0
        slots[number] = ConnectionInfo(number: number, start: start, end: end == Int64.max ? nil : end,
                                       received: previous, state: "Connecting…", isActive: true)
        // Over the speed limit's budget: the request waits its turn instead of adding to the debt.
        let wait = max(limiter?.consume(0) ?? 0, ownLimiter.consume(0))
        if wait > 0.01 {
            slots[number]?.state = Self.speedLimitWaitText
            resumeLater(task, after: wait)
        } else {
            task.resume()
        }
    }

    /// Request size while a speed limit applies (nil: no limit).
    private var limitedRequestBytes: Int64? {
        let limits = [limiter?.limit, ownLimiter.limit].compactMap { $0 }
        guard let rate = limits.min() else { return nil }
        return max(64 * 1024, Int64(rate) / Int64(max(1, connectionCap)))
    }

    /// Gives every free connection a range: idle segments first, then halves of the largest.
    private func fillConnections() {
        guard !stopped, item.server?.acceptsRanges == true else { return }
        while workers.count < connectionCap {
            let busy = Set(workers.values.compactMap(\.segment))
            guard let index = SegmentPlanner.split(&item.segments, busy: busy) else { break }
            let s = item.segments[index]
            launch(segment: index, probe: false, from: s.nextOffset, to: s.end)
        }
    }

    // MARK: - File

    private func openFile(truncateTo size: Int64?) -> Bool {
        do {
            try FileManager.default.createDirectory(at: item.folder, withIntermediateDirectories: true)
            if let unfinished = item.unfinishedFolder { try FileManager.default.createDirectory(at: unfinished, withIntermediateDirectories: true) }
            let path = item.partialFile.path
            if size != nil || !FileManager.default.fileExists(atPath: path) {
                FileManager.default.createFile(atPath: path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: item.partialFile)
            if let size { try handle.truncate(atOffset: UInt64(size)) }
            file = handle
            return true
        } catch {
            stop(status: .failed, message: String(localized: "Can't write to \(item.folder.path): \(error.localizedDescription)"))
            return false
        }
    }

    private func write(_ data: Data, at offset: Int64) -> Bool {
        guard let file else { return false }
        do {
            try file.seek(toOffset: UInt64(offset))
            try file.write(contentsOf: data)
            return true
        } catch {
            stop(status: .failed, message: String(localized: "Writing failed: \(error.localizedDescription)"))
            return false
        }
    }

    // MARK: - URLSession delegate

    /// Answers a server's (or proxy's) login challenge with the download's own login or a saved site login.
    /// A login is offered once per connection; if it's refused, the server's 401 ends the download.
    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM].contains(method) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        // A proxy's login is saved under the proxy's own host name.
        let space = challenge.protectionSpace
        let url = space.isProxy() ? (URL(string: "http://\(space.host):\(space.port)/") ?? item.url)
            : (task.currentRequest?.url ?? task.originalRequest?.url ?? item.url)
        if challenge.previousFailureCount == 0, let login = network.login?(item.id, url) {
            completionHandler(.useCredential, URLCredential(user: login.user, password: login.password, persistence: .forSession))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !stopped, var worker = workers[dataTask.taskIdentifier], let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); return
        }
        let headers = http.allHeaderFields.reduce(into: [String: String]()) { $0["\($1.key)"] = "\($1.value)" }
        let facts = ResponseFacts(status: http.statusCode, headers: headers)

        guard (200...299).contains(facts.status) else {
            completionHandler(.cancel)
            workers[dataTask.taskIdentifier] = nil
            if facts.status == 401 || facts.status == 407 {
                // A login was needed and none was given, or it was refused.
                item.needsLogin = true
                let who = (http.url?.host ?? item.url.host)
                let message: String
                switch (facts.status == 407, who, item.loginUser) {
                case (true, _, let user?): message = String(localized: "The proxy asks for a login (“\(user)” was refused).")
                case (true, _, nil): message = String(localized: "The proxy asks for a login.")
                case (false, let host?, let user?): message = String(localized: "The server \(host) asks for a login (“\(user)” was refused).")
                case (false, let host?, nil): message = String(localized: "The server \(host) asks for a login.")
                case (false, nil, let user?): message = String(localized: "The server asks for a login (“\(user)” was refused).")
                case (false, nil, nil): message = String(localized: "The server asks for a login.")
                }
                stop(status: .failed, message: message)
                return
            }
            let message = facts.status == 416 ? String(localized: "The server refused the byte range (HTTP 416).")
                : String(localized: "The server answered HTTP \(facts.status) (\(HTTPURLResponse.localizedString(forStatusCode: facts.status))).")
            if !worker.isProbe, item.server?.acceptsRanges == true, !workers.isEmpty {
                // Probably a per-client connection limit: carry on with the connections that work.
                connectionCap = max(1, workers.count)
            } else if facts.status == 416 || (400...499).contains(facts.status) && facts.status != 408 && facts.status != 429 {
                stop(status: .failed, message: message)
            } else {
                connectionFailed(worker, message: message)
            }
            return
        }

        slots[worker.number]?.state = String(localized: "Receiving data…")
        if worker.isProbe {
            acceptProbe(facts, url: http.url ?? item.url)
            worker.accepted = true
            if item.server?.acceptsRanges == true { worker.segment = 0 }
            workers[dataTask.taskIdentifier] = worker
            completionHandler(file == nil ? .cancel : .allow)
            if item.server?.acceptsRanges == true { fillConnections() }
            report(force: true)
            return
        }

        // A resumed or extra range. A 200 here means the file changed (If-Range failed): start over.
        guard facts.isPartial, facts.rangeStart == worker.expectedStart else {
            completionHandler(.cancel)
            restartFromScratch(reason: facts.status == 200 ? Self.fileChangedMessage : nil)
            return
        }
        if let total = facts.totalBytes, let known = item.totalBytes, total != known {
            completionHandler(.cancel)
            restartFromScratch(reason: String(localized: "The file's size changed on the server; starting again."))
            return
        }
        worker.accepted = true
        workers[dataTask.taskIdentifier] = worker
        completionHandler(.allow)
    }

    private func acceptProbe(_ facts: ResponseFacts, url: URL) {
        // A download that replaces a file keeps that file's name.
        if (!item.fileNameChosenByUser && item.replacesExisting != true) || item.fileName.isEmpty {
            let name = FileNaming.choose(suggested: facts.suggestedName, url: url, mimeType: facts.mimeType)
            if !item.fileName.isEmpty { names.release(item.fileName, in: item.folder) }
            item.requestedName = name
            item.fileName = names.claim(name, in: item.folder)
        }
        let ranged = facts.isPartial && facts.rangeStart == 0 && facts.totalBytes != nil
        item.server = ServerInfo(totalBytes: facts.totalBytes, acceptsRanges: ranged, etag: facts.etag,
                                 lastModified: facts.lastModified, mimeType: facts.mimeType)
        if ranged, let total = facts.totalBytes {
            item.segments = SegmentPlanner.initial(totalBytes: total)
            _ = openFile(truncateTo: total)
        } else {
            item.segments = []
            item.streamedBytes = 0
            _ = openFile(truncateTo: 0)
        }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !stopped, var worker = workers[dataTask.taskIdentifier], worker.accepted else { return }
        var written = 0
        if let index = worker.segment, index < item.segments.count {
            let segment = item.segments[index]
            let take = Int(min(Int64(data.count), segment.remaining))
            if take > 0, write(take == data.count ? data : data.prefix(take), at: segment.nextOffset) {
                item.segments[index].received += Int64(take)
                written = take
            }
            if item.segments[index].isComplete {
                // This range is done (or was shortened by a split): free the connection.
                worker.finishedSegment = true
                workers[dataTask.taskIdentifier] = worker
                dataTask.cancel()
            }
        } else if worker.segment == nil {
            if write(data, at: item.streamedBytes) {
                item.streamedBytes += Int64(data.count)
                written = data.count
            }
        }
        guard !stopped else { return }
        failures = 0
        meter.add(Int64(written))
        slots[worker.number]?.received += Int64(written)
        if written > 0, limiter != nil || item.speedLimit != nil {
            let wait = max(limiter?.consume(written) ?? 0, ownLimiter.consume(written))
            if wait > 0.01, !worker.finishedSegment {
                dataTask.suspend()
                resumeLater(dataTask, after: wait)
            }
        }
        report(force: false)
    }

    /// Resumes a connection the speed limit paused, once the limit's budget is back in credit.
    /// Checks again every second at most, so a raised or removed limit takes effect quickly; data that
    /// arrived in a burst (the system reads ahead while a connection waits) is paid off before going on.
    private func resumeLater(_ dataTask: URLSessionDataTask, after wait: TimeInterval) {
        queue.asyncAfter(deadline: .now() + min(wait, 1)) { [weak self] in
            guard let self, !self.stopped, self.workers[dataTask.taskIdentifier] != nil else { return }
            let more = max(self.limiter?.consume(0) ?? 0, self.ownLimiter.consume(0))
            if more > 0.01 {
                self.resumeLater(dataTask, after: more)
                return
            }
            if let number = self.workers[dataTask.taskIdentifier]?.number, self.slots[number]?.state == Self.speedLimitWaitText {
                self.slots[number]?.state = "Connecting…"
            }
            dataTask.resume()
            self.report(force: false)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !stopped, let worker = workers.removeValue(forKey: task.taskIdentifier) else { return }
        if var slot = slots[worker.number] {
            slot.isActive = false
            if worker.finishedSegment || (error == nil && worker.accepted) {
                slot.state = String(localized: "Finished its part")
            } else if let error, (error as NSError).code != NSURLErrorCancelled {
                slot.state = "Lost: \(error.localizedDescription)"
            } else {
                slot.state = "Closed"
            }
            slots[worker.number] = slot
        }
        if item.server?.acceptsRanges == true {
            if error == nil, let index = worker.segment, index < item.segments.count, !item.segments[index].isComplete,
               let requestEnd = worker.requestEnd, item.segments[index].nextOffset > requestEnd {
                // This request got the piece it asked for (requests are capped): ask for the next piece.
                launch(segment: index, probe: false, from: item.segments[index].nextOffset, to: item.segments[index].end)
                report(force: true)
                return
            }
            if let index = worker.segment, index < item.segments.count, !item.segments[index].isComplete {
                // A connection ended early. Others may carry on; its range waits for the next free one.
                if workers.isEmpty {
                    connectionFailed(worker, message: error?.localizedDescription ?? String(localized: "The connection closed early."))
                    return
                }
                connectionCap = max(1, workers.count)
                return
            }
            if item.segments.allSatisfy(\.isComplete) {
                if workers.isEmpty { finish() }
            } else {
                fillConnections()
            }
        } else if worker.accepted && error == nil {
            if let total = item.totalBytes, item.streamedBytes < total {
                connectionFailed(worker, message: String(localized: "The server sent less than the expected size."))
            } else {
                if item.server != nil, item.totalBytes == nil { item.server?.totalBytes = item.streamedBytes }
                finish()
            }
        } else if worker.accepted || worker.isProbe {
            connectionFailed(worker, message: error?.localizedDescription ?? String(localized: "The connection closed early."))
        }
        report(force: true)
    }

    // MARK: - Failure and completion

    private func connectionFailed(_ worker: Worker, message: String) {
        failures += 1
        guard failures <= Self.maxRetries else {
            stop(status: .failed, message: message)
            return
        }
        // Back off 1, 2, 4, 8, 16 s, then try again from where we are.
        let delay = pow(2, Double(failures - 1))
        slots[worker.number]?.state = String(localized: "Retrying in \(Int(delay)) s (\(failures) of \(Self.maxRetries))…")
        slots[worker.number]?.isActive = false
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped else { return }
            if self.item.server?.acceptsRanges == true, !self.item.segments.isEmpty {
                self.fillConnections()
            } else {
                // Without ranges the stream must start again from the beginning.
                self.workers.values.forEach { $0.task.cancel() }
                self.workers = [:]
                self.item.streamedBytes = 0
                self.launch(segment: nil, probe: true, from: 0, to: nil)
            }
        }
    }

    private func restartFromScratch(reason: String?) {
        for w in workers.values { w.task.cancel() }
        workers = [:]
        try? file?.close()
        file = nil
        item.segments = []
        item.streamedBytes = 0
        item.server = nil
        item.errorMessage = reason
        failures += 1
        guard failures <= Self.maxRetries else {
            stop(status: .failed, message: reason ?? String(localized: "The server kept changing the file."))
            return
        }
        launch(segment: nil, probe: true, from: 0, to: nil)
    }

    /// Replaced files go to the Trash (tests turn this off so they don't fill the user's Trash).
    nonisolated(unsafe) public static var trashesReplacedFiles = true

    /// Give finished files the date the server reports for them (Last-Modified) instead of today's.
    nonisolated(unsafe) public static var usesServerFileDate = false

    /// Parses an HTTP date ("Sun, 06 Nov 1994 08:49:37 GMT").
    static func httpDate(_ text: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            f.dateFormat = format
            if let date = f.date(from: text) { return date }
        }
        return nil
    }

    private func finish() {
        try? file?.synchronize()
        try? file?.close()
        file = nil
        let fm = FileManager.default
        // Taken before a name clash below renames the download (the unfinished file keeps the name it had).
        let partial = item.partialFile
        var destination = item.destination
        if item.replacesExisting == true, fm.fileExists(atPath: destination.path) {
            // The user chose to replace the file already there: it goes to the Trash, not away for good.
            if Self.trashesReplacedFiles { try? fm.trashItem(at: destination, resultingItemURL: nil) } else { try? fm.removeItem(at: destination) }
        }
        if fm.fileExists(atPath: destination.path) {
            // Something appeared with our name while we downloaded: don't overwrite it.
            names.release(item.fileName, in: item.folder)
            item.fileName = names.claim(item.fileName, in: item.folder)
            destination = item.destination
        }
        do {
            try fm.createDirectory(at: item.folder, withIntermediateDirectories: true)
            try fm.moveItem(at: partial, to: destination)
        } catch {
            stop(status: .failed, message: String(localized: "Couldn't move the finished file into place: \(error.localizedDescription)"))
            return
        }
        FileMarks.markDownloaded(destination, from: item.url, referrer: item.referrer)
        if Self.usesServerFileDate, let date = item.server?.lastModified.flatMap(Self.httpDate) {
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: destination.path)
        }
        item.status = .completed
        item.dateCompleted = Date()
        item.errorMessage = nil
        stopped = true
        session?.invalidateAndCancel()
        session = nil
        report(force: true)
    }

    private func stop(status: DownloadStatus, message: String?) {
        stopped = true
        ticker?.cancel()
        ticker = nil
        for w in workers.values { w.task.cancel() }
        workers = [:]
        for key in slots.keys where slots[key]?.isActive == true {
            slots[key]?.isActive = false
            slots[key]?.state = status == .paused ? String(localized: "Paused") : String(localized: "Stopped")
        }
        if status == .paused, item.keepsSpeedLimit != true { item.speedLimit = nil }
        session?.invalidateAndCancel()
        session = nil
        try? file?.close()
        file = nil
        item.status = status
        item.errorMessage = message
        report(force: true)
    }

    /// Reports twice a second while running, so speed and connection states stay current even
    /// while every connection waits (on the speed limit, or on a slow server).
    private func startTicking() {
        ticker?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            self.report(force: false)
        }
        timer.resume()
        ticker = timer
    }

    private func report(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) >= 0.25 else { return }
        lastReport = now
        let update = Update(item: item, bytesPerSecond: stopped ? 0 : meter.rate(at: now), activeConnections: workers.count,
                            connections: slots.values.sorted { $0.number < $1.number })
        let callback = onUpdate
        DispatchQueue.main.async { callback(update) }
    }
}

/// Marks finished files the way browsers do, so Gatekeeper checks them and Finder shows where they came from.
public enum FileMarks {
    public static func markDownloaded(_ file: URL, from url: URL, referrer: String?) {
        let quarantine = String(format: "0083;%08x;%@;%@", Int(Date().timeIntervalSince1970), Branding.appName, UUID().uuidString)
        setxattr(file.path, "com.apple.quarantine", quarantine, quarantine.utf8.count, 0, 0)
        let sources = [url.absoluteString] + (referrer.map { [$0] } ?? [])
        if let plist = try? PropertyListSerialization.data(fromPropertyList: sources, format: .binary, options: 0) {
            _ = plist.withUnsafeBytes { setxattr(file.path, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, plist.count, 0, 0) }
        }
    }
}
