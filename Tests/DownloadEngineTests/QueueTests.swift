import Foundation
import Testing
@testable import DownloadEngine

struct QueueScheduleTests {
    var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/London")!
        return c
    }()

    func date(_ s: String) -> Date {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: s)!
    }

    @Test func dailyStartOnChosenDaysOnly() {
        // 2026-12-14 is a Monday (weekday 2); Tuesday is 3.
        let schedule = QueueSchedule(startAt: .init(hour: 23, minute: 0), days: [2])
        #expect(schedule.change(from: date("2026-12-14 22:59"), to: date("2026-12-14 23:00"), calendar: calendar) == .start)
        #expect(schedule.change(from: date("2026-12-15 22:59"), to: date("2026-12-15 23:01"), calendar: calendar) == nil)
        #expect(schedule.change(from: date("2026-12-14 23:00"), to: date("2026-12-14 23:05"), calendar: calendar) == nil, "fires once")
        #expect(schedule.nextStart(after: date("2026-12-15 08:00"), calendar: calendar) == date("2026-12-21 23:00"))
    }

    @Test func stopAfterMidnightEndsTheNightsRun() {
        let schedule = QueueSchedule(startAt: .init(hour: 23, minute: 0), stopAt: .init(hour: 6, minute: 30), days: [2])
        // Monday 23:00 start, Tuesday 06:30 stop.
        #expect(schedule.change(from: date("2026-12-15 06:00"), to: date("2026-12-15 06:31"), calendar: calendar) == .stop)
        // Monday 06:30 belongs to Sunday's run, which isn't scheduled.
        #expect(schedule.change(from: date("2026-12-14 06:00"), to: date("2026-12-14 06:31"), calendar: calendar) == nil)
    }

    @Test func catchesUpAfterSleepWithTheLaterChange() {
        let schedule = QueueSchedule(startAt: .init(hour: 1, minute: 0), stopAt: .init(hour: 7, minute: 0), days: Set(1...7))
        // Asleep from 00:30 to 03:00: the start was missed, the stop hasn't come: start now.
        #expect(schedule.change(from: date("2026-12-14 00:30"), to: date("2026-12-14 03:00"), calendar: calendar) == .start)
        // Asleep until 08:00: both passed, the stop was later: stay stopped.
        #expect(schedule.change(from: date("2026-12-14 00:30"), to: date("2026-12-14 08:00"), calendar: calendar) == .stop)
    }

    @Test func repeatsUntilTheStopTime() {
        var schedule = QueueSchedule(startAt: .init(hour: 22, minute: 0), stopAt: .init(hour: 1, minute: 0), days: [2])
        schedule.repeatMinutes = 90
        // Monday 22:00, then 23:30, then 01:00 is the stop (no start then).
        #expect(schedule.change(from: date("2026-12-14 23:20"), to: date("2026-12-14 23:31"), calendar: calendar) == .start)
        #expect(schedule.change(from: date("2026-12-14 23:31"), to: date("2026-12-15 00:50"), calendar: calendar) == nil)
        #expect(schedule.change(from: date("2026-12-15 00:50"), to: date("2026-12-15 01:05"), calendar: calendar) == .stop)
        #expect(schedule.nextStart(after: date("2026-12-14 22:10"), calendar: calendar) == date("2026-12-14 23:30"))
        #expect(schedule.nextStart(after: date("2026-12-14 23:40"), calendar: calendar) == date("2026-12-21 22:00"))
        // Without a stop time it repeats for a day; Tuesday isn't scheduled, so it ends Tuesday 22:00.
        schedule.stopAt = nil
        schedule.repeatMinutes = 360
        #expect(schedule.change(from: date("2026-12-15 15:55"), to: date("2026-12-15 16:01"), calendar: calendar) == .start)
        #expect(schedule.nextStart(after: date("2026-12-15 16:01"), calendar: calendar) == date("2026-12-21 22:00"))
    }

    @Test func onceOnADay() {
        let schedule = QueueSchedule(startAt: .init(hour: 2, minute: 15), onceOn: date("2026-12-20 00:00"))
        #expect(schedule.change(from: date("2026-12-19 02:00"), to: date("2026-12-19 03:00"), calendar: calendar) == nil)
        #expect(schedule.change(from: date("2026-12-20 02:00"), to: date("2026-12-20 03:00"), calendar: calendar) == .start)
        #expect(schedule.nextStart(after: date("2026-12-21 00:00"), calendar: calendar) == nil)
    }

    @Test func oldSavedQueuesStillLoad() throws {
        let json = #"{"items":[],"queues":[{"id":"main","name":"Main","maxSimultaneous":2}]}"#
        let state = try JSONDecoder().decode(SavedState.self, from: Data(json.utf8))
        #expect(state.queues.first?.maxSimultaneous == 2)
        #expect(state.queues.first?.isRunning == nil)
    }
}

@MainActor
@Suite(.serialized)
struct QueueTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("queue-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func waitUntil(timeout: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out")
    }

    @Test func aStartedQueueRunsItsDownloadsInOrderAndStops() async throws {
        let server = try TestServer(.init(body: testBytes(400_000), bytesPerSecond: 2_000_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let night = center.addQueue(name: "Night", maxSimultaneous: 1)
        var finished: [String] = []
        center.onQueueFinished = { finished.append($0.name) }
        let a = center.add(url: base.appendingPathComponent("a.bin"), queueID: night, start: false)
        let b = center.add(url: base.appendingPathComponent("b.bin"), queueID: night, start: false)
        let c = center.add(url: base.appendingPathComponent("c.bin"), queueID: night, start: false)
        center.moveInQueue([c], by: -2)
        #expect(center.items(inQueue: night).map(\.id) == [c, a, b])
        center.startQueue(night)
        #expect(center.queue(night)?.isRunning == true)
        #expect(center.item(c)?.status == .downloading)
        #expect(center.item(a)?.status == .queued, "one at a time")
        try await waitUntil { finished == ["Night"] }
        #expect([a, b, c].allSatisfy { center.item($0)?.status == .completed })
        #expect(center.queue(night)?.isRunning == nil)
        #expect(server.requests.map(\.path).first == "/c.bin")
    }

    @Test func stoppingAQueuePausesIt() async throws {
        let server = try TestServer(.init(body: testBytes(3_000_000), bytesPerSecond: 300_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let q = center.addQueue(name: "Q", maxSimultaneous: 2)
        let a = center.add(url: base.appendingPathComponent("a.bin"), queueID: q, start: false)
        center.startQueue(q)
        try await waitUntil { (center.item(a)?.receivedBytes ?? 0) > 100_000 }
        center.stopQueue(q)
        #expect(center.item(a)?.status == .paused)
        #expect(center.queue(q)?.isRunning == nil)
        center.remove([a], deleteFiles: false)
    }

    @Test func aQueueRetriesFailedDownloads() async throws {
        let server = try TestServer(.init(body: testBytes(1000)))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.queueRetryDelay = 0.2
        let q = center.addQueue(name: "Retry")
        center.updateQueue(q) { $0.retries = 2 }
        var failures = 0
        center.onFinished = { if $0.status == .failed { failures += 1 } }
        var done = false
        center.onQueueFinished = { _ in done = true }
        let id = center.add(url: base.appendingPathComponent("missing/file.bin"), queueID: q, start: false)
        center.startQueue(q)
        try await waitUntil { done }
        #expect(server.requests.filter { $0.path.hasPrefix("/missing") }.count == 3, "first try and two retries")
        #expect(failures == 1, "reported once, after the last try")
        #expect(center.item(id)?.status == .failed)
    }

    @Test func withoutALimitAQueueKeepsTryingAFailedDownload() async throws {
        let server = try TestServer(.init(body: testBytes(1000)))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        #expect(center.queueRetryDelay == 30, "the original waits 30 seconds")
        center.queueRetryDelay = 0.1
        let q = center.addQueue(name: "Endless")
        #expect(center.queue(q)?.retries == nil, "no limit by default, like the original")
        var finished = false
        center.onQueueFinished = { _ in finished = true }
        var reported = 0
        center.onFinished = { _ in reported += 1 }
        let id = center.add(url: base.appendingPathComponent("missing/file.bin"), queueID: q, start: false)
        center.startQueue(q)
        try await waitUntil { server.requests.filter { $0.path.hasPrefix("/missing") }.count >= 5 }
        #expect(!finished, "the queue doesn't finish while a download is still being tried")
        #expect(center.queue(q)?.isRunning == true)
        #expect(reported == 0, "no failure is reported while it is still being tried")
        center.stopQueue(q)
        #expect(center.queue(q)?.isRunning == nil)
        let afterStop = server.requests.count
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(server.requests.count == afterStop, "stopping the queue stops the retries")
        #expect(center.item(id)?.status != .downloading)
    }

    @Test func aFailedDownloadGoesToTheEndOfTheQueue() async throws {
        let server = try TestServer(.init(body: testBytes(1000)))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.queueRetryDelay = 0.3
        let q = center.addQueue(name: "Order")
        center.setMaxSimultaneous(1, queueID: q)
        center.updateQueue(q) { $0.retries = 1 }
        var done = false
        center.onQueueFinished = { _ in done = true }
        let bad = center.add(url: base.appendingPathComponent("missing/first.bin"), queueID: q, start: false)
        let good = center.add(url: base.appendingPathComponent("second.bin"), queueID: q, start: false)
        center.startQueue(q)
        try await waitUntil { center.item(good)?.status == .completed }
        #expect(center.items(inQueue: q).map(\.id) == [good, bad], "the failed download moved behind the next one")
        try await waitUntil { done }
        #expect(center.item(bad)?.status == .failed, "after its one retry")
        #expect(server.requests.filter { $0.path.hasPrefix("/missing") }.count == 2)
    }

    @Test func aDownloadOutsideEveryQueueWaitsUntilResumed() async throws {
        let server = try TestServer(.init(body: testBytes(1000)))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.setMaxSimultaneous(1)
        let busy = center.add(url: base.appendingPathComponent("busy.bin"), start: false)
        let alone = center.add(url: base.appendingPathComponent("alone.bin"), start: false)
        center.moveToQueue([alone], queueID: DownloadQueue.noneID)
        #expect(center.item(alone)?.queueID == DownloadQueue.noneID)
        center.startQueue(DownloadQueue.mainID)
        #expect(center.item(alone)?.status == .paused, "starting a queue leaves it alone")
        try await waitUntil { center.item(busy)?.status == .completed }
        center.resume([alone])
        try await waitUntil { center.item(alone)?.status == .completed }
        #expect(server.requests.contains { $0.path == "/alone.bin" })
    }

    @Test func movingBetweenQueuesAndDeletingAQueue() {
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let q = center.addQueue(name: "Later")
        let id = center.add(url: URL(string: "http://127.0.0.1:9/x.zip")!, start: false)
        center.moveToQueue([id], queueID: q)
        #expect(center.item(id)?.queueID == q)
        center.updateQueue(q) { $0.name = "Tonight"; $0.maxSimultaneous = 0 }
        #expect(center.queue(q)?.name == "Tonight")
        #expect(center.queue(q)?.maxSimultaneous == 1)
        center.removeQueue(q)
        #expect(center.item(id)?.queueID == DownloadQueue.mainID)
        center.removeQueue(DownloadQueue.mainID)
        #expect(center.queue(DownloadQueue.mainID) != nil)
    }
}

@MainActor
struct ImportExportTests {
    @Test func linksAreFoundInText() {
        let text = """
        Part 1: https://example.com/a.zip
        part2 -> http://example.com/b.zip, and again https://example.com/a.zip
        ftp://example.com/c.zip mailto:x@y.z
        """
        #expect(LinkText.urls(in: text).map(\.absoluteString)
                    == ["https://example.com/a.zip", "http://example.com/b.zip", "ftp://example.com/c.zip"])
    }

    @Test func aListSurvivesExportAndImport() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("export-" + UUID().uuidString)
        let source = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let night = source.addQueue(name: "Night")
        source.add(url: URL(string: "https://example.com/one.iso")!, fileName: "one.iso", referrer: "https://example.com/",
                   headers: ["Cookie": "secret=1"], note: "first", queueID: night, start: false)
        let done = source.add(url: URL(string: "https://example.com/two.iso")!, start: false)
        source.update(done) { $0.status = .completed }
        let data = try JSONEncoder().encode(ExportedList(items: source.items, queues: source.queues))
        #expect(!String(decoding: data, as: UTF8.self).contains("secret"), "cookies are never exported")

        let target = DownloadCenter(stateURL: nil, defaultFolder: folder)
        target.addQueue(name: "Night")
        let added = target.importList(try JSONDecoder().decode(ExportedList.self, from: data))
        #expect(added == 1, "finished downloads are skipped")
        let item = try #require(target.items.first)
        #expect(item.fileName == "one.iso")
        #expect(item.note == "first")
        #expect(target.queue(item.queueID)?.name == "Night")
        #expect(item.status == .paused)
        #expect(target.importList(try JSONDecoder().decode(ExportedList.self, from: data)) == 0, "no second copy")
        #expect(ExportedList.text(source.items) == "https://example.com/one.iso\nhttps://example.com/two.iso\n")
    }
}

@MainActor
struct LeftoverAndDateTests {
    @Test func onlyPartsNobodyOwnsAreLeftovers() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("leftovers-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.add(url: URL(string: "https://example.com/kept.iso")!, fileName: "kept.iso", start: false)
        let kept = try #require(center.item(id))
        try Data(count: 10).write(to: kept.partialFile)
        try Data(count: 100).write(to: folder.appendingPathComponent("orphan.iso" + DownloadItem.partialSuffix))
        let parts = folder.appendingPathComponent(".\(UUID().uuidString).parts")
        try FileManager.default.createDirectory(at: parts, withIntermediateDirectories: true)
        try Data(count: 50).write(to: parts.appendingPathComponent("p1"))
        try Data(count: 5).write(to: folder.appendingPathComponent("finished.iso"))
        let found = LeftoverParts.find(in: [folder, folder], keeping: center.items)
        #expect(Set(found.files.map(\.lastPathComponent)) == ["orphan.iso.partial", parts.lastPathComponent])
        #expect(found.bytes == 150)
    }

    @Test func removingEverythingFindsEveryUnfinishedPartButNoFinishedFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("all-parts-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let unfinished = try #require(center.item(center.add(url: URL(string: "https://example.com/a.iso")!, fileName: "a.iso", start: false)))
        try Data(count: 10).write(to: unfinished.partialFile)
        let parts = folder.appendingPathComponent(".\(unfinished.id.uuidString).parts")
        try FileManager.default.createDirectory(at: parts, withIntermediateDirectories: true)
        try Data(count: 20).write(to: parts.appendingPathComponent("p1"))
        let finishedID = center.add(url: URL(string: "https://example.com/b.iso")!, fileName: "b.iso", start: false)
        center.update(finishedID) { $0.status = .completed }
        try Data(count: 5).write(to: folder.appendingPathComponent("b.iso"))
        try Data(count: 100).write(to: folder.appendingPathComponent("orphan.zip" + DownloadItem.partialSuffix))
        try Data(count: 7).write(to: folder.appendingPathComponent("notes.txt"))
        let found = LeftoverParts.all(in: [folder], items: center.items)
        #expect(Set(found.files.map(\.lastPathComponent)) == ["a.iso.partial", parts.lastPathComponent, "orphan.zip.partial"])
        #expect(found.bytes == 130)
    }

    @Test func httpDatesParse() {
        let date = DownloadTask.httpDate("Sun, 06 Nov 1994 08:49:37 GMT")
        #expect(date?.timeIntervalSince1970 == 784_111_777)
        #expect(DownloadTask.httpDate("not a date") == nil)
    }
}

struct ScanCommandTests {
    @Test func argumentsAreSplitLikeAShell() {
        #expect(ScanCommand.arguments("", file: "/a b/c.zip") == ["/a b/c.zip"])
        #expect(ScanCommand.arguments("--scan -q", file: "/x.zip") == ["--scan", "-q", "/x.zip"])
        #expect(ScanCommand.arguments("--file=\"%f\" --log '/tmp/my log'", file: "/a b.zip") == ["--file=/a b.zip", "--log", "/tmp/my log"])
        #expect(ScanCommand.arguments("\"\" %f", file: "/x") == ["", "/x"])
    }
}

struct PlaylistFileTests {
    @Test func listsFilesButNotStreams() {
        let base = URL(string: "https://music.example/lists/mix.m3u")!
        let m3u = """
        #EXTM3U
        #EXTINF:123,Artist - One
        https://cdn.example/one.mp3
        #EXTINF:200,Two
        ../songs/two track.mp3
        https://cdn.example/one.mp3
        """
        #expect(PlaylistFile.links(in: m3u, base: base).map(\.absoluteString)
                    == ["https://cdn.example/one.mp3", "https://music.example/songs/two%20track.mp3"])
        let pls = "[playlist]\nFile1=http://radio.example/a.ogg\nTitle1=A\nNumberOfEntries=1\nVersion=2"
        #expect(PlaylistFile.links(in: pls, base: nil).map(\.absoluteString) == ["http://radio.example/a.ogg"])
        let hls = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nseg0.ts"
        #expect(PlaylistFile.links(in: hls, base: base).isEmpty)
    }
}

@Suite struct DroppedLinkTests {
    @Test func readsLinkFilesAndWebAddresses() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let webloc = folder.appendingPathComponent("Report.webloc")
        try PropertyListSerialization.data(fromPropertyList: ["URL": "https://example.com/report.pdf"], format: .binary, options: 0)
            .write(to: webloc)
        let shortcut = folder.appendingPathComponent("Disc.url")
        try Data("[InternetShortcut]\r\nURL=ftp://files.example.org/disc.iso\r\nIconIndex=0\r\n".utf8).write(to: shortcut)
        let other = folder.appendingPathComponent("notes.txt")
        try Data("https://example.com/x.zip".utf8).write(to: other)

        #expect(DroppedLink.links(from: webloc).map(\.absoluteString) == ["https://example.com/report.pdf"])
        #expect(DroppedLink.links(from: shortcut).map(\.absoluteString) == ["ftp://files.example.org/disc.iso"])
        #expect(DroppedLink.links(from: other).isEmpty) // an ordinary file isn't a link
        #expect(DroppedLink.links(from: URL(string: "https://example.com/a.dmg")!).count == 1)
        #expect(DroppedLink.links(from: URL(string: "mailto:someone@example.com")!).isEmpty)
    }
}
