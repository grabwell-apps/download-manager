import Foundation
import Testing
@testable import BrowserBridge
@testable import DownloadEngine

struct CommandLineTests {
    let here = URL(fileURLWithPath: "/tmp/work", isDirectory: true)

    func send(_ args: [String], lines: [String] = []) throws -> BrowserRequest {
        guard case .success(.send(let request)) = CommandLineOptions.parse(args, directory: here, readLines: { lines }) else {
            Issue.record("expected a request for \(args)")
            throw CommandLineError("no request")
        }
        return request
    }

    func error(_ args: [String]) -> String? {
        if case .failure(let e) = CommandLineOptions.parse(args, directory: here, readLines: { [] }) { return e.description }
        return nil
    }

    @Test func anAddressOpensTheStartWindowByDefault() throws {
        let r = try send(["https://example.com/a.zip"])
        #expect(r.type == "download")
        #expect(r.kind == "cli")
        #expect(r.items?.map(\.url) == ["https://example.com/a.zip"])
        #expect(r.command == .init(start: "ask"))
        #expect(IncomingBatch(r)?.links.count == 1)
    }

    @Test func optionsInBothSpellings() throws {
        let r = try send(["-y", "-d", "Downloads/new", "--queue=Night", "-n", "file.iso", "--referrer", "https://example.com/page",
                          "--quit-when-done", "ftp://example.com/file.iso"])
        #expect(r.command?.start == "now")
        #expect(r.command?.folder == "/tmp/work/Downloads/new", "relative to where the command ran")
        #expect(r.command?.queue == "Night")
        #expect(r.command?.quitWhenDone == true)
        #expect(r.items?.first?.fileName == "file.iso")
        #expect(r.items?.first?.referrer == "https://example.com/page")
        let later = try send(["--later", "--folder", "~/Desktop", "https://example.com/a"])
        #expect(later.command?.start == "later")
        #expect(later.command?.folder == (NSHomeDirectory() as NSString).appendingPathComponent("Desktop"))
    }

    @Test func standardInputLines() throws {
        let r = try send(["-l", "-"], lines: ["https://a.example/1", "", "  https://b.example/2  "])
        #expect(r.items?.map(\.url) == ["https://a.example/1", "https://b.example/2"])
    }

    @Test func startQueueAndList() throws {
        #expect(try send(["--start-queue"]).command == .init(startQueue: ""))
        let night = try send(["--start-queue", "Night"])
        #expect(night.type == "command")
        #expect(night.command?.startQueue == "Night")
        #expect(try send(["--pause-all"]).command == .init(action: "pauseAll"))
        #expect(try send(["--resume-all"]).command == .init(action: "resumeAll"))
        #expect(error(["--pause-all", "https://a.example/x"]) == "--pause-all and --resume-all work on their own.")
        #expect(CommandLineOptions.parse(["--list"], readLines: { [] }) == .success(.list))
        #expect(CommandLineOptions.parse(["-h"], readLines: { [] }) == .success(.help))
        #expect(CommandLineOptions.parse(["--version"], readLines: { [] }) == .success(.version))
    }

    @Test func mistakesAreExplained() {
        #expect(error([]) == "No address given. See --help.")
        #expect(error(["--now", "--later", "https://a.example/x"]) == "Choose --now or --later, not both.")
        #expect(error(["-n", "x.zip", "https://a.example/1", "https://a.example/2"]) == "--name works with one address only.")
        #expect(error(["-n", "a/b", "https://a.example/1"]) == "“a/b” can't be used as a file name.")
        #expect(error(["file:///etc/passwd"])?.hasPrefix("Not a web or FTP address") == true)
        #expect(error(["javascript:alert(1)"])?.hasPrefix("Not a web or FTP address") == true)
        #expect(error(["--bogus", "https://a.example/x"]) == "Unknown option --bogus. See --help.")
        #expect(error(["-d"]) == "-d needs a value.")
        #expect(error(["--later", "--quit-when-done", "https://a.example/x"]) == "--quit-when-done needs downloads that start (not --later).")
        #expect(error(["--start-queue", "https://a.example/x"]) == "--start-queue doesn't take addresses; add them first, with --later.")
        #expect(error(["-r", "javascript:x", "https://a.example/x"]) == "The referrer must be a web address.")
        #expect(error(["-", "--", "-not-an-option"])?.hasPrefix("Not a web or FTP address: -not-an-option") == true)
        #expect(error(["-d", "/etc/hosts", "https://a.example/x"]) == "/etc/hosts is a file, not a folder.")
    }

    @Test func theBrowserHelperNeverPassesCommandLineFieldsOn() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("spool-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = Spool(folder: folder)
        var request = BrowserRequest(type: "download", kind: "link", items: [.init(url: "https://example.com/a.zip")])
        request.command = .init(folder: "/Users/x/Library/LaunchAgents", start: "now")
        let reply = HelperService.handle(try JSONEncoder().encode(request), spool: spool, launch: {})
        #expect(reply["ok"] as? Bool == true)
        let passed = spool.takeAll()
        #expect(passed.count == 1)
        #expect(passed.first?.command == nil)
        // And "start a queue" isn't a browser message at all.
        let queue = HelperService.handle(try JSONEncoder().encode(try send(["--start-queue"])), spool: spool, launch: {})
        #expect(queue["ok"] as? Bool == false)
        #expect(spool.takeAll().isEmpty)
    }

    @Test func exploreThisSitePassesThePageAndItsCookiesOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("spool-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = Spool(folder: folder)
        var launched = 0
        var request = BrowserRequest(type: "grab", items: [.init(url: "https://example.com/docs/", cookies: "s=1"),
                                                           .init(url: "https://other.net/", cookies: "t=2")],
                                     pageURL: "https://example.com/docs/", pageTitle: "Docs", browser: "chrome")
        request.command = .init(folder: "/tmp", start: "now")
        let reply = HelperService.handle(try JSONEncoder().encode(request), spool: spool, launch: { launched += 1 })
        #expect(reply["ok"] as? Bool == true)
        #expect(launched == 1)
        let passed = try #require(spool.takeAll().first)
        #expect(passed.type == "grab" && passed.command == nil)
        #expect(passed.items?.map(\.cookies) == ["s=1"])
        // Only web pages.
        for page in ["file:///etc/passwd", "javascript:alert(1)", "ftp://example.com/", "https://"] {
            let bad = BrowserRequest(type: "grab", pageURL: page)
            #expect(HelperService.handle(try JSONEncoder().encode(bad), spool: spool, launch: {})["ok"] as? Bool == false)
        }
        #expect(spool.takeAll().isEmpty)
    }

    @Test func theListAsText() {
        var state = SavedState()
        var done = DownloadItem(url: URL(string: "https://example.com/a.zip")!, fileName: "a.zip", folder: here)
        done.status = .completed
        done.server = ServerInfo(totalBytes: 2_000_000)
        var hidden = DownloadItem(url: URL(string: "https://example.com/b.zip")!, fileName: "b.zip", folder: here)
        hidden.awaitingStart = true
        state.items = [done, hidden]
        let text = CommandLineOptions.listText(state)
        #expect(text.hasPrefix("Completed"))
        #expect(text.contains("a.zip"))
        #expect(!text.contains("b.zip"), "one still waiting for its start window isn't in the list yet")
        #expect(CommandLineOptions.listText(SavedState()) == "The download list is empty.")
    }
}

struct LinkSchemeTests {
    @Test func downloadLinks() {
        let one = LinkScheme.links(in: URL(string: "grabwell://download?url=https%3A%2F%2Fexample.com%2Fa.zip%3Fx%3D1&name=My%20File.zip")!,
                                   scheme: "grabwell")
        #expect(one.urls == [URL(string: "https://example.com/a.zip?x=1")!])
        #expect(one.name == "My File.zip")
        let two = LinkScheme.links(in: URL(string: "GRABWELL:download?url=https://a.example/1&url=ftp://b.example/2&url=https://a.example/1&name=x")!,
                                   scheme: "grabwell")
        #expect(two.urls.map(\.absoluteString) == ["https://a.example/1", "ftp://b.example/2"], "once each")
        #expect(two.name == nil, "a name only for one address")
    }

    @Test func nothingElseGetsThrough() {
        let scheme = "grabwell"
        for text in ["grabwell://download?url=file:///etc/passwd", "grabwell://download?url=javascript:alert(1)",
                     "grabwell://start-queue?name=x", "grabwell://download", "other://download?url=https://a.example/1",
                     "https://a.example/1"] {
            #expect(LinkScheme.links(in: URL(string: text)!, scheme: scheme).urls.isEmpty, "\(text)")
        }
        let badName = LinkScheme.links(in: URL(string: "grabwell://download?url=https://a.example/1&name=..%2F..%2Fx")!, scheme: scheme)
        #expect(badName.name != "../../x")
    }

    @Test func linkFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("links-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let webloc = folder.appendingPathComponent("a.webloc")
        try PropertyListSerialization.data(fromPropertyList: ["URL": "https://example.com/a.zip"], format: .xml, options: 0).write(to: webloc)
        #expect(LinkScheme.links(in: webloc, scheme: "grabwell").urls == [URL(string: "https://example.com/a.zip")!])
    }
}
