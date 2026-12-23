import Foundation
import Testing
@testable import DownloadEngine

/// Downloads started while their start window is open: they wait in a temporary folder until the user decides.
@MainActor
@Suite(.serialized)
struct EarlyStartTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("early-start-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        DownloadTask.trashesReplacedFiles = false
    }

    func waitUntil(timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out")
    }

    func contents(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    @Test func aSmallFileFinishesInTheTemporaryFolderAndMovesOnStart() async throws {
        let server = try TestServer(.init(body: testBytes(5_000)))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        var announced: [UUID] = []
        center.onFinished = { if $0.awaitingStart != true { announced.append($0.id) } }
        let id = center.addAwaitingStart(url: base.appendingPathComponent("small.txt"))
        try await waitUntil { center.item(id)?.status == .completed }
        let waiting = try #require(center.item(id))
        #expect(waiting.awaitingStart == true)
        #expect(waiting.destination.path.hasPrefix(center.stagingRoot.path), "nothing lands in the user's folder yet")
        #expect(contents(folder).isEmpty)
        #expect(announced.isEmpty)

        try center.confirmStart(id, fileName: "chosen.txt", folder: folder, replacing: false)
        let item = try #require(center.item(id))
        #expect(item.awaitingStart == nil)
        #expect(item.status == .completed)
        #expect(item.destination == folder.appendingPathComponent("chosen.txt"))
        #expect(try Data(contentsOf: item.destination) == testBytes(5_000))
        #expect(contents(center.stagingRoot).isEmpty, "its temporary folder is gone")
    }

    @Test func anEarlyDownloadPausedInTheStartWindowCarriesOnFromWhereItStopped() async throws {
        let server = try TestServer(.init(body: testBytes(900_000), bytesPerSecond: 300_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.addAwaitingStart(url: base.appendingPathComponent("metered.bin"))
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 50_000 }
        center.pause([id]) // "Download while I decide" turned off
        let kept = try #require(center.item(id)).receivedBytes
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(center.item(id)?.status == .paused)
        #expect(center.item(id)?.receivedBytes == kept, "nothing more arrives while it is off")

        try center.confirmStart(id, fileName: nil, folder: folder, replacing: false) // Start Download
        center.resume([id])
        try await waitUntil { center.item(id)?.status == .completed }
        let item = try #require(center.item(id))
        #expect(item.destination == folder.appendingPathComponent("metered.bin"))
        #expect(try Data(contentsOf: item.destination) == testBytes(900_000))
    }

    @Test func aRunningDownloadCarriesOnInTheChosenFolder() async throws {
        let server = try TestServer(.init(body: testBytes(4_000_000), bytesPerSecond: 150_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.addAwaitingStart(url: base.appendingPathComponent("big.bin"))
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 100_000 }
        let target = folder.appendingPathComponent("Sub", isDirectory: true)
        try center.confirmStart(id, fileName: nil, folder: target, replacing: false)
        #expect(center.item(id)?.awaitingStart == nil)
        #expect(center.item(id)?.status.isActive == true)
        // Slow on purpose (it must still be running when moved): about 25 s alone, longer next to other tests.
        try await waitUntil(timeout: 90) { center.item(id)?.status == .completed }
        #expect(center.item(id)?.awaitingStart == nil, "the restarted download no longer waits (or its finish would go unannounced)")
        #expect(contents(target) == ["big.bin"])
        #expect(try Data(contentsOf: target.appendingPathComponent("big.bin")) == testBytes(4_000_000))
        #expect(contents(center.stagingRoot).isEmpty)
    }

    @Test func cancellingThrowsAwayWhatArrived() async throws {
        let server = try TestServer(.init(body: testBytes(5_000)))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.addAwaitingStart(url: base.appendingPathComponent("small.txt"))
        try await waitUntil { center.item(id)?.status == .completed }
        center.discardAwaiting(id)
        #expect(center.item(id) == nil)
        #expect(contents(center.stagingRoot).isEmpty)
        #expect(contents(folder).isEmpty)
    }

    @Test func aFileAlreadyThereIsKeptUnlessReplaced() async throws {
        let server = try TestServer(.init(body: testBytes(5_000)))
        let base = try await server.start()
        defer { server.stop() }
        try Data("old".utf8).write(to: folder.appendingPathComponent("same.txt"))
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let kept = center.addAwaitingStart(url: base.appendingPathComponent("same.txt"))
        let replaced = center.addAwaitingStart(url: base.appendingPathComponent("same.txt"))
        try await waitUntil { [kept, replaced].allSatisfy { center.item($0)?.status == .completed } }
        try center.confirmStart(kept, fileName: "same.txt", folder: folder, replacing: false)
        #expect(center.item(kept)?.fileName == "same (2).txt")
        #expect(try Data(contentsOf: folder.appendingPathComponent("same.txt")) == Data("old".utf8))
        try center.confirmStart(replaced, fileName: "same.txt", folder: folder, replacing: true)
        #expect(center.item(replaced)?.fileName == "same.txt")
        #expect(try Data(contentsOf: folder.appendingPathComponent("same.txt")) == testBytes(5_000))
    }

    @Test func anUnansweredDownloadIsDroppedAtTheNextLaunch() async throws {
        let server = try TestServer(.init(body: testBytes(5_000)))
        let base = try await server.start()
        defer { server.stop() }
        let state = folder.appendingPathComponent("state/downloads.json")
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        let first = DownloadCenter(stateURL: state, defaultFolder: folder)
        let waiting = first.addAwaitingStart(url: base.appendingPathComponent("small.txt"))
        let kept = first.add(url: base.appendingPathComponent("kept.txt"))
        try await waitUntil { [waiting, kept].allSatisfy { first.item($0)?.status == .completed } }
        #expect(first.stagingRoot.deletingLastPathComponent() == state.deletingLastPathComponent())
        first.saveNow()

        let second = DownloadCenter(stateURL: state, defaultFolder: folder)
        #expect(second.item(waiting) == nil)
        #expect(second.item(kept)?.status == .completed)
        #expect(!FileManager.default.fileExists(atPath: second.stagingRoot.path))
    }

    @Test func oldSavedItemsLoadWithoutTheFlag() throws {
        let item = DownloadItem(url: URL(string: "https://example.com/a")!, folder: folder)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as! [String: Any]
        json["awaitingStart"] = nil
        let decoded = try JSONDecoder().decode(DownloadItem.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.awaitingStart == nil)
    }
}
