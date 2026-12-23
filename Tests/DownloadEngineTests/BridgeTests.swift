import Foundation
import Testing
@testable import BrowserBridge
@testable import DownloadEngine

private func tempFolder() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("bridge-tests-" + UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

struct FramingTests {
    @Test func roundTripsSeveralMessages() throws {
        let a = Data(#"{"type":"ping"}"#.utf8)
        let b = Data(#"{"type":"download","items":[]}"#.utf8)
        let framed = NativeMessaging.frame(a) + NativeMessaging.frame(b)
        #expect(framed.prefix(4) == Data([UInt8(a.count), 0, 0, 0]))
        #expect(try NativeMessaging.messages(in: framed) == [a, b])
    }

    @Test func emptyInputIsACleanEnd() throws {
        #expect(try NativeMessaging.messages(in: Data()).isEmpty)
    }

    @Test func rejectsTruncatedAndOversizedMessages() {
        let framed = NativeMessaging.frame(Data("hello".utf8))
        #expect(throws: NativeMessaging.Failure.truncated) { try NativeMessaging.messages(in: framed.dropLast()) }
        #expect(throws: NativeMessaging.Failure.truncated) { try NativeMessaging.messages(in: Data([1, 0])) }
        var huge = UInt32(NativeMessaging.maxIncoming + 1).littleEndian
        let header = Data(bytes: &huge, count: 4)
        #expect(throws: NativeMessaging.Failure.tooLarge(NativeMessaging.maxIncoming + 1)) { try NativeMessaging.messages(in: header) }
    }
}

struct IncomingBatchTests {
    @Test func keepsWebLinksOnceEach() throws {
        let request = BrowserRequest(type: "download", kind: "links", items: [
            .init(url: "https://example.com/a.zip"),
            .init(url: "https://example.com/a.zip"),
            .init(url: "javascript:alert(1)"),
            .init(url: "file:///etc/passwd"),
            .init(url: "ftp://example.com/x"),
            .init(url: " http://example.com/b.dmg "),
            .init(url: "not a url"),
        ])
        let batch = try #require(IncomingBatch(request))
        #expect(batch.links.map(\.url.absoluteString) == ["https://example.com/a.zip", "ftp://example.com/x", "http://example.com/b.dmg"])
        #expect(batch.kind == "links")
    }

    @Test func nothingUsableMeansNoBatch() {
        #expect(IncomingBatch(BrowserRequest(type: "download", items: [.init(url: "data:text/plain,hi")])) == nil)
        #expect(IncomingBatch(BrowserRequest(type: "ping")) == nil)
        #expect(IncomingBatch(BrowserRequest(type: "download")) == nil)
    }

    @Test func buildsHeadersAndRefusesInjection() throws {
        let request = BrowserRequest(type: "download", items: [
            .init(url: "https://a.example/f.zip", fileName: "../../evil:name.zip", referrer: "https://a.example/page",
                  cookies: "sid=1; theme=dark", size: 0),
            .init(url: "https://b.example/g.zip", referrer: "javascript:void(0)", cookies: "sid=1\r\nX-Evil: 1"),
        ], userAgent: "TestBrowser/1.0")
        let batch = try #require(IncomingBatch(request))
        let first = batch.links[0]
        #expect(first.headers == ["User-Agent": "TestBrowser/1.0", "Cookie": "sid=1; theme=dark"])
        #expect(first.referrer == "https://a.example/page")
        #expect(first.fileName.map { !$0.contains("/") } == true)
        #expect(first.size == nil)
        let second = batch.links[1]
        #expect(second.headers["Cookie"] == nil)
        #expect(second.referrer == nil)
    }

    @Test func capsTheNumberOfLinks() throws {
        let items = (0..<(IncomingBatch.maxLinks + 10)).map { BrowserRequest.Link(url: "https://example.com/\($0).zip") }
        let batch = try #require(IncomingBatch(BrowserRequest(type: "download", items: items)))
        #expect(batch.links.count == IncomingBatch.maxLinks)
    }

    @Test func toleratesUnknownAndMissingFields() throws {
        let json = #"{"type":"download","future":true,"items":[{"url":"https://example.com/a.zip","extra":1}]}"#
        let request = try JSONDecoder().decode(BrowserRequest.self, from: Data(json.utf8))
        #expect(IncomingBatch(request)?.links.count == 1)
    }
}

struct SpoolTests {
    @Test func writesThenTakesOldestFirstAndEmptiesTheFolder() throws {
        let spool = Spool(folder: tempFolder().appendingPathComponent("Incoming"))
        try spool.write(BrowserRequest(type: "download", items: [.init(url: "https://example.com/1.zip")]))
        try spool.write(BrowserRequest(type: "download", items: [.init(url: "https://example.com/2.zip")]))
        let perms = try FileManager.default.attributesOfItem(atPath: spool.folder.path)[.posixPermissions] as? Int
        #expect(perms == 0o700)
        let taken = spool.takeAll()
        #expect(taken.compactMap { $0.items?.first?.url } == ["https://example.com/1.zip", "https://example.com/2.zip"])
        #expect(spool.takeAll().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: spool.folder.path).isEmpty)
    }

    @Test func dropsStaleAndUnreadableFilesAndSkipsUnfinishedOnes() throws {
        let spool = Spool(folder: tempFolder())
        try spool.prepare()
        let stale = try spool.write(BrowserRequest(type: "download", items: [.init(url: "https://example.com/old.zip")]))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * Spool.maxAge)], ofItemAtPath: stale.path)
        try Data("not json".utf8).write(to: spool.folder.appendingPathComponent("0-bad.json"))
        let unfinished = spool.folder.appendingPathComponent("9-new.tmp")
        try Data("{".utf8).write(to: unfinished)
        #expect(spool.takeAll().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: spool.folder.path) == ["9-new.tmp"])
    }
}

struct HostManifestTests {
    @Test func writesOneFilePerBrowserFamily() throws {
        let base = tempFolder()
        let profiles = BrowserProfile.all(applicationSupport: base)
        let chrome = try #require(profiles.first { $0.id == "chrome" })
        let firefox = try #require(profiles.first { $0.id == "firefox" })
        #expect(!chrome.isPresent)
        try FileManager.default.createDirectory(at: chrome.supportFolder, withIntermediateDirectories: true)
        #expect(chrome.isPresent)

        let manifest = HostManifest(hostName: "test.host", description: "Test", hostPath: "/Applications/Test.app/Contents/MacOS/browser-host",
                                    chromeExtensionIDs: ["abcdefghijklmnopabcdefghijklmnop"], firefoxExtensionIDs: ["x@example.com"])
        #expect(manifest.status(in: chrome) == .notInstalled)
        try manifest.install(in: chrome)
        try manifest.install(in: firefox)
        #expect(manifest.status(in: chrome) == .installed)
        #expect(manifest.file(in: firefox).path.hasSuffix("Mozilla/NativeMessagingHosts/test.host.json"))

        let chromeJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest.file(in: chrome))) as? [String: Any]
        #expect(chromeJSON?["allowed_origins"] as? [String] == ["chrome-extension://abcdefghijklmnopabcdefghijklmnop/"])
        #expect(chromeJSON?["type"] as? String == "stdio")
        #expect(chromeJSON?["allowed_extensions"] == nil)
        let firefoxJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest.file(in: firefox))) as? [String: Any]
        #expect(firefoxJSON?["allowed_extensions"] as? [String] == ["x@example.com"])

        var moved = manifest
        moved.hostPath = "/Users/me/Applications/Test.app/Contents/MacOS/browser-host"
        #expect(moved.status(in: chrome) == .outdated)
        try moved.uninstall(from: chrome)
        #expect(moved.status(in: chrome) == .notInstalled)
    }

    @Test func aBrowserOutsideTheListIsFoundByItsFolder() throws {
        let fm = FileManager.default
        let base = tempFolder()
        // Chromium-like, with its profiles in "User Data" (like Arc): the hosts folder goes there.
        let arc = base.appendingPathComponent("Arc", isDirectory: true)
        try fm.createDirectory(at: arc.appendingPathComponent("User Data"), withIntermediateDirectories: true)
        try Data().write(to: arc.appendingPathComponent("User Data/Local State"))
        let a = BrowserProfile.custom(folder: arc)
        #expect(a.family == .chromium && a.isCustom && a.name == "Arc")
        #expect(a.hostsFolder.path.hasSuffix("Arc/User Data/NativeMessagingHosts"))
        // Chromium-like with "Local State" at the top (like Opera).
        let opera = base.appendingPathComponent("com.operasoftware.Opera", isDirectory: true)
        try fm.createDirectory(at: opera, withIntermediateDirectories: true)
        try Data().write(to: opera.appendingPathComponent("Local State"))
        #expect(BrowserProfile.custom(folder: opera, name: "Opera").hostsFolder.path.hasSuffix("com.operasoftware.Opera/NativeMessagingHosts"))
        // Firefox-like: profiles.ini.
        let wolf = base.appendingPathComponent("librewolf", isDirectory: true)
        try fm.createDirectory(at: wolf, withIntermediateDirectories: true)
        try Data().write(to: wolf.appendingPathComponent("profiles.ini"))
        let w = BrowserProfile.custom(folder: wolf)
        #expect(w.family == .firefox)
        let manifest = HostManifest(hostName: "test.host", description: "Test", hostPath: "/x", chromeExtensionIDs: ["a"], firefoxExtensionIDs: ["x@example.com"])
        try manifest.install(in: w)
        #expect(manifest.status(in: w) == .installed)
        #expect(fm.fileExists(atPath: wolf.appendingPathComponent("NativeMessagingHosts/test.host.json").path))
    }
}

@MainActor
struct CredentialTests {
    @Test func cookiesStayInMemoryOnly() async throws {
        let folder = tempFolder()
        let state = folder.appendingPathComponent("downloads.json")
        let center = DownloadCenter(stateURL: state, defaultFolder: folder)
        let id = center.add(url: URL(string: "https://example.com/a.zip")!,
                            headers: ["Cookie": "sid=secret", "User-Agent": "UA", "authorization": "Bearer x"], start: false)
        #expect(center.item(id)?.headers["Cookie"] == "sid=secret")
        center.saveNow()
        let text = try String(contentsOf: state, encoding: .utf8)
        #expect(!text.contains("secret"))
        #expect(!text.contains("Bearer"))
        #expect(text.contains("UA"))
        let reloaded = DownloadCenter(stateURL: state, defaultFolder: folder)
        #expect(reloaded.item(id)?.headers == ["User-Agent": "UA"])
    }

    @Test func partialFilesUseTheNeutralSuffix() {
        let item = DownloadItem(url: URL(string: "https://example.com/a.zip")!, fileName: "a.zip", folder: URL(fileURLWithPath: "/tmp"))
        #expect(item.partialFile.lastPathComponent == "a.zip.partial")
    }
}

struct CaptureExceptionTests {
    @Test func sitesAndMatching() {
        #expect(CaptureExceptions.site("https://www.Example.com/path") == "example.com")
        #expect(CaptureExceptions.site("*.cdn.net") == "cdn.net")
        #expect(CaptureExceptions.site("not a site") == nil)
        let capture = BrowserRequest(type: "download", kind: "capture",
                                     items: [.init(url: "https://dl.cdn.net/a.zip", referrer: "https://www.example.com/page")])
        #expect(CaptureExceptions.keepsInBrowser(capture, sites: ["example.com"]), "by the page it came from")
        #expect(CaptureExceptions.keepsInBrowser(capture, sites: ["cdn.net"]), "by the file's address")
        #expect(!CaptureExceptions.keepsInBrowser(capture, sites: ["other.org"]))
        var link = capture
        link.kind = "link"
        #expect(!CaptureExceptions.keepsInBrowser(link, sites: ["example.com"]), "links you send on purpose always go to the app")
    }

    @Test func addressPatternsKeepDownloadsInTheBrowser() {
        #expect(CaptureExceptions.entry(" https://Files.example.com/private/* ") == "https://Files.example.com/private/*", "patterns kept as typed")
        #expect(CaptureExceptions.entry("*.example.com") == "example.com", "a leading *. is still a site")
        let list = ["example.org", "https://files.example.com/private/*", "*.example.net/*.zip"]
        #expect(CaptureExceptions.lists("https://FILES.example.com/private/a.zip", entries: list))
        #expect(!CaptureExceptions.lists("https://files.example.com/public/a.zip", entries: list))
        #expect(CaptureExceptions.lists("http://dl.example.net/x/b.zip", entries: list), "no scheme in the pattern: any scheme")
        #expect(CaptureExceptions.lists("https://www.example.org/a", entries: list))
        let capture = BrowserRequest(type: "download", kind: "capture", items: [.init(url: "https://cdn.io/a.zip", referrer: "https://files.example.com/private/page")])
        #expect(CaptureExceptions.keepsInBrowser(capture, sites: list), "by the page it came from")
        #expect(CaptureExceptions.pattern(for: URL(string: "https://u:p@e.com/get.php?id=3#x")!) == "https://e.com/get.php*")
    }

    @Test func handedBackOnceThenTakenOverAgain() throws {
        let defaults = try #require(UserDefaults(suiteName: "test.browserpass.\(UUID().uuidString)"))
        let url = try #require(URL(string: "https://dl.example.com/once.zip"))
        let capture = BrowserRequest(type: "download", kind: "capture", items: [.init(url: url.absoluteString)])
        let start = Date()
        #expect(!BrowserPass.takes(capture, defaults: defaults, now: start))
        BrowserPass.allow(url, defaults: defaults, now: start)
        #expect(BrowserPass.takes(capture, defaults: defaults, now: start.addingTimeInterval(5)))
        #expect(!BrowserPass.takes(capture, defaults: defaults, now: start.addingTimeInterval(6)), "used up")
        BrowserPass.allow(url, defaults: defaults, now: start)
        #expect(!BrowserPass.takes(capture, defaults: defaults, now: start.addingTimeInterval(600)), "expired")
        #expect(BrowserPass.looksLikePage(IncomingLink(url: URL(string: "https://e.com/x")!, fileName: "save.html")))
        #expect(!BrowserPass.looksLikePage(IncomingLink(url: URL(string: "https://e.com/get.php")!, fileName: "file.zip")))
    }
}
