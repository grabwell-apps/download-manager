import Foundation

/// Something the download list runs: a plain file (`DownloadTask`) or a video assembled from parts (`MediaTask`).
public protocol Transfer: AnyObject {
    func start()
    func pause()
    func cancelAndDiscard()
    var snapshot: DownloadItem { get }
}

extension DownloadTask: Transfer {}

/// Runs a media download: reads the source again (addresses expire), downloads each chosen track —
/// single files with the normal multi-connection engine, segmented streams piece by piece — and then
/// combines them into one file. Parts live in a hidden folder next to the destination (or in the folder of
/// unfinished downloads) until then.
public final class MediaTask: Transfer, @unchecked Sendable {
    private let lock = NSLock()
    private var item: DownloadItem
    private let limiter: SpeedLimiter?
    private let names: NameRegistry
    private let resolver: MediaResolver
    private let network: NetworkOptions
    private let session: URLSession
    private let onUpdate: (DownloadTask.Update) -> Void
    private var job: Task<Void, Never>?
    private var stopped = true
    private var children: [String: DownloadTask] = [:]
    private var waiters: [String: CheckedContinuation<Void, Error>] = [:]
    private var progress: [String: (received: Int64, total: Int64?)] = [:]
    private var meter = SpeedMeter()
    private var lastReceived: Int64 = 0
    private var lastReport = Date.distantPast

    /// Largest range one request asks for from YouTube's video servers, which slow down bigger ones.
    public static let videoCDNChunk: Int64 = 10 * 1024 * 1024

    public init(item: DownloadItem, limiter: SpeedLimiter?, names: NameRegistry, resolver: MediaResolver,
                network: NetworkOptions = NetworkOptions(), onUpdate: @escaping (DownloadTask.Update) -> Void) {
        self.network = network
        self.session = network.session()
        self.item = item
        self.limiter = limiter
        self.names = names
        self.resolver = resolver
        self.onUpdate = onUpdate
    }

    /// Hidden folder that holds the parts until they're combined.
    public static func partsFolder(for item: DownloadItem) -> URL { item.partsFolder }

    public var snapshot: DownloadItem { lock.withLock { item } }

    // MARK: - Control

    public func start() {
        lock.lock()
        guard stopped, item.media != nil else { lock.unlock(); return }
        stopped = false
        item.status = .downloading
        item.errorMessage = nil
        lock.unlock()
        report(force: true)
        job = Task { [weak self] in await self?.run() }
    }

    public func pause() { stop(status: .paused, message: nil) }

    public func cancelAndDiscard() {
        stop(status: .paused, message: nil)
        try? FileManager.default.removeItem(at: Self.partsFolder(for: snapshot))
    }

    private func stop(status: DownloadStatus, message: String?) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let kids = children
        children = [:]
        let pending = waiters
        waiters = [:]
        lock.unlock()
        job?.cancel()
        for (id, kid) in kids {
            kid.pause()
            let part = kid.snapshot
            lock.withLock { item.media?.parts[id] = part }
        }
        for w in pending.values { w.resume(throwing: CancellationError()) }
        lock.withLock {
            item.status = status
            item.errorMessage = message
            item.media?.phase = nil
        }
        report(force: true)
    }

    // MARK: - Running

    private func run() async {
        do {
            try await runSteps()
        } catch is CancellationError {
            // Paused.
        } catch {
            if let plan = snapshot.media { MediaResolver.forget(plan.source, plan.address) }
            stop(status: .failed, message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private func runSteps() async throws {
        let (plan, headers) = lock.withLock { (item.media!, item.headers) }
        setPhase(String(localized: "Finding the video"))
        let catalog = try await resolver.catalog(plan.source, plan.address, headers: headers)
        try Task.checkCancellation()
        let tracks = catalog.tracks(for: plan.choice)
        guard !tracks.isEmpty else { throw MediaError.noFormats }
        let option = catalog.options.first { $0.trackIDs == tracks.map(\.id) }
        if let option, !option.isUsable { throw MediaError.combine(String(localized: "This quality needs ffmpeg to combine video and audio, and this copy of the app doesn’t include it. Pick an MP4 quality.")) }
        let ext = option?.outputExtension ?? tracks[0].container

        lock.withLock {
            if let title = catalog.title, item.media?.title == nil { item.media?.title = title }
            if item.fileName.isEmpty {
                let base = FileNaming.sanitize(item.media?.title ?? catalog.title ?? "") ?? "video"
                item.fileName = names.claim(base + "." + ext, in: item.folder)
            }
        }
        let folder = Self.partsFolder(for: snapshot)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        setPhase(tracks.count > 1 ? String(localized: "Downloading video and audio") : String(localized: "Downloading"))
        let files = try await withThrowingTaskGroup(of: (Int, URL).self) { group in
            for (index, track) in tracks.enumerated() {
                group.addTask { [self] in (index, try await download(track, index: index, folder: folder)) }
            }
            var files = [URL?](repeating: nil, count: tracks.count)
            for try await (index, file) in group { files[index] = file }
            return files.compactMap { $0 }
        }
        try Task.checkCancellation()

        setPhase(tracks.count > 1 ? String(localized: "Combining video and audio") : String(localized: "Finishing"))
        let combined = folder.appendingPathComponent("output." + ext)
        let result = try await Muxer.combine(Array(zip(tracks, files)).map { (track: $0.0, file: $0.1) }, into: combined,
                                             ffmpeg: resolver.tools?.ffmpegURL)
        try Task.checkCancellation()
        if result.pathExtension != combined.pathExtension {
            lock.withLock {
                let renamed = (item.fileName as NSString).deletingPathExtension + "." + result.pathExtension
                names.release(item.fileName, in: item.folder)
                item.fileName = names.claim(renamed, in: item.folder)
            }
        }
        let subtitles = await downloadSubtitles(catalog.subtitles(for: plan.choice.subtitleLanguages ?? []), folder: folder, headers: headers)
        try finish(result, folder: folder, subtitles: subtitles)
    }

    /// Subtitle files are small: fetched whole. One that fails is left out; the video still finishes.
    private func downloadSubtitles(_ wanted: [MediaSubtitle], folder: URL, headers: [String: String]) async -> [(MediaSubtitle, URL)] {
        guard !wanted.isEmpty else { return [] }
        setPhase(String(localized: "Saving subtitles"))
        var saved: [(MediaSubtitle, URL)] = []
        for subtitle in wanted {
            var request = URLRequest(url: subtitle.url, timeoutInterval: 30)
            if let agent = headers["User-Agent"] { request.setValue(agent, forHTTPHeaderField: "User-Agent") }
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? false, !data.isEmpty, data.count < 20_000_000 else { continue }
            let file = folder.appendingPathComponent("subtitle-\(saved.count).\(subtitle.ext)")
            if (try? data.write(to: file)) != nil { saved.append((subtitle, file)) }
        }
        return saved
    }

    private func finish(_ combined: URL, folder: URL, subtitles: [(MediaSubtitle, URL)] = []) throws {
        let fm = FileManager.default
        var destination = snapshot.destination
        if fm.fileExists(atPath: destination.path) {
            lock.withLock {
                names.release(item.fileName, in: item.folder)
                item.fileName = names.claim(item.fileName, in: item.folder)
            }
            destination = snapshot.destination
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: combined, to: destination)
        // "Video.mp4" → "Video.en.vtt", next to it (the name players look for).
        let base = destination.deletingPathExtension()
        for (subtitle, file) in subtitles {
            let language = FileNaming.sanitize(subtitle.language) ?? "subtitles"
            var target = base.appendingPathExtension(language).appendingPathExtension(subtitle.ext)
            if fm.fileExists(atPath: target.path) {
                target = base.appendingPathExtension(language + (subtitle.automatic ? "-auto" : "-2")).appendingPathExtension(subtitle.ext)
            }
            try? fm.moveItem(at: file, to: target)
        }
        try? fm.removeItem(at: folder)
        let size = ((try? fm.attributesOfItem(atPath: destination.path)[.size]) as? NSNumber)?.int64Value
        lock.withLock {
            FileMarks.markDownloaded(destination, from: item.media?.address ?? item.url, referrer: item.referrer)
            stopped = true
            item.status = .completed
            item.dateCompleted = Date()
            item.errorMessage = nil
            item.media?.phase = nil
            item.media?.parts = [:]
            item.server = ServerInfo(totalBytes: size, acceptsRanges: false)
            item.segments = []
            item.streamedBytes = size ?? item.streamedBytes
        }
        report(force: true)
    }

    // MARK: - Tracks

    private func download(_ track: MediaTrack, index: Int, folder: URL) async throws -> URL {
        let output = folder.appendingPathComponent("track\(index).\(track.container)")
        let size = { ((try? FileManager.default.attributesOfItem(atPath: output.path)[.size]) as? NSNumber)?.int64Value ?? 0 }
        switch track.delivery {
        case .file(let url):
            if let saved = snapshot.media?.parts[track.id], saved.status == .completed, FileManager.default.fileExists(atPath: output.path) {
                record(track.id, received: size(), total: size())
                return output
            }
            try await downloadFile(url, track: track, output: output)
            return output
        case .segments, .playlist:
            if FileManager.default.fileExists(atPath: output.path) {
                record(track.id, received: size(), total: size())
                return output
            }
            let fetcher = SegmentFetcher(delivery: track.delivery, headers: track.headers,
                                         folder: folder.appendingPathComponent("track\(index).pieces", isDirectory: true),
                                         output: output, connections: min(6, max(1, snapshot.maxConnections)), limiter: limiter, session: session) { [weak self] p in
                let total: Int64? = p.doneSegments > 0 ? p.bytes * Int64(p.totalSegments) / Int64(p.doneSegments) : track.estimatedBytes
                self?.record(track.id, received: p.bytes, total: p.doneSegments == p.totalSegments ? p.bytes : total)
            }
            try await fetcher.run()
            return output
        }
    }

    private func downloadFile(_ url: URL, track: MediaTrack, output: URL) async throws {
        var part: DownloadItem
        if var saved = snapshot.media?.parts[track.id], saved.folder == output.deletingLastPathComponent() {
            saved.url = url // addresses expire; the file behind them is the same
            saved.headers = track.headers
            part = saved
        } else {
            part = DownloadItem(url: url, fileName: output.lastPathComponent, folder: output.deletingLastPathComponent(),
                                maxConnections: snapshot.maxConnections, headers: track.headers)
        }
        part.maxRequestBytes = track.requestChunk ?? (url.host?.hasSuffix("googlevideo.com") == true ? Self.videoCDNChunk : nil)
        part.status = .queued
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let child = DownloadTask(item: part, limiter: limiter, names: NameRegistry(), network: network) { [weak self] update in
                self?.childUpdate(track.id, update.item)
            }
            lock.lock()
            if stopped {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            children[track.id] = child
            waiters[track.id] = continuation
            item.media?.parts[track.id] = part
            lock.unlock()
            child.start()
        }
    }

    private func childUpdate(_ id: String, _ part: DownloadItem) {
        lock.lock()
        guard !stopped, children[id] != nil else { lock.unlock(); return }
        item.media?.parts[id] = part
        var waiter: CheckedContinuation<Void, Error>?
        var failure: Error?
        if part.status == .completed || part.status == .failed {
            children[id] = nil
            waiter = waiters.removeValue(forKey: id)
            if part.status == .failed { failure = MediaError.notMedia(part.errorMessage ?? String(localized: "A part of the video failed to download.")) }
        }
        lock.unlock()
        record(id, received: part.receivedBytes, total: part.totalBytes)
        if let waiter {
            if let failure { waiter.resume(throwing: failure) } else { waiter.resume() }
        }
    }

    // MARK: - Progress

    private func record(_ id: String, received: Int64, total: Int64?) {
        lock.withLock {
            progress[id] = (received, total)
            let sum = progress.values.reduce(Int64(0)) { $0 + $1.received }
            let totals = progress.values.map(\.total)
            item.segments = []
            item.streamedBytes = sum
            let known = totals.allSatisfy { $0 != nil } ? totals.compactMap { $0 }.reduce(0, +) : nil
            item.server = ServerInfo(totalBytes: known.map { max($0, sum) }, acceptsRanges: false)
            meter.add(max(0, sum - lastReceived))
            lastReceived = sum
        }
        report(force: false)
    }

    private func setPhase(_ phase: String) {
        lock.withLock { item.media?.phase = phase }
        report(force: true)
    }

    private func report(force: Bool) {
        let update: DownloadTask.Update? = lock.withLock {
            let now = Date()
            guard force || now.timeIntervalSince(lastReport) >= 0.25 else { return nil }
            lastReport = now
            return DownloadTask.Update(item: item, bytesPerSecond: stopped ? 0 : meter.rate(at: now),
                                       activeConnections: stopped ? 0 : max(1, children.count))
        }
        guard let update else { return }
        let callback = onUpdate
        DispatchQueue.main.async { callback(update) }
    }
}
