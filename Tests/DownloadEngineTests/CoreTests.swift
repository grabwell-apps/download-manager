import Foundation
import Testing
@testable import DownloadEngine

struct PlanningTests {
    @Test func splitTakesTheBackHalfOfTheLargestRange() {
        var segments = SegmentPlanner.initial(totalBytes: 10_000_000)
        #expect(segments == [Segment(start: 0, end: 9_999_999)])
        let i = SegmentPlanner.split(&segments, busy: [0])
        #expect(i == 1)
        #expect(segments[0].end + 1 == segments[1].start)
        #expect(segments[1].end == 9_999_999)
        #expect(abs(segments[0].length - segments[1].length) <= 1)
        // The busy range keeps what it already received.
        segments[0].received = 4_000_000
        let j = SegmentPlanner.split(&segments, busy: [0, 1])
        #expect(j == 2)
        #expect(segments.reduce(0) { $0 + $1.length } == 10_000_000)
        #expect(segments[2].start > segments[0].nextOffset)
    }

    @Test func idleRangesComeBeforeSplits() {
        var segments = [Segment(start: 0, end: 99, received: 100), Segment(start: 100, end: 5_000_000)]
        #expect(SegmentPlanner.split(&segments, busy: []) == 1)
        #expect(segments.count == 2)
    }

    @Test func smallRangesAreNotSplit() {
        var segments = SegmentPlanner.initial(totalBytes: 600_000)
        #expect(SegmentPlanner.split(&segments, busy: [0]) == nil)
    }

    @Test func responseFacts() {
        let partial = ResponseFacts(status: 206, headers: ["Content-Range": "bytes 0-0/12345", "ETag": "\"a\"",
                                                           "Content-Type": "application/pdf; charset=binary"])
        #expect(partial.isPartial && partial.acceptsRanges && partial.totalBytes == 12345 && partial.rangeStart == 0)
        #expect(partial.mimeType == "application/pdf")
        let full = ResponseFacts(status: 200, headers: ["content-length": "99"])
        #expect(!full.isPartial && full.totalBytes == 99 && !full.acceptsRanges)
        #expect(ResponseFacts(status: 206, headers: ["Content-Range": "bytes 5-9/*"]).totalBytes == nil)
    }

    @Test func fileNames() {
        #expect(FileNaming.name(fromContentDisposition: "attachment; filename=\"report 2026.pdf\"") == "report 2026.pdf")
        // A right-to-left override would show "invoice\u{202E}fdp.exe" as "invoiceexe.pdf".
        #expect(FileNaming.sanitize("invoice\u{202E}fdp.exe") == "invoicefdp.exe")
        #expect(FileNaming.sanitize("\u{200F}clip\u{2066}\u{200E}.mp4\u{2069}") == "clip.mp4")
        #expect(FileNaming.name(fromContentDisposition: "attachment; filename*=UTF-8''report%E2%80%AEfdp.exe") == "reportfdp.exe")
        #expect(FileNaming.sanitize("שיר.mp3") == "שיר.mp3", "right-to-left letters themselves stay")
        #expect(FileNaming.name(fromContentDisposition: "attachment; filename=x.bin; filename*=UTF-8''caf%C3%A9.txt") == "café.txt")
        #expect(FileNaming.name(fromContentDisposition: "inline; filename=\"../../etc/passwd\"") == "-..-etc-passwd")
        #expect(FileNaming.name(fromURL: URL(string: "https://e.com/a/My%20File.zip?x=1")!) == "My File.zip")
        #expect(FileNaming.choose(suggested: nil, url: URL(string: "https://e.com/get")!, mimeType: "application/pdf") == "get.pdf")
        #expect(FileNaming.choose(suggested: nil, url: URL(string: "https://e.com/")!, mimeType: nil) == "e.com")
        let folder = URL(fileURLWithPath: "/tmp/x")
        let existing: Set<String> = ["/tmp/x/a.zip", "/tmp/x/a (2).zip"]
        #expect(FileNaming.unique("a.zip", in: folder, exists: { existing.contains($0.path) }) == "a (3).zip")
        #expect(FileNaming.unique("a.zip", in: folder, reserved: ["a.zip"], exists: { _ in false }) == "a (2).zip")
    }

    @Test func nameRegistryKeepsSimultaneousDownloadsApart() {
        let registry = NameRegistry()
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        #expect(registry.claim("setup.dmg", in: folder) == "setup.dmg")
        #expect(registry.claim("setup.dmg", in: folder) == "setup (2).dmg")
        registry.release("setup.dmg", in: folder)
        #expect(registry.claim("setup.dmg", in: folder) == "setup.dmg")
    }

    @Test func categories() {
        #expect(Category.match(fileName: "Movie.MKV", in: Category.defaults)?.id == "video")
        #expect(Category.match(fileName: "noext", in: Category.defaults) == nil)
    }

    @Test func batchPatterns() throws {
        let urls = try BatchPattern.expand("https://e.com/img*.jpg", .numbers(from: 8, to: 11, width: 3))
        #expect(urls.map(\.lastPathComponent) == ["img008.jpg", "img009.jpg", "img010.jpg", "img011.jpg"])
        let letters = try BatchPattern.expand("https://e.com/part_*.zip", .letters(from: "a", to: "c"))
        #expect(letters.map(\.lastPathComponent) == ["part_a.zip", "part_b.zip", "part_c.zip"])
        #expect(throws: BatchPattern.Failure.tooMany(1001)) { try BatchPattern.expand("https://e.com/*", .numbers(from: 0, to: 1000, width: 1)) }
        #expect(throws: BatchPattern.Failure.noWildcard) { try BatchPattern.expand("https://e.com/a", .numbers(from: 0, to: 1, width: 1)) }
        #expect(throws: BatchPattern.Failure.invalidURL) { try BatchPattern.expand("file:///etc/*", .numbers(from: 0, to: 1, width: 1)) }
    }

    @Test func limiterAsksForAWaitWhenOverBudget() {
        let limiter = SpeedLimiter(bytesPerSecond: 1000)
        let t = Date()
        #expect(limiter.consume(500, now: t) > 0) // empty bucket at the start
        limiter.setLimit(nil)
        #expect(limiter.consume(10_000_000) == 0)
    }

    @Test func savedStateRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        var state = SavedState()
        var item = DownloadItem(url: URL(string: "https://e.com/a.zip")!, folder: URL(fileURLWithPath: "/tmp"))
        item.segments = [Segment(start: 0, end: 9, received: 4)]
        state.items = [item]
        try JSONEncoder().encode(state).write(to: url)
        let loaded = try JSONDecoder().decode(SavedState.self, from: Data(contentsOf: url))
        #expect(loaded.items.first?.segments == item.segments)
        #expect(loaded.queues.first?.id == DownloadQueue.mainID)
        // An older file with only items still loads, with default queues and categories.
        let minimal = try JSONDecoder().decode(SavedState.self, from: Data("{}".utf8))
        #expect(minimal.categories.count == Category.defaults.count)
    }
}

/// Downloads from a local test server. Each test gets its own server and folder.
@MainActor
@Suite(.serialized)
struct EngineTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("download-engine-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func waitFor(_ center: DownloadCenter, _ id: UUID, timeout: TimeInterval = 20,
                 until done: (DownloadItem) -> Bool) async throws -> DownloadItem {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let item = center.item(id), done(item) { return item }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out; last state: \(String(describing: center.item(id)?.status))")
        return try #require(center.item(id))
    }

    @Test func segmentedDownloadMatchesTheServer() async throws {
        let body = testBytes(6_000_000)
        let server = try TestServer(.init(body: body, contentDisposition: "attachment; filename=\"data.bin\"", bytesPerSecond: 3_000_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 4
        let id = center.add(url: base.appendingPathComponent("file"))
        let item = try await waitFor(center, id) { $0.status == .completed || $0.status == .failed }
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(item.fileName == "data.bin")
        #expect(try Data(contentsOf: item.destination) == body)
        #expect(!FileManager.default.fileExists(atPath: item.partialFile.path))
        #expect(item.segments.count > 1)
        // Every range after the first went to a later offset.
        #expect(server.requests.filter { $0.range != nil && $0.range != "bytes=0-" }.count >= 1)
        let whereFrom = try? URL(fileURLWithPath: item.destination.path).resourceValues(forKeys: [.quarantinePropertiesKey])
        #expect(whereFrom?.quarantineProperties != nil)
    }

    @Test func serverWithoutRangesStreamsOnce() async throws {
        let body = testBytes(1_500_000, seed: 3)
        let server = try TestServer(.init(body: body, supportsRanges: false, contentType: "application/zip"))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.add(url: base.appendingPathComponent("download"))
        let item = try await waitFor(center, id) { $0.status == .completed || $0.status == .failed }
        #expect(item.status == .completed)
        #expect(item.fileName == "download.zip")
        #expect(item.server?.acceptsRanges == false)
        #expect(try Data(contentsOf: item.destination) == body)
        #expect(server.requests.count == 1)
    }

    @Test func pauseAndResumeContinueFromTheSameBytes() async throws {
        let body = testBytes(3_000_000, seed: 9)
        let server = try TestServer(.init(body: body, bytesPerSecond: 400_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 2
        let id = center.add(url: base.appendingPathComponent("slow.bin"))
        _ = try await waitFor(center, id) { $0.receivedBytes > 600_000 }
        center.pause([id])
        let paused = try #require(center.item(id))
        #expect(paused.status == .paused)
        #expect(FileManager.default.fileExists(atPath: paused.partialFile.path))
        let before = server.requests.count
        var config = server.config
        config.bytesPerSecond = nil
        server.config = config
        center.resume([id])
        let item = try await waitFor(center, id) { $0.status == .completed || $0.status == .failed }
        #expect(item.status == .completed)
        #expect(try Data(contentsOf: item.destination) == body)
        let resumed = server.requests.dropFirst(before)
        #expect(resumed.allSatisfy { $0.ifRange == "\"v1\"" })
        #expect(resumed.contains { ($0.range ?? "").hasPrefix("bytes=") && $0.range != "bytes=0-" })
    }

    @Test func aChangedFileStartsAgain() async throws {
        let body = testBytes(2_000_000, seed: 1)
        let server = try TestServer(.init(body: body, bytesPerSecond: 400_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 1
        let id = center.add(url: base.appendingPathComponent("v.bin"))
        _ = try await waitFor(center, id) { $0.receivedBytes > 300_000 }
        center.pause([id])
        let newBody = testBytes(2_000_000, seed: 2)
        server.config = .init(body: newBody, etag: "\"v2\"")
        center.resume([id])
        let item = try await waitFor(center, id) { $0.status == .completed || $0.status == .failed }
        #expect(item.status == .completed)
        #expect(try Data(contentsOf: item.destination) == newBody)
    }

    @Test func connectionLimitsAreRespected() async throws {
        let body = testBytes(4_000_000, seed: 5)
        let server = try TestServer(.init(body: body, bytesPerSecond: 2_000_000, maxConnections: 2))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 6
        let id = center.add(url: base.appendingPathComponent("limited.bin"))
        let item = try await waitFor(center, id, timeout: 30) { $0.status == .completed || $0.status == .failed }
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(try Data(contentsOf: item.destination) == body)
    }

    @Test func missingFileFails() async throws {
        let server = try TestServer(.init(body: Data()))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.add(url: base.appendingPathComponent("missing"))
        let item = try await waitFor(center, id) { $0.status == .failed || $0.status == .completed }
        #expect(item.status == .failed)
        #expect(item.errorMessage?.contains("404") == true)
    }

    @Test func queueRunsOneAtATimeWhenAsked() async throws {
        let server = try TestServer(.init(body: testBytes(800_000), bytesPerSecond: 800_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.setMaxSimultaneous(1)
        let a = center.add(url: base.appendingPathComponent("a.bin"))
        let b = center.add(url: base.appendingPathComponent("b.bin"))
        #expect(center.item(a)?.status == .downloading)
        #expect(center.item(b)?.status == .queued)
        _ = try await waitFor(center, b) { $0.status == .completed }
        #expect(center.item(a)?.status == .completed)
    }

    @Test func sameNameTwiceGetsTwoFiles() async throws {
        let server = try TestServer(.init(body: testBytes(300_000), contentDisposition: "attachment; filename=same.bin"))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let a = center.add(url: base.appendingPathComponent("1"))
        let b = center.add(url: base.appendingPathComponent("2"))
        let ia = try await waitFor(center, a) { $0.status == .completed }
        let ib = try await waitFor(center, b) { $0.status == .completed }
        #expect(Set([ia.fileName, ib.fileName]) == ["same.bin", "same (2).bin"])
    }
}

/// A Keychain stand-in for the kept cookies.
private final class MemoryCookieKeeper: CookieKeeper {
    var stored: [UUID: KeptCookies] = [:]
    var writes = 0
    func keep(_ cookies: KeptCookies, for id: UUID) { stored[id] = cookies; writes += 1 }
    func cookies(for id: UUID) -> KeptCookies? { stored[id] }
    func forget(_ id: UUID) { stored[id] = nil }
    func keptIDs() -> Set<UUID> { Set(stored.keys) }
}

@MainActor
struct KeptCookieTests {
    @Test func anUnfinishedDownloadsCookiesSurviveARestartOutsideTheList() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kept-cookies-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = folder.appendingPathComponent("downloads.json")
        let keeper = MemoryCookieKeeper()

        let first = DownloadCenter(stateURL: state, defaultFolder: folder)
        first.keepCookies(with: keeper)
        let video = first.add(url: URL(string: "https://videos.example.com/v.mp4")!, headers: ["Cookie": "session=abc"], start: false)
        let plain = first.add(url: URL(string: "https://example.com/a.zip")!, start: false)
        first.saveNow()
        first.saveNow()
        #expect(keeper.stored[video]?.cookie == "session=abc")
        #expect(keeper.stored[plain] == nil)
        #expect(keeper.writes == 1) // unchanged cookies aren't written again
        // Never in the list on disk.
        #expect(!(try String(contentsOf: state, encoding: .utf8)).contains("session=abc"))

        // After a restart: back with their download, once the keeper is attached.
        let second = DownloadCenter(stateURL: state, defaultFolder: folder)
        #expect(second.item(video)?.headers["Cookie"] == nil)
        second.keepCookies(with: keeper)
        #expect(second.item(video)?.headers["Cookie"] == "session=abc")

        // Removed: forgotten.
        second.remove([video], deleteFiles: false)
        second.saveNow()
        #expect(keeper.stored.isEmpty)

        // Kept for a download that's no longer in the list (or finished): forgotten at the start.
        keeper.stored[UUID()] = KeptCookies(of: DownloadItem(url: URL(string: "https://e.com/x")!, fileName: "x", folder: folder,
                                                             headers: ["Cookie": "old=1"]))
        let third = DownloadCenter(stateURL: state, defaultFolder: folder)
        third.keepCookies(with: keeper)
        #expect(keeper.stored.isEmpty)

        // Turned off: everything kept is forgotten.
        _ = third.add(url: URL(string: "https://videos.example.com/w.mp4")!, headers: ["Cookie": "s=2"], start: false)
        third.saveNow()
        #expect(keeper.stored.count == 1)
        third.keepCookies(with: nil)
        #expect(keeper.stored.isEmpty)
    }
}
