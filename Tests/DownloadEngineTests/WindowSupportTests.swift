import Foundation
import Testing
@testable import DownloadEngine

/// What the start window and a download's own window rely on: connection details, a per-download
/// speed limit, moving a download while it runs, and asking a link for its name and size.
@MainActor
@Suite(.serialized)
struct WindowSupportTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("download-window-tests-" + UUID().uuidString)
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

    @Test func validatorCanIgnoreDateChanges() {
        let weak = ServerInfo(etag: "W/\"x\"", lastModified: "Mon, 01 Jan 2024 00:00:00 GMT")
        #expect(weak.validator(ignoringDateChanges: false) == "Mon, 01 Jan 2024 00:00:00 GMT")
        #expect(weak.validator(ignoringDateChanges: true) == nil)
        let strong = ServerInfo(etag: "\"abc\"", lastModified: "Mon, 01 Jan 2024 00:00:00 GMT")
        #expect(strong.validator(ignoringDateChanges: true) == "\"abc\"")
    }

    @Test func connectionsAreReportedWhileRunning() async throws {
        let body = testBytes(4_000_000, seed: 4)
        let server = try TestServer(.init(body: body, bytesPerSecond: 500_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 4
        let id = center.add(url: base.appendingPathComponent("parts.bin"))
        _ = try await waitFor(center, id) { _ in (center.connectionDetails[id] ?? []).filter(\.isActive).count >= 2 }
        let running = center.connectionDetails[id] ?? []
        #expect(Set(running.map(\.number)).count == running.count, "connection numbers are unique")
        #expect(running.contains { $0.state == "Receiving data…" })
        #expect(running.contains { $0.start > 0 }, "a later connection starts inside the file")
        center.pause([id])
        center.remove([id], deleteFiles: false)
    }

    @Test func oneDownloadCanHaveItsOwnSpeedLimit() async throws {
        let body = testBytes(3_000_000, seed: 5)
        let server = try TestServer(.init(body: body))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 2
        let id = center.add(url: base.appendingPathComponent("limited.bin"), start: false)
        center.setSpeedLimit(id, bytesPerSecond: 200_000, keep: false)
        center.resume([id])
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let slow = try #require(center.item(id))
        #expect(slow.status == .downloading)
        #expect(slow.receivedBytes < 1_000_000, "limited to about 200 KB/s, got \(slow.receivedBytes) in 1.5 s")
        center.setSpeedLimit(id, bytesPerSecond: nil, keep: false)
        let item = try await waitFor(center, id) { $0.status == .completed || $0.status == .failed }
        #expect(item.status == .completed)
        #expect(try Data(contentsOf: item.destination) == body)
    }

    @Test func aRunningDownloadCanBeMovedAndRenamed() async throws {
        let body = testBytes(2_500_000, seed: 6)
        let server = try TestServer(.init(body: body, contentDisposition: "attachment; filename=first.bin", bytesPerSecond: 600_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 2
        let id = center.add(url: base.appendingPathComponent("x"))
        let before = try await waitFor(center, id) { $0.receivedBytes > 300_000 }
        #expect(before.fileName == "first.bin")
        let other = folder.appendingPathComponent("Moved", isDirectory: true)
        try center.relocate(id, fileName: "second.bin", folder: other)
        let moved = try #require(center.item(id))
        #expect(moved.status.isActive, "it goes on after moving")
        #expect(!FileManager.default.fileExists(atPath: before.partialFile.path))
        var config = server.config
        config.bytesPerSecond = nil
        server.config = config
        let item = try await waitFor(center, id) { $0.status == .completed || $0.status == .failed }
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(item.destination.path == other.appendingPathComponent("second.bin").path)
        #expect(try Data(contentsOf: item.destination) == body)
    }

    @Test func aFinishedFileCanBeMoved() async throws {
        let body = testBytes(200_000, seed: 8)
        let server = try TestServer(.init(body: body, contentDisposition: "attachment; filename=done.bin"))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.add(url: base.appendingPathComponent("y"))
        let done = try await waitFor(center, id) { $0.status == .completed }
        let other = folder.appendingPathComponent("Elsewhere", isDirectory: true)
        try center.relocate(id, folder: other)
        let item = try #require(center.item(id))
        #expect(!FileManager.default.fileExists(atPath: done.destination.path))
        #expect(try Data(contentsOf: item.destination) == body)
        #expect(item.status == .completed)
    }

    @Test func aNumberedNameCanTakeTheNameItWanted() async throws {
        try Data("older".utf8).write(to: folder.appendingPathComponent("taken.bin"))
        let server = try TestServer(.init(body: testBytes(2_000_000), contentDisposition: "attachment; filename=taken.bin",
                                          bytesPerSecond: 200_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.add(url: base.appendingPathComponent("z"))
        let numbered = try await waitFor(center, id) { !$0.fileName.isEmpty }
        #expect(numbered.fileName == "taken (2).bin")
        #expect(numbered.requestedName == "taken.bin")
        try center.relocate(id, fileName: "taken.bin", replacing: true)
        let item = try #require(center.item(id))
        #expect(item.fileName == "taken.bin")
        #expect(item.replacesExisting == true)
        // Stop before it finishes, so the test doesn't move a file to the Trash.
        center.remove([id], deleteFiles: false)
        #expect(try String(contentsOf: folder.appendingPathComponent("taken.bin"), encoding: .utf8) == "older")
    }

    @Test func aNewAddressKeepsWhatWasDownloaded() async throws {
        let body = testBytes(2_000_000, seed: 11)
        let server = try TestServer(.init(body: body, bytesPerSecond: 400_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 2
        let id = center.add(url: base.appendingPathComponent("old-link/file.bin"))
        _ = try await waitFor(center, id) { $0.receivedBytes > 400_000 }
        let fresh = base.appendingPathComponent("new-link/file.bin")
        center.changeAddress(id, to: fresh, referrer: "https://example.com/page")
        #expect(center.item(id)?.url == fresh)
        #expect(center.item(id)?.referrer == "https://example.com/page")
        let before = server.requests.count
        var config = server.config
        config.bytesPerSecond = nil
        server.config = config
        let item = try await waitFor(center, id) { $0.status == .completed || $0.status == .failed }
        #expect(item.status == .completed)
        #expect(try Data(contentsOf: item.destination) == body)
        let after = server.requests.dropFirst(before)
        #expect(after.allSatisfy { $0.path.hasPrefix("/new-link") })
        #expect(after.contains { ($0.range ?? "").hasPrefix("bytes=") && $0.range != "bytes=0-" }, "resumed, not restarted")
    }

    @Test func existingFindsTheSameAddress() {
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let url = URL(string: "http://127.0.0.1:9/file.zip")!
        #expect(center.existing(url: url) == nil)
        let id = center.add(url: url, start: false)
        #expect(center.existing(url: url)?.id == id)
        center.edit(id) { $0.note = "from the start window"; $0.whenDone = .openFile }
        #expect(center.item(id)?.note == "from the start window")
        #expect(center.item(id)?.whenDone == .openFile)
    }

    @Test func fileSignaturesTellWhatAFileIs() {
        func ext(_ bytes: [UInt8]) -> String? { FileSignature.fileExtension(for: bytes + [UInt8](repeating: 0, count: 40)) }
        #expect(ext(Array("%PDF-1.7".utf8)) == "pdf")
        #expect(ext([0x50, 0x4B, 0x03, 0x04]) == "zip")
        var epub: [UInt8] = [0x50, 0x4B, 0x03, 0x04] + [UInt8](repeating: 0, count: 26)
        epub += Array("mimetypeapplication/epub+zip".utf8)
        #expect(FileSignature.fileExtension(for: epub) == "epub")
        #expect(ext([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) == "png")
        #expect(ext([0, 0, 0, 0x20] + Array("ftypisom".utf8)) == "mp4")
        #expect(ext([0, 0, 0, 0x14] + Array("ftypqt  ".utf8)) == "mov")
        #expect(ext([0x1A, 0x45, 0xDF, 0xA3, 0x42, 0x82, 0x84] + Array("webm".utf8)) == "webm")
        #expect(ext(Array("ID3".utf8)) == "mp3")
        #expect(ext(Array("RIFF\0\0\0\0WAVE".utf8)) == "wav")
        #expect(ext(Array("RIFF\0\0\0\0????".utf8)) == nil, "an unknown RIFF type is left alone")
        #expect(ext(Array("<!doctype html>".utf8)) == nil)
        #expect(FileSignature.fileExtension(for: []) == nil)
    }

    @Test func aVagueTypeAndANameWithoutExtensionAreSettledByTheFirstBytes() {
        let zip: [UInt8] = [0x50, 0x4B, 0x03, 0x04] + [UInt8](repeating: 0, count: 60)
        let url = URL(string: "https://example.com/get")!
        #expect(FileNaming.choose(suggested: nil, url: url, mimeType: "application/octet-stream", firstBytes: zip) == "get.zip")
        #expect(FileNaming.choose(suggested: "download.php", url: url, mimeType: nil, firstBytes: zip) == "download.zip")
        #expect(FileNaming.choose(suggested: "report.pdf", url: url, mimeType: "application/octet-stream", firstBytes: zip) == "report.pdf",
                "a real extension is kept")
        #expect(FileNaming.choose(suggested: nil, url: url, mimeType: "application/pdf", firstBytes: zip) == "get.pdf",
                "a clear server type wins")
        #expect(FileNaming.choose(suggested: nil, url: url, mimeType: nil, firstBytes: Array("hello".utf8)) == "get",
                "unknown bytes change nothing")
    }

    @Test func theLinkProbeLooksAtTheFirstBytesWhenTheServerIsVague() async throws {
        var body = Data([0x50, 0x4B, 0x03, 0x04])
        body.append(testBytes(5_000))
        let server = try TestServer(.init(body: body))
        let base = try await server.start()
        defer { server.stop() }
        let info = try await LinkProbe.probe(base.appendingPathComponent("files/download.php"))
        #expect(info.fileName == "download.zip")
        #expect(info.size == 5_004)
        #expect(info.resumable)
    }

    @Test func linkProbeReadsNameSizeAndResume() async throws {
        let server = try TestServer(.init(body: testBytes(123_456), contentDisposition: "attachment; filename=\"report.pdf\"",
                                          contentType: "application/pdf"))
        let base = try await server.start()
        defer { server.stop() }
        let info = try await LinkProbe.probe(base.appendingPathComponent("get"))
        #expect(info.fileName == "report.pdf")
        #expect(info.size == 123_456)
        #expect(info.resumable)

        let plain = try TestServer(.init(body: testBytes(5_000), supportsRanges: false, contentType: "application/zip"))
        let plainBase = try await plain.start()
        defer { plain.stop() }
        let other = try await LinkProbe.probe(plainBase.appendingPathComponent("archive"))
        #expect(other.fileName == "archive.zip")
        #expect(other.size == 5_000)
        #expect(!other.resumable)

        await #expect(throws: (any Error).self) { try await LinkProbe.probe(base.appendingPathComponent("missing")) }
    }
}

@MainActor
struct ExpiredLinkTests {
    @Test func aFreshLinkForTheSameFileIsRecognised() {
        let center = DownloadCenter(stateURL: nil, defaultFolder: FileManager.default.temporaryDirectory)
        let old = center.add(url: URL(string: "https://cdn1.example.com/t/abc123/movie.mkv")!, fileName: "movie.mkv", start: false)
        center.update(old) {
            $0.server = ServerInfo(totalBytes: 5_000_000, acceptsRanges: true)
            $0.segments = [Segment(start: 0, end: 4_999_999, received: 2_000_000)]
            $0.status = .failed
            $0.errorMessage = "The server answered HTTP 403 (forbidden)."
        }
        let fresh = URL(string: "https://cdn2.example.com/t/zzz999/movie.mkv")!
        #expect(center.expiredMatch(url: fresh, fileName: "movie.mkv", size: 5_000_000)?.id == old)
        #expect(center.expiredMatch(url: fresh, fileName: nil, size: nil)?.id == old, "name from the address; failed and partly done")
        #expect(center.expiredMatch(url: fresh, fileName: "movie.mkv", size: 4_000_000) == nil, "different size: another file")
        #expect(center.expiredMatch(url: fresh, fileName: "other.mkv", size: 5_000_000) == nil)
        center.update(old) { $0.status = .completed }
        #expect(center.expiredMatch(url: fresh, fileName: "movie.mkv", size: 5_000_000) == nil, "finished downloads aren't replaced")
    }

    @Test func aNewAddressCarriesTheBrowsersFreshHeaders() {
        let center = DownloadCenter(stateURL: nil, defaultFolder: FileManager.default.temporaryDirectory)
        let id = center.add(url: URL(string: "https://a.example.com/f.zip")!, headers: ["Cookie": "old=1"], start: false)
        center.changeAddress(id, to: URL(string: "https://b.example.com/f.zip")!, referrer: "https://b.example.com/",
                             headers: ["Cookie": "new=2"])
        #expect(center.item(id)?.headers["Cookie"] == "new=2")
        #expect(center.item(id)?.url.host == "b.example.com")
    }
}
