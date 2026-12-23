import CryptoKit
import Foundation

/// What the media code needs from the outside world: yt-dlp, and ffmpeg when it exists.
public protocol MediaToolProvider: Sendable {
    /// ffmpeg, if installed: lets TS streams become MP4 and WebM/Opus parts be combined.
    var ffmpegURL: URL? { get }
    var canExtract: Bool { get }
    /// `yt-dlp -J` for a page.
    func extract(_ page: URL, headers: [String: String]) async throws -> Data
    /// `yt-dlp --flat-playlist -J` for a playlist: its videos' addresses and titles.
    func listPlaylist(_ page: URL, headers: [String: String]) async throws -> Data
    /// After yt-dlp failed: install a newer release if there is one. True if yt-dlp changed.
    func updateAfterFailure() async -> Bool
}

/// yt-dlp (finds formats on YouTube and ~1,800 other sites) and Deno (the JavaScript runtime yt-dlp needs
/// for YouTube), installed from their official GitHub releases into Application Support and kept current.
/// Every file is checked against the checksum published with its release.
public final class MediaTools: MediaToolProvider, @unchecked Sendable {
    public enum Channel: String, Codable, Sendable, CaseIterable {
        /// Tested releases (every few weeks; YouTube fixes usually land within days).
        case stable
        /// Built every day from the latest code: fastest fixes, less tested.
        case nightly

        var ytDLPRepository: String { self == .stable ? "yt-dlp/yt-dlp" : "yt-dlp/yt-dlp-nightly-builds" }
    }

    public struct State: Codable, Sendable, Equatable {
        public var ytDLPVersion: String?
        public var denoVersion: String?
        public var lastCheck: Date?
        public var lastUpdate: Date?
        public var channel: Channel = .stable
        public var autoUpdate = true
    }

    /// Where updates are installed (and the cache lives).
    public let folder: URL
    /// The copies shipped inside the app, and their versions.
    public let bundled: Bundled?
    /// The small ffmpeg shipped in the app (Contents/Helpers), used to join WebM/VP9/Opus parts and TS streams.
    public let appFFmpeg: URL?
    private let lock = NSLock()
    private var _state: State
    private let session: URLSession

    public struct Bundled: Codable, Sendable, Equatable {
        public var folder: URL
        public var ytDLPVersion: String
        public var denoVersion: String

        public init(folder: URL, ytDLPVersion: String, denoVersion: String) {
            self.folder = folder
            self.ytDLPVersion = ytDLPVersion
            self.denoVersion = denoVersion
        }

        /// The tools in the running app (Contents/Helpers, versions in Resources/bundled-tools.json), if it has them.
        public static var inApp: Bundled? {
            struct Versions: Decodable { var ytDLPVersion: String; var denoVersion: String }
            guard let file = Bundle.main.url(forResource: "bundled-tools", withExtension: "json"),
                  let versions = try? JSONDecoder().decode(Versions.self, from: Data(contentsOf: file)) else { return nil }
            let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
            return Bundled(folder: helpers, ytDLPVersion: versions.ytDLPVersion, denoVersion: versions.denoVersion)
        }
    }

    public init(folder: URL = Branding.supportFolder.appendingPathComponent("Tools", isDirectory: true),
                bundled: Bundled? = .inApp, session: URLSession = .inMemory,
                appFFmpeg: URL? = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ffmpeg")) {
        self.folder = folder
        self.bundled = bundled
        self.appFFmpeg = appFFmpeg
        self.session = session
        _state = (try? JSONDecoder().decode(State.self, from: Data(contentsOf: folder.appendingPathComponent("tools.json")))) ?? State()
    }

    public var state: State {
        get { lock.lock(); defer { lock.unlock() }; return _state }
    }

    public func update(_ change: (inout State) -> Void) {
        lock.lock()
        change(&_state)
        let s = _state
        lock.unlock()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(s).write(to: folder.appendingPathComponent("tools.json"), options: .atomic)
    }

    /// Updated copies, installed by `installOrUpdate`.
    var downloadedYtDLP: URL { folder.appendingPathComponent("yt-dlp") }
    var downloadedDeno: URL { folder.appendingPathComponent("deno") }
    public var cacheFolder: URL { folder.appendingPathComponent("cache", isDirectory: true) }

    /// The copy to run: the newer of the app's own and the updated one.
    public var ytDLPURL: URL { pick(downloadedYtDLP, state.ytDLPVersion, bundled.map { ($0.folder.appendingPathComponent("yt-dlp"), $0.ytDLPVersion) }).url }
    public var denoURL: URL { pick(downloadedDeno, state.denoVersion, bundled.map { ($0.folder.appendingPathComponent("deno"), $0.denoVersion) }).url }
    /// Versions of the copies in use (nil: not installed).
    public var ytDLPVersion: String? { pick(downloadedYtDLP, state.ytDLPVersion, bundled.map { ($0.folder.appendingPathComponent("yt-dlp"), $0.ytDLPVersion) }).version }
    public var denoVersion: String? { pick(downloadedDeno, state.denoVersion, bundled.map { ($0.folder.appendingPathComponent("deno"), $0.denoVersion) }).version }

    /// True when the app's own copy is the one in use.
    public var usesBundledYtDLP: Bool { bundled.map { ytDLPURL == $0.folder.appendingPathComponent("yt-dlp") } ?? false }

    private func pick(_ downloaded: URL, _ downloadedVersion: String?, _ bundled: (URL, String)?) -> (url: URL, version: String?) {
        let fm = FileManager.default
        let own = fm.isExecutableFile(atPath: downloaded.path) ? (downloaded, downloadedVersion) : nil
        let shipped = bundled.flatMap { fm.isExecutableFile(atPath: $0.0.path) ? ($0.0, Optional($0.1)) : nil }
        switch (own, shipped) {
        case let (own?, shipped?):
            return Self.compareVersions(own.1, shipped.1) == .orderedDescending ? (own.0, own.1) : (shipped.0, shipped.1)
        case let (own?, nil): return (own.0, own.1 ?? "installed")
        case let (nil, shipped?): return (shipped.0, shipped.1)
        default: return (downloaded, nil)
        }
    }

    /// Compares release tags by their numbers: "2026.12.12" < "2026.12.13.10", "v2.9.9" < "v2.10.0". Unknown is oldest.
    public static func compareVersions(_ a: String?, _ b: String?) -> ComparisonResult {
        func numbers(_ s: String?) -> [Int] { (s ?? "").split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) } }
        let x = numbers(a), y = numbers(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : -1, q = i < y.count ? y[i] : -1
            if p != q { return p < q ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    public var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: ytDLPURL.path) && FileManager.default.isExecutableFile(atPath: denoURL.path)
    }

    public var canExtract: Bool { isInstalled }

    /// A copy the user put in the tools folder wins, then the app's own, then one installed on the Mac.
    public var ffmpegURL: URL? {
        let candidates = [folder.appendingPathComponent("ffmpeg").path] + (appFFmpeg.map { [$0.path] } ?? [])
            + ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    // MARK: - Running yt-dlp

    public func extract(_ page: URL, headers: [String: String]) async throws -> Data {
        try await run(page, headers: headers, mode: ["--no-playlist"], timeout: 180)
    }

    public func listPlaylist(_ page: URL, headers: [String: String]) async throws -> Data {
        // Only the list: each video's formats are read when its download starts.
        try await run(page, headers: headers, mode: ["--yes-playlist", "--flat-playlist"], timeout: 300)
    }

    private func run(_ page: URL, headers: [String: String], mode: [String], timeout: TimeInterval) async throws -> Data {
        guard isInstalled else { throw MediaError.toolsMissing }
        var args = ["--ignore-config"] + mode + ["--dump-single-json", "--no-progress",
                    "--js-runtimes", "deno:\(denoURL.path)", "--cache-dir", cacheFolder.path]
        if let ua = headers["User-Agent"] { args += ["--user-agent", ua] }
        if let referer = headers["Referer"] { args += ["--referer", referer] }
        // The user's own browser session for this site (sent by the extension when "Send the site's cookies with each link" is on),
        // so sites that ask visitors to sign in see the user as signed in, as in the browser. Written to a
        // private temporary file only for this run, then deleted.
        var cookieFolder: URL?
        defer { if let cookieFolder { try? FileManager.default.removeItem(at: cookieFolder) } }
        if let cookie = headers.first(where: { $0.key.lowercased() == "cookie" })?.value,
           let text = Self.cookieFile(cookie, for: page) {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("media-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let file = folder.appendingPathComponent("cookies.txt")
            FileManager.default.createFile(atPath: file.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600])
            cookieFolder = folder
            args += ["--cookies", file.path]
        }
        args += ["--", page.absoluteString]
        let result = try await ProcessRunner.run(ytDLPURL, args, timeout: timeout)
        guard result.status == 0, !result.output.isEmpty else {
            throw MediaError.extractor(ExtractorOutput.errorMessage(String(decoding: result.errors, as: UTF8.self)))
        }
        return result.output
    }

    /// A Cookie header as a Netscape cookie file (the format yt-dlp reads), for the page's site.
    static func cookieFile(_ header: String, for page: URL, now: Date = Date()) -> String? {
        guard var host = page.host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let secure = page.scheme?.lowercased() == "https" ? "TRUE" : "FALSE"
        let expiry = Int(now.timeIntervalSince1970) + 24 * 3600
        var lines = ["# Netscape HTTP Cookie File"]
        for pair in header.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty,
                  !(parts[0] + parts[1]).unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { continue }
            lines.append([".\(host)", "TRUE", "/", secure, String(expiry), parts[0], parts[1]].joined(separator: "\t"))
        }
        return lines.count > 1 ? lines.joined(separator: "\n") + "\n" : nil
    }

    public func updateAfterFailure() async -> Bool {
        guard state.autoUpdate else { return false }
        if let last = state.lastCheck, Date().timeIntervalSince(last) < 10 * 60 { return false }
        return (try? await installOrUpdate(force: false)) ?? false
    }

    // MARK: - Installing and updating

    public struct Release: Sendable, Equatable {
        public var tag: String
        public var assets: [String: URL]
    }

    /// Checks for newer releases and installs what's missing or out of date. True if anything changed.
    @discardableResult
    public func installOrUpdate(force: Bool, progress: (@Sendable (String) -> Void)? = nil) async throws -> Bool {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var changed = false
        let channel = state.channel

        progress?(String(localized: "Checking yt-dlp…"))
        let yt = try await latestRelease(channel.ytDLPRepository)
        if force || ytDLPVersion != yt.tag {
            progress?(String(localized: "Downloading yt-dlp \(yt.tag)…"))
            guard let binary = yt.assets["yt-dlp_macos"], let sums = yt.assets["SHA2-256SUMS"] else {
                throw MediaError.extractor(String(localized: "The yt-dlp release has no macOS download."))
            }
            let expected = try await checksum(for: "yt-dlp_macos", in: sums)
            let file = try await download(binary, sha256: expected)
            try install(file, as: downloadedYtDLP)
            update { $0.ytDLPVersion = yt.tag; $0.lastUpdate = Date() }
            changed = true
        }

        progress?(String(localized: "Checking Deno…"))
        let deno = try await latestRelease("denoland/deno")
        if force || denoVersion != deno.tag {
            #if arch(arm64)
            let name = "deno-aarch64-apple-darwin.zip"
            #else
            let name = "deno-x86_64-apple-darwin.zip"
            #endif
            progress?(String(localized: "Downloading Deno \(deno.tag)…"))
            guard let zip = deno.assets[name], let sumFile = deno.assets[name + ".sha256sum"] else {
                throw MediaError.extractor(String(localized: "The Deno release has no macOS download."))
            }
            let expected = try await checksum(for: name, in: sumFile)
            let file = try await download(zip, sha256: expected)
            let unpacked = FileManager.default.temporaryDirectory.appendingPathComponent("deno-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: unpacked) }
            let unzip = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", file.path, unpacked.path], timeout: 120)
            try? FileManager.default.removeItem(at: file)
            guard unzip.status == 0 else { throw MediaError.extractor(String(localized: "Couldn't unpack Deno.")) }
            try install(unpacked.appendingPathComponent("deno"), as: downloadedDeno)
            update { $0.denoVersion = deno.tag; $0.lastUpdate = Date() }
            changed = true
        }
        update { $0.lastCheck = Date() }
        progress?(changed ? String(localized: "Up to date.") : String(localized: "Already up to date."))
        return changed
    }

    /// Runs an update check if the last one is older than `interval` (and automatic updates are on).
    public func checkIfDue(interval: TimeInterval = 24 * 3600) async {
        guard isInstalled, state.autoUpdate else { return }
        if let last = state.lastCheck, Date().timeIntervalSince(last) < interval { return }
        _ = try? await installOrUpdate(force: false)
    }

    public func remove() {
        for url in [downloadedYtDLP, downloadedDeno, cacheFolder] { try? FileManager.default.removeItem(at: url) }
        update { $0.ytDLPVersion = nil; $0.denoVersion = nil }
    }

    func latestRelease(_ repository: String) async throws -> Release {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("download-manager-tools-updater", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any], let tag = json["tag_name"] as? String else {
            throw MediaError.extractor(String(localized: "Couldn't check \(repository) for updates."))
        }
        var assets: [String: URL] = [:]
        for a in json["assets"] as? [[String: Any]] ?? [] {
            if let name = a["name"] as? String, let s = a["browser_download_url"] as? String, let url = URL(string: s),
               url.host?.hasSuffix("github.com") == true || url.host?.hasSuffix("githubusercontent.com") == true {
                assets[name] = url
            }
        }
        return Release(tag: tag, assets: assets)
    }

    /// The SHA-256 for `name` from a checksum file ("<hex>  <name>" lines, or a single hash).
    func checksum(for name: String, in url: URL) async throws -> String {
        let (data, _) = try await session.data(from: url)
        guard let hash = Self.parseChecksum(String(decoding: data, as: UTF8.self), for: name) else {
            throw MediaError.extractor(String(localized: "The release's checksum file doesn't list \(name)."))
        }
        return hash
    }

    static func parseChecksum(_ text: String, for name: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        for line in lines {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard let hash = parts.first?.lowercased(), hash.count == 64, hash.allSatisfy(\.isHexDigit) else { continue }
            if parts.count == 1 && lines.count == 1 { return hash }
            if parts.dropFirst().contains(where: { $0.trimmingCharacters(in: CharacterSet(charactersIn: "*")) == name }) { return hash }
        }
        return nil
    }

    private func download(_ url: URL, sha256 expected: String) async throws -> URL {
        let (temp, response) = try await session.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MediaError.extractor(String(localized: "Download of \(url.lastPathComponent) failed.")) }
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
        try FileManager.default.moveItem(at: temp, to: kept)
        guard try Self.sha256(of: kept) == expected.lowercased() else {
            try? FileManager.default.removeItem(at: kept)
            throw MediaError.extractor(String(localized: "\(url.lastPathComponent) didn't match its published checksum, so it wasn't installed."))
        }
        return kept
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func install(_ file: URL, as target: URL) throws {
        let fm = FileManager.default
        let staged = target.appendingPathExtension("new")
        try? fm.removeItem(at: staged)
        try fm.moveItem(at: file, to: staged)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)
        _ = try fm.replaceItemAt(target, withItemAt: staged)
    }
}

/// Runs a helper program and collects its output, with a time limit. Cancelling the task stops it.
public enum ProcessRunner {
    public struct Result: Sendable {
        public var status: Int32
        public var output: Data
        public var errors: Data
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()
        func add(_ data: Data, error: Bool) { lock.lock(); if error { err.append(data) } else { out.append(data) }; lock.unlock() }
        var result: (Data, Data) { lock.lock(); defer { lock.unlock() }; return (out, err) }
    }

    public static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval) async throws -> Result {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let collector = Collector()
        out.fileHandleForReading.readabilityHandler = { collector.add($0.availableData, error: false) }
        err.fileHandleForReading.readabilityHandler = { collector.add($0.availableData, error: true) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, Error>) in
                process.terminationHandler = { p in
                    out.fileHandleForReading.readabilityHandler = nil
                    err.fileHandleForReading.readabilityHandler = nil
                    collector.add(out.fileHandleForReading.readDataToEndOfFile(), error: false)
                    collector.add(err.fileHandleForReading.readDataToEndOfFile(), error: true)
                    let (o, e) = collector.result
                    continuation.resume(returning: Result(status: p.terminationStatus, output: o, errors: e))
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if process.isRunning { process.terminate() } }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
