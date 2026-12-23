import Foundation
import Testing
@testable import DownloadEngine

/// Settings › Downloads › "Keep unfinished downloads in a separate folder": unfinished data waits there and moves
/// into place when the download finishes. Off, it is a `.partial` file next to the finished file.
@MainActor
@Suite(.serialized)
struct UnfinishedFolderTests {
    let root: URL
    let folder: URL
    let unfinished: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("unfinished-folder-tests-" + UUID().uuidString)
        folder = root.appendingPathComponent("Downloads", isDirectory: true)
        unfinished = root.appendingPathComponent("Unfinished", isDirectory: true)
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

    func slowServer() throws -> TestServer { try TestServer(.init(body: testBytes(900_000), bytesPerSecond: 300_000)) }

    @Test func aDownloadWaitsInTheUnfinishedFolderAndMovesIntoPlace() async throws {
        let server = try slowServer()
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.unfinishedFolder = unfinished
        let id = center.add(url: base.appendingPathComponent("movie.bin"))
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 50_000 }
        let running = try #require(center.item(id))
        #expect(running.unfinishedFolder == unfinished)
        #expect(running.partialFile.deletingLastPathComponent().standardizedFileURL == unfinished.standardizedFileURL)
        #expect(running.partialFile.lastPathComponent.hasPrefix("movie.bin."), "the name stays readable")
        #expect(running.partialFile.lastPathComponent.hasSuffix(".partial"))
        #expect(FileManager.default.fileExists(atPath: running.partialFile.path))
        #expect(!contents(folder).contains { $0.hasSuffix(".partial") }, "nothing unfinished next to the file")

        try await waitUntil { center.item(id)?.status == .completed }
        let done = try #require(center.item(id))
        #expect(done.destination == folder.appendingPathComponent("movie.bin"))
        #expect(try Data(contentsOf: done.destination) == testBytes(900_000))
        #expect(contents(unfinished).isEmpty, "the unfinished file moved away")
    }

    @Test func offKeepsThePartialFileNextToTheFile() async throws {
        let server = try slowServer()
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.add(url: base.appendingPathComponent("plain.bin"))
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 50_000 }
        #expect(center.item(id)?.unfinishedFolder == nil)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("plain.bin.partial").path))
        try await waitUntil { center.item(id)?.status == .completed }
        #expect(contents(folder) == ["plain.bin"])
    }

    @Test func dataAlreadyOnDiskStaysWhereItIsWhenTheSettingChanges() async throws {
        let server = try slowServer()
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.add(url: base.appendingPathComponent("half.bin"))
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 50_000 }
        center.pause([id])
        let before = try #require(center.item(id)).receivedBytes

        center.unfinishedFolder = unfinished
        center.resume([id])
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > before + 50_000 || center.item(id)?.status == .completed }
        #expect(center.item(id)?.unfinishedFolder == nil, "its data was already next to the file")
        #expect(contents(unfinished).isEmpty)
        try await waitUntil { center.item(id)?.status == .completed }
        #expect(try Data(contentsOf: folder.appendingPathComponent("half.bin")) == testBytes(900_000))
    }

    @Test func aDownloadAddedBeforeTheSettingChangedUsesItWhenItStarts() async throws {
        let server = try slowServer()
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.add(url: base.appendingPathComponent("later.bin"), start: false)
        center.unfinishedFolder = unfinished
        center.resume([id])
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 50_000 }
        #expect(center.item(id)?.unfinishedFolder == unfinished)
        #expect(contents(unfinished).count == 1)
        try await waitUntil { center.item(id)?.status == .completed }
        #expect(contents(folder) == ["later.bin"])
    }

    @Test func movingOrRenamingKeepsTheUnfinishedData() async throws {
        let server = try slowServer()
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.unfinishedFolder = unfinished
        let id = center.add(url: base.appendingPathComponent("first.bin"))
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 50_000 }
        center.pause([id])
        let other = root.appendingPathComponent("Elsewhere", isDirectory: true)

        try center.relocate(id, folder: other)
        let moved = try #require(center.item(id))
        #expect(FileManager.default.fileExists(atPath: moved.partialFile.path), "same unfinished file, still there")
        #expect(moved.partialFile.deletingLastPathComponent().standardizedFileURL == unfinished.standardizedFileURL)

        try center.relocate(id, fileName: "second.bin")
        let renamed = try #require(center.item(id))
        #expect(renamed.partialFile.lastPathComponent.hasPrefix("second.bin."))
        #expect(FileManager.default.fileExists(atPath: renamed.partialFile.path))
        #expect(contents(unfinished).count == 1)

        center.resume([id])
        try await waitUntil { center.item(id)?.status == .completed }
        #expect(try Data(contentsOf: other.appendingPathComponent("second.bin")) == testBytes(900_000))
        #expect(contents(unfinished).isEmpty)
    }

    @Test func aDownloadStartedInTheStartWindowMovesToTheUnfinishedFolderOnStart() async throws {
        let server = try slowServer()
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.unfinishedFolder = unfinished
        let id = center.addAwaitingStart(url: base.appendingPathComponent("early.bin"))
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 50_000 }
        #expect(center.item(id)?.unfinishedFolder == nil, "it waits in the start window's own folder")
        try center.confirmStart(id, fileName: nil, folder: folder, replacing: false)
        let item = try #require(center.item(id))
        #expect(item.unfinishedFolder == unfinished)
        if item.status != .completed {
            #expect(FileManager.default.fileExists(atPath: item.partialFile.path))
        }
        try await waitUntil { center.item(id)?.status == .completed }
        #expect(try Data(contentsOf: folder.appendingPathComponent("early.bin")) == testBytes(900_000))
        #expect(contents(unfinished).isEmpty)
    }

    @Test func removingADownloadDeletesItsUnfinishedFile() async throws {
        let server = try slowServer()
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.unfinishedFolder = unfinished
        let id = center.add(url: base.appendingPathComponent("gone.bin"))
        try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 50_000 }
        center.remove([id], deleteFiles: false)
        #expect(contents(unfinished).isEmpty)
    }

    @Test func aNameTakenWhileDownloadingStillFinishesUnderANewName() async throws {
        for apart in [false, true] {
            let server = try slowServer()
            let base = try await server.start()
            defer { server.stop() }
            let target = root.appendingPathComponent(apart ? "clash-apart" : "clash-next", isDirectory: true)
            let center = DownloadCenter(stateURL: nil, defaultFolder: target)
            center.unfinishedFolder = apart ? unfinished : nil
            let id = center.add(url: base.appendingPathComponent("taken.bin"))
            try await waitUntil { (center.item(id)?.receivedBytes ?? 0) > 50_000 }
            try Data("someone else's".utf8).write(to: target.appendingPathComponent("taken.bin"))
            try await waitUntil { center.item(id)?.status == .completed || center.item(id)?.status == .failed }
            let done = try #require(center.item(id))
            #expect(done.status == .completed, "\(done.errorMessage ?? "")")
            #expect(done.fileName != "taken.bin")
            #expect(try Data(contentsOf: done.destination) == testBytes(900_000))
            #expect(try Data(contentsOf: target.appendingPathComponent("taken.bin")) == Data("someone else's".utf8))
        }
    }

    @Test func leftoversInTheUnfinishedFolderAreFoundButOwnedOnesAreNot() throws {
        try FileManager.default.createDirectory(at: unfinished, withIntermediateDirectories: true)
        var owned = DownloadItem(url: URL(string: "https://example.com/a.zip")!, fileName: "a.zip", folder: folder)
        owned.unfinishedFolder = unfinished
        FileManager.default.createFile(atPath: owned.partialFile.path, contents: Data(count: 10))
        let orphan = unfinished.appendingPathComponent("b.zip.0a1b2c3d.partial")
        FileManager.default.createFile(atPath: orphan.path, contents: Data(count: 20))
        let found = LeftoverParts.find(in: [folder, unfinished], keeping: [owned])
        #expect(found.files.map(\.lastPathComponent) == [orphan.lastPathComponent])
        #expect(found.bytes == 20)
        let all = LeftoverParts.all(in: [folder, unfinished], items: [owned])
        #expect(all.files.count == 2)
    }

    @Test func aSavedListWithoutTheFieldStillLoads() throws {
        let item = DownloadItem(url: URL(string: "https://example.com/a.zip")!, fileName: "a.zip", folder: folder)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as! [String: Any]
        #expect(json["unfinishedFolder"] == nil)
        json.removeValue(forKey: "unfinishedFolder")
        let back = try JSONDecoder().decode(DownloadItem.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(back.unfinishedFolder == nil)
        #expect(back.partialFile == folder.appendingPathComponent("a.zip.partial"))
    }
}
