import Foundation
import Testing
@testable import DownloadEngine

/// yt-dlp stand-in that answers per page: a playlist listing, or one small video per page.
final class PlaylistTools: MediaToolProvider, @unchecked Sendable {
    let listing: Data
    let video: (URL) -> Data
    private let lock = NSLock()
    private(set) var listings = 0

    init(listing: Data, video: @escaping (URL) -> Data) {
        self.listing = listing
        self.video = video
    }

    var ffmpegURL: URL? { nil }
    var canExtract: Bool { true }
    func extract(_ page: URL, headers: [String: String]) async throws -> Data { video(page) }
    func listPlaylist(_ page: URL, headers: [String: String]) async throws -> Data {
        lock.withLock { listings += 1 }
        return listing
    }
    func updateAfterFailure() async -> Bool { false }
}

private let flatPlaylist = Data("""
{"_type":"playlist","id":"PL123","title":"My Drama: Season 1","entries":[
 {"_type":"url","ie_key":"Youtube","id":"aaaaaaaaaa1","url":"https://www.youtube.com/watch?v=aaaaaaaaaa1","title":"Episode 1","duration":2700},
 {"_type":"url","ie_key":"Youtube","id":"bbbbbbbbbb2","title":"Episode 2"},
 {"_type":"url","ie_key":"Youtube","id":"ccccccccccc","url":"https://www.youtube.com/watch?v=ccccccccccc","title":"[Private video]"},
 {"_type":"url","ie_key":"Youtube","id":"aaaaaaaaaa1","url":"https://www.youtube.com/watch?v=aaaaaaaaaa1","title":"Episode 1"},
 {"_type":"url","ie_key":"Youtube","id":"ddddddddddd","url":"https://www.youtube.com/watch?v=ddddddddddd","title":"Members","availability":"subscriber_only"},
 {"_type":"playlist","id":"PLtab","url":"https://www.youtube.com/playlist?list=PLtab","title":"Shorts"},
 {"_type":"url","ie_key":"Youtube","id":"eeeeeeeeee3","url":"https://www.youtube.com/watch?v=eeeeeeeeee3","title":"Episode 3: The End / Finale"}
]}
""".utf8)

@Suite struct PlaylistParsingTests {
    @Test func flatPlaylistBecomesEntries() throws {
        let listing = try ExtractorOutput.playlist(flatPlaylist)
        #expect(listing.title == "My Drama: Season 1")
        #expect(listing.entries.map(\.title) == ["Episode 1", "Episode 2", "Episode 3: The End / Finale"])
        #expect(listing.entries.map(\.index) == [1, 2, 3])
        // An entry with only an id gets YouTube's address; private and members-only videos are counted, not listed.
        #expect(listing.entries[1].url.absoluteString == "https://www.youtube.com/watch?v=bbbbbbbbbb2")
        #expect(listing.unavailable == 2)
        #expect(listing.entries[0].duration == 2700)
    }

    @Test func emptyOrNonPlaylistAnswersAreExplained() {
        #expect(throws: MediaError.notMedia("This page isn't a playlist.")) {
            try ExtractorOutput.playlist(Data(#"{"_type":"video","id":"x","formats":[]}"#.utf8))
        }
        #expect(throws: MediaError.notMedia("None of the playlist's videos can be downloaded (private or removed).")) {
            try ExtractorOutput.playlist(Data(#"{"_type":"playlist","entries":[{"title":"[Deleted video]","id":"zzzzzzzzzzz","ie_key":"Youtube"}]}"#.utf8))
        }
    }

    @Test func aPlaylistPageAsOneVideoSaysItIsAPlaylist() {
        let json = Data(#"{"_type":"playlist","title":"x","entries":[{"_type":"url","url":"https://www.youtube.com/watch?v=aaaaaaaaaa1"}]}"#.utf8)
        #expect(throws: MediaError.playlist) { try ExtractorOutput.catalog(json, canUseFFmpeg: false) }
    }

    @Test func playlistAddressesAreRecognised() {
        let watch = URL(string: "https://www.youtube.com/watch?v=aaaaaaaaaa1&list=PL123&index=2")!
        let page = URL(string: "https://www.youtube.com/playlist?list=PL123")!
        let single = URL(string: "https://www.youtube.com/watch?v=aaaaaaaaaa1")!
        #expect(PlaylistLink.hasPlaylist(watch) && !PlaylistLink.isPlaylistPage(watch))
        #expect(PlaylistLink.hasPlaylist(page) && PlaylistLink.isPlaylistPage(page))
        #expect(!PlaylistLink.hasPlaylist(single))
        #expect(!PlaylistLink.hasPlaylist(URL(string: "https://example.com/watch?list=PL123")!))
        #expect(PlaylistLink.playlistPage(watch) == page)
        #expect(PlaylistLink.hasPlaylist(URL(string: "https://youtu.be/aaaaaaaaaa1?list=PL123")!))
        #expect(!PlaylistLink.isPlaylistPage(URL(string: "https://youtu.be/aaaaaaaaaa1?list=PL123")!))
    }

    @Test func namesKeepThePlaylistOrder() {
        #expect(PlaylistLink.numberedName("Episode 3: The End / Finale", index: 3, count: 12) == "03 - Episode 3- The End - Finale")
        #expect(PlaylistLink.numberedName("A", index: 7, count: 150) == "007 - A")
        #expect(PlaylistLink.numberedName(nil, index: 4, count: 9) == "04")
    }
}

@MainActor
@Suite struct PlaylistDownloadTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("playlist-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func videoJSON(_ base: URL, _ n: Int) -> Data {
        Data("""
        {"id":"v\(n)","title":"Episode \(n)","_type":"video","live_status":"not_live","formats":[
         {"format_id":"18","ext":"mp4","protocol":"https","url":"\(base.absoluteString)/v\(n).mp4","vcodec":"avc1.42001E","acodec":"mp4a.40.2",
          "width":640,"height":360,"tbr":500}]}
        """.utf8)
    }

    @Test func aPlaylistRunsItsOwnNumberOfVideosAtATime() async throws {
        let count = 6
        let bodies = (1...count).map { n in Data((0..<120_000).map { UInt8(($0 * 7 + n) & 0xFF) }) }
        var routes: [String: Data] = ["/other.bin": Data(repeating: 1, count: 120_000)]
        for n in 1...count { routes["/v\(n).mp4"] = bodies[n - 1] }
        let server = try TestServer(.init(body: Data(), bytesPerSecond: 150_000, routes: routes))
        let base = try await server.start()
        defer { server.stop() }

        let entries = (1...count).map { PlaylistEntry(url: URL(string: "https://www.youtube.com/watch?v=video\($0)xx")!, title: "Episode \($0)", index: $0) }
        let tools = PlaylistTools(listing: Data()) { page in
            let n = Int(page.absoluteString.dropFirst("https://www.youtube.com/watch?v=video".count).prefix(1)) ?? 1
            return self.videoJSON(base, n)
        }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.mediaTools = tools
        center.defaultConnections = 1
        let playlistFolder = folder.appendingPathComponent("My Drama", isDirectory: true)
        let groupID = center.addPlaylist(title: "My Drama", address: URL(string: "https://www.youtube.com/playlist?list=PL1")!,
                                         entries: entries, choice: .best, folder: playlistFolder, maxSimultaneous: 2)
        // An ordinary download alongside: the playlist doesn't use up the main queue's slots, nor the other way round.
        let other = center.add(url: base.appendingPathComponent("other.bin"))

        #expect(center.items(inGroup: groupID).count == count)
        #expect(center.expand([groupID, other]).count == count + 1)
        var most = 0
        var otherRanAlongside = false
        let deadline = Date().addingTimeInterval(40)
        while Date() < deadline, !center.summary(ofGroup: groupID).isDone {
            let running = center.items(inGroup: groupID).filter { $0.status == .downloading }.count
            most = max(most, running)
            if running > 0, center.item(other)?.status == .downloading { otherRanAlongside = true }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let summary = center.summary(ofGroup: groupID)
        #expect(summary.completed == count, "\(center.items(inGroup: groupID).map { "\($0.status) \($0.errorMessage ?? "")" })")
        #expect(most == 2)
        #expect(otherRanAlongside)
        #expect(summary.status == .completed && summary.progress == 1)
        // Files are numbered in playlist order, in the playlist's folder.
        let names = try FileManager.default.contentsOfDirectory(atPath: playlistFolder.path).filter { !$0.hasPrefix(".") }.sorted()
        #expect(names == (1...count).map { "0\($0) - Episode \($0).mp4" })
        #expect(try Data(contentsOf: playlistFolder.appendingPathComponent("03 - Episode 3.mp4")) == bodies[2])
    }

    @Test func pausingAndRemovingAPlaylistActsOnItsVideos() async throws {
        let stateURL = folder.appendingPathComponent("state.json")
        let entries = (1...3).map { PlaylistEntry(url: URL(string: "https://example.com/v\($0)")!, title: "V\($0)", index: $0) }
        let center = DownloadCenter(stateURL: stateURL, defaultFolder: folder)
        let groupID = center.addPlaylist(title: "Course", address: URL(string: "https://example.com/list")!, entries: entries,
                                         choice: .best, folder: folder, maxSimultaneous: 4, start: false)
        #expect(center.summary(ofGroup: groupID).status == .paused)
        center.setMaxSimultaneous(40, groupID: groupID)
        #expect(center.group(groupID)?.maxSimultaneous == DownloadGroup.simultaneousRange.upperBound)
        center.setMaxSimultaneous(3, groupID: groupID)

        // Saved and loaded again: the playlist and its setting come back.
        center.saveNow()
        let reloaded = DownloadCenter(stateURL: stateURL, defaultFolder: folder)
        #expect(reloaded.group(groupID)?.title == "Course")
        #expect(reloaded.group(groupID)?.maxSimultaneous == 3)
        #expect(reloaded.items(inGroup: groupID).count == 3)

        // Starting the main queue leaves the playlist alone.
        center.startQueue(DownloadQueue.mainID)
        #expect(center.summary(ofGroup: groupID).paused == 3)

        // Removing its videos removes the playlist with the last one.
        let ids = center.items(inGroup: groupID).map(\.id)
        center.remove(ids.prefix(2), deleteFiles: false)
        #expect(center.group(groupID) != nil)
        center.remove(center.expand([groupID]), deleteFiles: false)
        #expect(center.group(groupID) == nil && center.items.isEmpty)
    }
}
