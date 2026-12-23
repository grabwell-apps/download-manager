import CommonCrypto
import Foundation

/// Downloads a segmented track (HLS media playlist, DASH or yt-dlp fragments) into one file.
/// Pieces are fetched several at a time and kept in a folder, so a paused download resumes where it was.
final class SegmentFetcher: @unchecked Sendable {
    struct Progress: Sendable {
        var doneSegments: Int
        var totalSegments: Int
        var bytes: Int64
    }

    let delivery: MediaTrack.Delivery
    let headers: [String: String]
    let folder: URL
    let output: URL
    let connections: Int
    let limiter: SpeedLimiter?
    let session: URLSession
    let onProgress: @Sendable (Progress) -> Void

    private let lock = NSLock()
    private var keys: [URL: Data] = [:]

    init(delivery: MediaTrack.Delivery, headers: [String: String], folder: URL, output: URL, connections: Int,
         limiter: SpeedLimiter?, session: URLSession = .inMemory, onProgress: @escaping @Sendable (Progress) -> Void) {
        self.delivery = delivery
        self.headers = headers
        self.folder = folder
        self.output = output
        self.connections = max(1, connections)
        self.limiter = limiter
        self.session = session
        self.onProgress = onProgress
    }

    func run() async throws {
        let (initSegment, segments) = try await resolve()
        guard !segments.isEmpty else { throw MediaError.noFormats }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        var all: [(name: String, segment: MediaSegment)] = []
        if let initSegment { all.append(("init.seg", initSegment)) }
        for (i, s) in segments.enumerated() { all.append((String(format: "%06d.seg", i), s)) }

        let counter = Counter()
        for item in all where fm.fileExists(atPath: folder.appendingPathComponent(item.name).path) {
            counter.add(bytes: fileSize(folder.appendingPathComponent(item.name)), done: 1)
        }
        let total = all.count
        onProgress(counter.progress(total))

        let pending = all.filter { !fm.fileExists(atPath: folder.appendingPathComponent($0.name).path) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var iterator = pending.makeIterator()
            func addNext() -> Bool {
                guard let next = iterator.next() else { return false }
                group.addTask { [self] in
                    let bytes = try await fetchSegment(next.segment, to: folder.appendingPathComponent(next.name))
                    counter.add(bytes: bytes, done: 1)
                    onProgress(counter.progress(total))
                }
                return true
            }
            for _ in 0..<connections { if !addNext() { break } }
            while try await group.next() != nil {
                try Task.checkCancellation()
                _ = addNext()
            }
        }

        // Join the pieces in order.
        let staging = output.appendingPathExtension("joining")
        fm.createFile(atPath: staging.path, contents: nil)
        let handle = try FileHandle(forWritingTo: staging)
        do {
            for item in all {
                let piece = try Data(contentsOf: folder.appendingPathComponent(item.name), options: .mappedIfSafe)
                try handle.write(contentsOf: piece)
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        try? fm.removeItem(at: output)
        try fm.moveItem(at: staging, to: output)
        try? fm.removeItem(at: folder)
    }

    private func resolve() async throws -> (MediaSegment?, [MediaSegment]) {
        switch delivery {
        case .segments(let initSegment, let list):
            return (initSegment, list)
        case .playlist(let url):
            let (data, final) = try await get(url, range: nil)
            guard case .media(let media) = try HLS.parse(String(decoding: data, as: UTF8.self), url: final) else {
                throw MediaError.notMedia(String(localized: "Expected a media playlist."))
            }
            if media.isLive { throw MediaError.live }
            return (media.initSegment, media.segments)
        case .file:
            throw MediaError.noFormats
        }
    }

    /// Fetches one piece (retrying), decrypts it if needed, and saves it. Returns its size.
    private func fetchSegment(_ segment: MediaSegment, to file: URL) async throws -> Int64 {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                var (data, _) = try await get(segment.url, range: segment.byteRange)
                if let key = segment.key { data = try decrypt(data, key: try await keyData(key.url), iv: key.effectiveIV) }
                if let limiter {
                    let wait = limiter.consume(data.count)
                    if wait > 0.01 { try await Task.sleep(nanoseconds: UInt64(min(wait, 5) * 1_000_000_000)) }
                }
                let temp = file.appendingPathExtension("tmp")
                try data.write(to: temp)
                try FileManager.default.moveItem(at: temp, to: file)
                return Int64(data.count)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as MediaError {
                throw error
            } catch {
                attempt += 1
                if attempt > DownloadTask.maxRetries { throw error }
                try await Task.sleep(nanoseconds: UInt64(pow(2, Double(attempt - 1)) * 1_000_000_000))
            }
        }
    }

    private func keyData(_ url: URL) async throws -> Data {
        if let cached = lock.withLock({ keys[url] }) { return cached }
        let (data, _) = try await get(url, range: nil)
        guard data.count == 16 else { throw MediaError.drmProtected }
        lock.withLock { keys[url] = data }
        return data
    }

    private func get(_ url: URL, range: ClosedRange<Int64>?) async throws -> (Data, URL) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        if let range { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range") }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { return (data, url) }
        switch http.statusCode {
        case 206: return (data, http.url ?? url)
        case 200:
            // The server ignored the range and sent the whole file: take our part.
            if let range {
                guard range.upperBound < Int64(data.count) else { throw URLError(.cannotParseResponse) }
                return (data.subdata(in: Int(range.lowerBound)..<Int(range.upperBound + 1)), http.url ?? url)
            }
            return (data, http.url ?? url)
        case 401, 403, 404, 410:
            throw MediaError.notMedia(String(localized: "The stream's server refused a piece (HTTP \(http.statusCode)). The address may have expired; try again from the page."))
        default:
            throw URLError(.badServerResponse)
        }
    }

    private func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: Int64 = 0
        private var done = 0
        func add(bytes: Int64, done: Int) { lock.withLock { self.bytes += bytes; self.done += done } }
        func progress(_ total: Int) -> Progress { lock.withLock { Progress(doneSegments: done, totalSegments: total, bytes: bytes) } }
    }
}

/// HLS AES-128: AES-CBC with PKCS7 padding.
func decrypt(_ data: Data, key: Data, iv: Data) throws -> Data {
    var out = Data(count: data.count + kCCBlockSizeAES128)
    var moved = 0
    let outCount = out.count
    let status = out.withUnsafeMutableBytes { outBytes in
        data.withUnsafeBytes { inBytes in
            key.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                            inBytes.baseAddress, data.count, outBytes.baseAddress, outCount, &moved)
                }
            }
        }
    }
    guard status == kCCSuccess else { throw MediaError.notMedia(String(localized: "A piece of the stream couldn't be decrypted.")) }
    out.count = moved
    return out
}

/// AES-CBC encryption, used by the tests to build an encrypted stream.
func encryptForTesting(_ data: Data, key: Data, iv: Data) -> Data {
    var out = Data(count: data.count + kCCBlockSizeAES128)
    var moved = 0
    let outCount = out.count
    _ = out.withUnsafeMutableBytes { outBytes in
        data.withUnsafeBytes { inBytes in
            key.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                            inBytes.baseAddress, data.count, outBytes.baseAddress, outCount, &moved)
                }
            }
        }
    }
    out.count = moved
    return out
}
