import Foundation
import Testing
@testable import DownloadEngine

struct UpdateCheckTests {
    @Test func comparesVersions() {
        #expect(UpdateCheck.isNewer("0.3.0", than: "0.2.0"))
        #expect(UpdateCheck.isNewer("v0.10", than: "0.9.5"))
        #expect(UpdateCheck.isNewer("1.0", than: "1.0-beta2"))
        #expect(UpdateCheck.isNewer("1.0-beta10", than: "1.0-beta2"))
        #expect(!UpdateCheck.isNewer("0.2", than: "0.2.0"))
        #expect(!UpdateCheck.isNewer("0.1.9", than: "0.2.0"))
    }

    @Test func readsOurFeedAndGitHubReleases() throws {
        let own = try UpdateCheck.parse(Data(#"{"version":"0.3.0","url":"https://example.com/G-0.3.0.zip","page":"https://example.com/news","notes":"Faster"}"#.utf8))
        #expect(own == AppUpdate(version: "0.3.0", download: URL(string: "https://example.com/G-0.3.0.zip"), page: URL(string: "https://example.com/news"), notes: "Faster"))
        let github = try UpdateCheck.parse(Data(#"""
        {"tag_name":"v0.4.0","html_url":"https://github.com/o/r/releases/tag/v0.4.0","body":"Notes",
         "assets":[{"name":"source.zip","browser_download_url":"https://github.com/o/r/source.zip"},
                   {"name":"Grabwell-0.4.0.dmg","browser_download_url":"https://github.com/o/r/G.dmg"}]}
        """#.utf8))
        #expect(github.version == "v0.4.0" && github.download?.lastPathComponent == "G.dmg" && github.notes == "Notes")
        #expect(throws: UpdateCheck.Failure.self) { try UpdateCheck.parse(Data(#"{"name":"x"}"#.utf8)) }
        #expect(throws: UpdateCheck.Failure.self) { try UpdateCheck.parse(Data("<html>".utf8)) }
        // A javascript: or file: address is never offered.
        #expect(try UpdateCheck.parse(Data(#"{"version":"9","url":"file:///etc/passwd"}"#.utf8)).download == nil)
    }

    @Test func fetchesOverHTTP() async throws {
        let server = try TestServer(.init(body: Data(#"{"version":"0.5.0","notes":"Hi"}"#.utf8), contentType: "application/json"))
        let base = try await server.start()
        defer { server.stop() }
        #expect(try await UpdateCheck.fetch(base.appendingPathComponent("feed.json")).version == "0.5.0")
        var missing = server.config
        missing.onlyRoutes = true
        server.config = missing
        await #expect(throws: UpdateCheck.Failure.self) { try await UpdateCheck.fetch(base.appendingPathComponent("feed.json")) }
    }
}
