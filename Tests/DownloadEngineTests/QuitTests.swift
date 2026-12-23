import Foundation
import Testing
@testable import DownloadEngine

/// Quitting with downloads running: they stop writing, the list is saved with what they wrote, and they carry on
/// from there at the next launch.
@MainActor
@Suite(.serialized)
struct QuitTests {
    let root: URL
    let folder: URL
    let state: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("quit-tests-" + UUID().uuidString)
        folder = root.appendingPathComponent("Downloads", isDirectory: true)
        state = root.appendingPathComponent("downloads.json")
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

    func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }

    @Test func quittingStopsDownloadsAndTheyCarryOnAtTheNextLaunch() async throws {
        let server = try TestServer(.init(body: testBytes(900_000), bytesPerSecond: 300_000))
        let base = try await server.start()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }

        let center = DownloadCenter(stateURL: state, defaultFolder: folder)
        let id = center.add(url: base.appendingPathComponent("film.bin"))
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 100_000 }

        center.stopForQuit()
        let stopped = try #require(center.item(id))
        #expect(stopped.status == .queued, "listed to carry on at the next launch")
        #expect(stopped.receivedBytes > 100_000, "what was written is kept")
        #expect(center.activeCount == 0)

        // Nothing writes after it returns, and nothing new starts.
        let partial = stopped.partialFile
        let written = size(partial)
        let other = center.add(url: base.appendingPathComponent("later.bin"))
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(size(partial) == written, "the file stopped growing")
        #expect(center.item(other)?.status == .queued, "a download added while quitting doesn't start")

        // The list on disk already has the stopped download's bytes.
        let saved = try #require(DownloadCenter.load(state).items.first { $0.id == id })
        #expect(saved.receivedBytes == stopped.receivedBytes)

        // Next launch: it carries on from where it stopped and finishes intact.
        let before = server.requests.count
        let next = DownloadCenter(stateURL: state, defaultFolder: folder)
        #expect(next.item(id)?.status == .queued)
        next.pump()
        try await waitUntil { next.item(id)?.status == .completed }
        let done = try #require(next.item(id))
        #expect(try Data(contentsOf: done.destination) == testBytes(900_000))
        let after = server.requests.dropFirst(before).filter { $0.path.hasSuffix("film.bin") }
        #expect(!after.isEmpty && after.allSatisfy { ($0.range ?? "").hasPrefix("bytes=") && !($0.range ?? "").hasPrefix("bytes=0-") },
                "resumed from where it stopped, not from the start: \(after.map(\.range))")
    }

    @Test func aPerDownloadSpeedLimitSurvivesQuitting() async throws {
        let server = try TestServer(.init(body: testBytes(900_000), bytesPerSecond: 300_000))
        let base = try await server.start()
        defer { server.stop(); try? FileManager.default.removeItem(at: root) }

        let center = DownloadCenter(stateURL: state, defaultFolder: folder)
        let id = center.add(url: base.appendingPathComponent("limited.bin"))
        center.setSpeedLimit(id, bytesPerSecond: 200_000, keep: false)
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 50_000 }
        center.stopForQuit()
        #expect(center.item(id)?.speedLimit == 200_000)
        #expect(DownloadCenter.load(state).items.first { $0.id == id }?.speedLimit == 200_000)
    }
}
