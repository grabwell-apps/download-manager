import Foundation
import Testing
@testable import DownloadEngine

struct QuotaMeterTests {
    @Test func countsOnlyTheRecentPeriod() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000_000 * 60)
        var meter = QuotaMeter()
        meter.add(100, at: start)
        meter.add(50, at: start.addingTimeInterval(30))     // same minute
        meter.add(200, at: start.addingTimeInterval(1800))
        let quota = DownloadQuota(maxBytes: 300, hours: 1)
        #expect(meter.buckets.count == 2)
        #expect(meter.used(within: quota.window, at: start.addingTimeInterval(1900)) == 350)
        #expect(meter.used(within: quota.window, at: start.addingTimeInterval(3700)) == 200)
        // Over by 50: it frees up when the first minute (150) leaves the hour.
        #expect(meter.freesUp(quota, at: start.addingTimeInterval(1900)) == start.addingTimeInterval(3600 + 60))
        meter.prune(keeping: 3600, at: start.addingTimeInterval(3700))
        #expect(meter.buckets.count == 1)
    }
}

@MainActor
struct QuotaDownloadTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("quota-tests-" + UUID().uuidString)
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

    @Test func downloadsStopWhenTheAllowanceRunsOutAndCanBeAllowedOn() async throws {
        let body = testBytes(1_500_000, seed: 31)
        let server = try TestServer(.init(body: body, bytesPerSecond: 1_000_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 1
        center.quota = DownloadQuota(maxBytes: 300_000, hours: 1)
        var reached: [QuotaState] = []
        center.onQuotaReached = { reached.append($0) }
        let a = center.add(url: base.appendingPathComponent("a.bin"))
        try await wait("the allowance to stop the download") { if case .holding = center.quotaState { true } else { false } }
        let held = try #require(center.item(a))
        #expect(held.status == .queued)
        #expect(held.errorMessage?.contains("allowance") == true)
        #expect(held.receivedBytes < body.count)
        #expect(reached.count == 1)
        // A new download waits too.
        let b = center.add(url: base.appendingPathComponent("b.bin"))
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(center.item(b)?.status == .queued)
        #expect(center.activeCount == 0)

        center.keepDownloadingPastQuota()
        try await wait("both downloads to finish") { center.item(a)?.status == .completed && center.item(b)?.status == .completed }
        #expect(try Data(contentsOf: #require(center.item(a)).destination) == body, "resumed where it stopped")
        #expect(center.item(a)?.errorMessage == nil)
    }

    @Test func itCanAskFirstAndTurningTheLimitOffRestarts() async throws {
        let body = testBytes(1_000_000, seed: 32)
        let server = try TestServer(.init(body: body, bytesPerSecond: 800_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 1
        center.asksBeforeQuotaStop = true
        center.quota = DownloadQuota(maxBytes: 200_000, hours: 2)
        var reached: [QuotaState] = []
        center.onQuotaReached = { reached.append($0) }
        let a = center.add(url: base.appendingPathComponent("a.bin"))
        try await wait("the question") { center.quotaState == .asking }
        #expect(reached == [.asking])
        #expect(center.item(a)?.status == .downloading, "keeps going while asking")
        center.stopForQuota()
        #expect(center.item(a)?.status == .queued)
        center.quota = nil
        #expect(center.quotaState == .open)
        try await wait("the download to finish") { center.item(a)?.status == .completed }
    }
}
