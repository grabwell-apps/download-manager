import Foundation
import Testing
@testable import DownloadEngine

/// Real tools and a real site. Opt-in: set LIVE_MEDIA_TOOLS to a folder for the tools, and
/// LIVE_MEDIA_URL to a video page. Downloads into a temporary folder and deletes the result.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LIVE_MEDIA_TOOLS"] != nil))
struct LiveMediaTests {
    let env = ProcessInfo.processInfo.environment

    @Test func installsToolsAndDownloadsAVideo() async throws {
        let tools = MediaTools(folder: URL(fileURLWithPath: env["LIVE_MEDIA_TOOLS"]!))
        let changed = try await tools.installOrUpdate(force: false) { print("tools:", $0) }
        print("tools changed:", changed, "yt-dlp", tools.state.ytDLPVersion ?? "-", "deno", tools.state.denoVersion ?? "-")
        #expect(tools.isInstalled)
        guard let page = env["LIVE_MEDIA_URL"].flatMap(URL.init(string:)) else { return }

        let started = Date()
        let source = env["LIVE_MEDIA_SOURCE"].flatMap(MediaPlan.Source.init(rawValue:)) ?? .extractor
        let catalog = try await MediaResolver(tools: tools).catalog(source, page, headers: [:])
        print("extracted in \(Int(Date().timeIntervalSince(started))) s:", catalog.title ?? "-")
        for o in catalog.options.prefix(12) {
            print("  \(o.label) · \(o.detail) · \(o.estimatedBytes.map { "\($0 / 1_000_000) MB" } ?? "?") · \(o.isUsable ? "ok" : "needs ffmpeg")")
        }
        #expect(catalog.options.contains { $0.isUsable && !$0.audioOnly })

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-media-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.mediaTools = tools
        let height = env["LIVE_MEDIA_HEIGHT"].flatMap(Int.init)
        let choice = height.map { MediaChoice(trackIDs: [], height: $0, audioOnly: false, label: "\($0)p") } ?? .best
        let id = center.addMedia(MediaPlan(source: source, address: page, choice: choice))
        let deadline = Date().addingTimeInterval(900)
        var lastPhase = ""
        while Date() < deadline {
            guard let item = center.item(id) else { break }
            if item.status == .completed || item.status == .failed { break }
            let phase = item.media?.phase ?? ""
            if phase != lastPhase { print("phase:", phase); lastPhase = phase }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        guard item.status == .completed else { return }
        let size = (try FileManager.default.attributesOfItem(atPath: item.destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        print("downloaded \(item.fileName): \(size / 1_000_000) MB in \(Int(Date().timeIntervalSince(started))) s")
        #expect(size > 0)
        if ["mp4", "mov", "m4v"].contains(item.destination.pathExtension.lowercased()) {
            let counts = try await TestMedia.trackCounts(item.destination)
            print("video tracks \(counts.video), audio tracks \(counts.audio)")
            #expect(counts.video == 1 && counts.audio == 1)
        }
    }
}
