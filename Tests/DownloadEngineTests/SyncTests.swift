import Foundation
import Testing
@testable import DownloadEngine

struct VersionCheckTests {
    @Test func comparesSizeTagAndDate() {
        let before = ServerInfo(totalBytes: 100, acceptsRanges: true, etag: "\"a\"", lastModified: "Mon, 01 Jan 2024 00:00:00 GMT")
        func now(_ size: Int64?, _ etag: String?, _ date: String?) -> LinkInfo {
            LinkInfo(fileName: "f", size: size, mimeType: nil, resumable: true, etag: etag, lastModified: date)
        }
        #expect(VersionCheck.compare(before: before, now: now(100, "\"a\"", "Mon, 01 Jan 2024 00:00:00 GMT")) == .unchanged)
        #expect(VersionCheck.compare(before: before, now: now(101, "\"a\"", nil)) == .changed)
        #expect(VersionCheck.compare(before: before, now: now(100, "\"b\"", nil)) == .changed)
        #expect(VersionCheck.compare(before: before, now: now(nil, nil, "Tue, 02 Jan 2024 00:00:00 GMT")) == .changed)
        #expect(VersionCheck.compare(before: before, now: now(nil, nil, "Tue, 02 Jan 2024 00:00:00 GMT"), ignoringDateChanges: true)
                    != .changed)
        if case .unknown = VersionCheck.compare(before: ServerInfo(), now: now(nil, nil, nil)) {} else { Issue.record("expected unknown") }
    }
}

@MainActor
struct SyncQueueTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sync-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func wait(_ what: String, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if done() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out waiting for \(what)")
    }

    @Test func aSyncQueueDownloadsNewerVersionsOnly() async throws {
        DownloadTask.trashesReplacedFiles = false
        let first = testBytes(400_000, seed: 41), newer = testBytes(450_000, seed: 42), other = testBytes(300_000, seed: 43)
        let server = try TestServer(.init(body: first, routes: ["/other.bin": other]))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let a = center.add(url: base.appendingPathComponent("a.bin"))
        let b = center.add(url: base.appendingPathComponent("other.bin"))
        try await wait("first downloads") { center.item(a)?.status == .completed && center.item(b)?.status == .completed }
        let queue = center.addQueue(name: "Mirror")
        center.updateQueue(queue) { $0.synchronizes = true }
        center.moveToQueue([a, b], queueID: queue)

        // The server's a.bin changes size; other.bin stays the same.
        var config = server.config
        config.body = newer
        config.routes = ["/other.bin": other]
        server.config = config
        var synced: [SyncSummary] = []
        var finished = 0
        center.onSynced = { _, summary in synced.append(summary) }
        center.onQueueFinished = { _ in finished += 1 }
        center.startQueue(queue)
        try await wait("the sync and the new download") { finished == 1 }
        #expect(synced.first?.updated == [a])
        #expect(synced.first?.unchanged == [b])
        let item = try #require(center.item(a))
        #expect(item.status == .completed)
        #expect(item.fileName == "a.bin", "same name, replaced in place: \(item.fileName)")
        #expect(try Data(contentsOf: item.destination) == newer)
        #expect(center.queue(queue)?.lastSync != nil)
        #expect(center.queue(queue)?.isRunning == nil)
    }
}
