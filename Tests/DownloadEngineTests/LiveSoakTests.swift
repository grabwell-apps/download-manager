import CryptoKit
import Foundation
import Testing
@testable import DownloadEngine

/// Real sites, real files, checked against the checksums their projects publish. Opt-in: set LIVE_SOAK=1.
/// Downloads into a temporary folder (or LIVE_SOAK_FOLDER) and deletes it afterwards unless LIVE_SOAK_KEEP is set.
/// About 600 MB in all.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LIVE_SOAK"] != nil))
struct LiveSoakTests {
    let env = ProcessInfo.processInfo.environment

    struct Target {
        var url: URL
        var sha256: String
    }

    // MARK: - Published checksums

    static func text(_ address: String) async throws -> String {
        let (data, response) = try await URLSession.shared.data(from: URL(string: address)!)
        #expect((response as? HTTPURLResponse)?.statusCode == 200, "\(address)")
        return String(decoding: data, as: UTF8.self)
    }

    /// Lines like "<sha256>  <name>" (sha256sum output).
    static func sum(_ name: String, in list: String) -> String? {
        for line in list.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count >= 2, parts.last.map({ $0.hasPrefix("*") ? String($0.dropFirst()) : String($0) }) == name,
               parts[0].count == 64 { return String(parts[0]).lowercased() }
        }
        return nil
    }

    struct GoRelease: Decodable {
        struct File: Decodable { var filename: String; var os: String; var arch: String; var kind: String; var sha256: String }
        var version: String
        var files: [File]
    }

    static func goFiles() async throws -> [String: Target] {
        let data = Data(try await text("https://go.dev/dl/?mode=json").utf8)
        let release = try #require(try JSONDecoder().decode([GoRelease].self, from: data).first)
        var out: [String: Target] = [:]
        for f in release.files where f.kind == "archive" && ["darwin", "linux"].contains(f.os) && ["arm64", "amd64"].contains(f.arch) {
            out["\(f.os)-\(f.arch)"] = Target(url: URL(string: "https://go.dev/dl/\(f.filename)")!, sha256: f.sha256)
        }
        return out
    }

    static func kernel() async throws -> Target {
        let sums = try await text("https://cdn.kernel.org/pub/linux/kernel/v6.x/sha256sums.asc")
        let sha = try #require(sum("linux-6.12.tar.xz", in: sums))
        return Target(url: URL(string: "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.tar.xz")!, sha256: sha)
    }

    static func node() async throws -> [Target] {
        let sums = try await text("https://nodejs.org/dist/latest-v22.x/SHASUMS256.txt")
        return sums.split(whereSeparator: \.isNewline).compactMap { line -> Target? in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 2, parts[1].hasSuffix("darwin-arm64.tar.xz") || parts[1].hasSuffix("linux-x64.tar.xz") else { return nil }
            return Target(url: URL(string: "https://nodejs.org/dist/latest-v22.x/\(parts[1])")!, sha256: String(parts[0]))
        }
    }

    /// A GitHub release file: the link redirects to a signed address on another host.
    static func ytDLP() async throws -> Target {
        let sums = try await text("https://github.com/yt-dlp/yt-dlp/releases/latest/download/SHA2-256SUMS")
        let sha = try #require(sum("yt-dlp_macos", in: sums))
        return Target(url: URL(string: "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_macos")!, sha256: sha)
    }

    // MARK: - Helpers

    func folder(_ name: String) throws -> URL {
        let base = env["LIVE_SOAK_FOLDER"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let url = base.appendingPathComponent("soak-\(name)-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func cleanUp(_ folder: URL) {
        if env["LIVE_SOAK_KEEP"] == nil { try? FileManager.default.removeItem(at: folder) }
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Waits for every download to end, printing progress every 10 s. Returns the most connections seen per download.
    func run(_ center: DownloadCenter, _ ids: [UUID], minutes: Double = 30) async throws -> [UUID: Int] {
        let deadline = Date().addingTimeInterval(minutes * 60)
        var lastReport = Date.distantPast
        var most: [UUID: Int] = [:]
        while Date() < deadline {
            for id in ids { most[id] = max(most[id] ?? 0, center.connectionDetails[id]?.count ?? 0) }
            let items = ids.compactMap { center.item($0) }
            if items.allSatisfy({ $0.status == .completed || $0.status == .failed || $0.status == .paused }) { break }
            if Date().timeIntervalSince(lastReport) >= 10 {
                lastReport = Date()
                let got = items.reduce(Int64(0)) { $0 + $1.receivedBytes }
                let total = items.reduce(Int64(0)) { $0 + ($1.totalBytes ?? 0) }
                print("  \(got / 1_000_000) of \(total / 1_000_000) MB, \(Int(center.totalSpeed / 1_000_000 * 10) / 10) MB/s, "
                      + "\(items.filter { $0.status == .downloading }.count) running")
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        return most
    }

    func check(_ center: DownloadCenter, _ id: UUID, _ target: Target) throws {
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(target.url.lastPathComponent): \(item.errorMessage ?? "")")
        guard item.status == .completed else { return }
        let sha = try Self.sha256(of: item.destination)
        #expect(sha == target.sha256, "\(item.fileName): checksum differs")
        print("  ✓ \(item.fileName) \(item.receivedBytes / 1_000_000) MB, checksum matches")
    }

    // MARK: - Scenarios

    /// Six files from five sites at once through the main queue (3 at a time), each checked.
    @Test func manyFilesFromSeveralSitesAtOnce() async throws {
        let go = try await Self.goFiles()
        let targets = [try await Self.kernel(), go["darwin-arm64"]!, go["linux-amd64"]!, try await Self.ytDLP()] + (try await Self.node())
        let folder = try folder("many")
        defer { cleanUp(folder) }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.setMaxSimultaneous(3)
        let started = Date()
        let ids = targets.map { center.add(url: $0.url, folder: folder) }
        let most = try await run(center, ids)
        let seconds = Date().timeIntervalSince(started)
        let bytes = ids.compactMap { center.item($0)?.receivedBytes }.reduce(0, +)
        print("many: \(bytes / 1_000_000) MB in \(Int(seconds)) s (\(Int(Double(bytes) / seconds / 100_000) / 10) MB/s); connections: \(most.values.sorted())")
        for (id, target) in zip(ids, targets) { try check(center, id, target) }
        #expect(most.values.contains { $0 > 1 }, "large files use several connections")
    }

    /// Paused twice, then the list is saved and read back by a new center (as after quitting), and finished there.
    @Test func pausedSavedReloadedAndResumed() async throws {
        let target = try #require(try await Self.goFiles()["linux-arm64"])
        let folder = try folder("reload")
        defer { cleanUp(folder) }
        let state = folder.appendingPathComponent("state/downloads.json")
        var center: DownloadCenter? = DownloadCenter(stateURL: state, defaultFolder: folder)
        let id = center!.add(url: target.url, folder: folder)
        for fraction in [0.2, 0.45] {
            let deadline = Date().addingTimeInterval(600)
            while Date() < deadline, let item = center!.item(id), (item.progress ?? 0) < fraction, item.status != .failed {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            center!.pause([id])
            let paused = center!.item(id)!.receivedBytes
            print("reload: paused at \(paused / 1_000_000) MB")
            try await Task.sleep(nanoseconds: 1_500_000_000)
            if fraction < 0.4 { center!.resume([id]) }
        }
        let before = center!.item(id)!.receivedBytes
        center!.saveNow()
        center = nil
        let reloaded = DownloadCenter(stateURL: state, defaultFolder: folder)
        let item = try #require(reloaded.item(id))
        #expect(item.status == .paused)
        #expect(item.receivedBytes == before, "what was downloaded is kept")
        reloaded.resume([id])
        _ = try await run(reloaded, [id])
        try check(reloaded, id, target)
    }

    /// A speed limit holds, and lifting it lets the download finish intact.
    @Test func speedLimitHoldsAndLifts() async throws {
        let target = try #require(try await Self.goFiles()["darwin-amd64"])
        let folder = try folder("limit")
        defer { cleanUp(folder) }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let limit = 1_500_000.0
        center.setLimit(bytesPerSecond: limit)
        let id = center.add(url: target.url, folder: folder)
        try await Task.sleep(nanoseconds: 4_000_000_000) // past the start
        let from = center.item(id)!.receivedBytes
        try await Task.sleep(nanoseconds: 12_000_000_000)
        let rate = Double(center.item(id)!.receivedBytes - from) / 12
        print("limit: \(Int(rate / 1000)) KB/s with a \(Int(limit / 1000)) KB/s limit")
        #expect(rate <= limit * 1.25)
        #expect(rate >= limit * 0.4, "and it isn't stalled")
        center.setLimit(bytesPerSecond: nil)
        _ = try await run(center, [id])
        try check(center, id, target)
    }

    /// The same file over FTP and over HTTPS from the GNU server comes out identical.
    @Test func ftpAndHTTPSGiveTheSameFile() async throws {
        let folder = try folder("ftp")
        defer { cleanUp(folder) }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let ftp = center.add(url: URL(string: "ftp://ftp.gnu.org/gnu/hello/hello-2.12.1.tar.gz")!, fileName: "ftp.tar.gz", folder: folder)
        let web = center.add(url: URL(string: "https://ftp.gnu.org/gnu/hello/hello-2.12.1.tar.gz")!, fileName: "web.tar.gz", folder: folder)
        _ = try await run(center, [ftp, web], minutes: 5)
        let a = try #require(center.item(ftp)), b = try #require(center.item(web))
        #expect(a.status == .completed, "\(a.errorMessage ?? "")")
        #expect(b.status == .completed, "\(b.errorMessage ?? "")")
        guard a.status == .completed, b.status == .completed else { return }
        #expect(try Self.sha256(of: a.destination) == (try Self.sha256(of: b.destination)))
        print("ftp: \(a.receivedBytes) bytes, identical over FTP and HTTPS")
    }
}
