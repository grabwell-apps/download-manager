import Foundation
import Testing
@testable import DownloadEngine

/// The app ships yt-dlp and Deno; updates go next to them, and the newer copy is the one used.
struct BundledToolsTests {
    @Test func versionsCompareByTheirNumbers() {
        #expect(MediaTools.compareVersions("2026.12.12", "2026.12.13") == .orderedAscending)
        #expect(MediaTools.compareVersions("2026.12.13.231505", "2026.12.13") == .orderedDescending)
        #expect(MediaTools.compareVersions("v2.10.0", "v2.9.9") == .orderedDescending)
        #expect(MediaTools.compareVersions("v2.9.9", "v2.9.9") == .orderedSame)
        #expect(MediaTools.compareVersions(nil, "v1.0") == .orderedAscending)
    }

    @Test func theNewerCopyWins() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tools-" + UUID().uuidString)
        let shipped = root.appendingPathComponent("Helpers"), updates = root.appendingPathComponent("Tools")
        defer { try? FileManager.default.removeItem(at: root) }
        func makeTool(_ folder: URL, _ name: String) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(name)
            try Data("#!/bin/sh\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try makeTool(shipped, "yt-dlp")
        try makeTool(shipped, "deno")
        let bundled = MediaTools.Bundled(folder: shipped, ytDLPVersion: "2026.12.12", denoVersion: "v2.9.9")

        // Only the app's copies: those are used, and nothing needs installing.
        let tools = MediaTools(folder: updates, bundled: bundled)
        #expect(tools.isInstalled)
        #expect(tools.ytDLPURL == shipped.appendingPathComponent("yt-dlp"))
        #expect(tools.ytDLPVersion == "2026.12.12")
        #expect(tools.usesBundledYtDLP)

        // A newer yt-dlp was installed by an update: it takes over; Deno stays the app's.
        try makeTool(updates, "yt-dlp")
        tools.update { $0.ytDLPVersion = "2026.12.20" }
        #expect(tools.ytDLPURL == updates.appendingPathComponent("yt-dlp"))
        #expect(!tools.usesBundledYtDLP)
        #expect(tools.denoURL == shipped.appendingPathComponent("deno"))

        // The app was updated with a newer yt-dlp than the one downloaded earlier: the app's wins again.
        let newerApp = MediaTools(folder: updates, bundled: .init(folder: shipped, ytDLPVersion: "2027.01.05", denoVersion: "v2.9.9"))
        #expect(newerApp.ytDLPURL == shipped.appendingPathComponent("yt-dlp"))

        // Removing updates goes back to the app's copies.
        tools.remove()
        #expect(tools.isInstalled)
        #expect(tools.usesBundledYtDLP)

        // No app copies and nothing downloaded: not installed.
        #expect(!MediaTools(folder: root.appendingPathComponent("empty"), bundled: nil).isInstalled)
    }
}
