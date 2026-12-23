import Foundation
import Testing
@testable import DownloadEngine

struct GrabberParsingTests {
    let base = URL(string: "http://example.com/docs/index.html")!

    @Test func findsLinksResourcesAndScriptAddresses() {
        let html = """
        <html><head><title>T</title><link rel="stylesheet" href="/s.css"><base href="http://example.com/docs/"></head>
        <body background="bg.gif" style="background: url('tile.png')">
        <!-- <a href="hidden.html">no</a> -->
        <a href="a.html#top">Page <b>A</b> &amp; more</a>
        <a href=b.zip title="B file"></a>
        <A HREF="mailto:x@y.z">mail</A> <a href="#here">anchor</a> <a href="javascript:void(0)">js</a>
        <a href="javascript:window.open('popup.html')">pop</a>
        <img src="i/1.jpg" srcset="i/1@2x.jpg 2x, i/1@3x.jpg 3x" alt="One">
        <iframe src="//cdn.example.net/frame.html"></iframe>
        <div onclick="open('click.html')">x</div>
        <script src="app.js"></script>
        <script>var u = "/media/clip.mp4"; var n = 'not an address'; var f = "data.json"; x = "<a href='no.html'>";</script>
        <style>@import "print.css"; .x { background: url(x.gif) }</style>
        </body></html>
        """
        let links = HTMLLinks.extract(html, base: base)
        func has(_ s: String, _ role: PageLink.Role) -> Bool { links.contains { $0.url.absoluteString == s && $0.role == role } }
        #expect(has("http://example.com/docs/a.html", .navigation))
        #expect(links.first { $0.url.absoluteString == "http://example.com/docs/a.html" }?.text == "Page A & more")
        #expect(links.first { $0.url.lastPathComponent == "b.zip" }?.text == "B file")
        #expect(has("http://example.com/s.css", .resource))
        #expect(has("http://example.com/docs/bg.gif", .resource))
        #expect(has("http://example.com/docs/tile.png", .resource))
        #expect(has("http://example.com/docs/i/1.jpg", .resource))
        #expect(has("http://example.com/docs/i/1@3x.jpg", .resource))
        #expect(has("http://cdn.example.net/frame.html", .navigation))
        #expect(has("http://example.com/docs/popup.html", .popup))
        #expect(has("http://example.com/docs/click.html", .popup))
        #expect(has("http://example.com/docs/app.js", .resource))
        #expect(has("http://example.com/media/clip.mp4", .script))
        #expect(has("http://example.com/docs/data.json", .script))
        #expect(has("http://example.com/docs/print.css", .resource))
        #expect(has("http://example.com/docs/x.gif", .resource))
        #expect(!links.contains { $0.url.lastPathComponent == "hidden.html" || $0.url.lastPathComponent == "no.html" })
        #expect(!links.contains { $0.url.scheme == "mailto" || $0.url.absoluteString.contains("#") })
    }

    @Test func masksUseStarsAndIgnoreCase() {
        let list = MaskList("img*.jpg, *.PNG")
        #expect(list.matches("img01.jpg"))
        #expect(list.matches("photo.png"))
        #expect(!list.matches("pic.jpg"))
        #expect(MaskList("").matchesEverything && MaskList("*").matchesEverything)
        let paths = MaskList("*/private/*,cdn.example.net*")
        #expect(paths.matches(address: URL(string: "http://example.com/private/x.html")!))
        #expect(paths.matches(address: URL(string: "https://cdn.example.net/a.js")!))
        #expect(!paths.matches(address: URL(string: "http://example.com/public/x.html")!))
    }

    @Test func siteScope() {
        var rules = GrabberRules(startURL: URL(string: "http://www.example.co.uk/docs/start.html")!)
        var scope = SiteScope(rules: rules)
        #expect(scope.isThisSite(URL(string: "https://example.co.uk/x")!))
        #expect(scope.isThisSite(URL(string: "ftp://www.example.co.uk/f.zip")!))
        #expect(!scope.isThisSite(URL(string: "http://shop.example.co.uk/")!))
        #expect(scope.isInStartFolder(URL(string: "http://www.example.co.uk/docs/sub/a.html")!))
        #expect(scope.isInStartFolder(URL(string: "http://www.example.co.uk/docs")!))
        #expect(!scope.isInStartFolder(URL(string: "http://www.example.co.uk/other/a.html")!))
        rules.allSitesInMainDomain = true
        scope = SiteScope(rules: rules)
        #expect(scope.isThisSite(URL(string: "http://shop.example.co.uk/")!))
        #expect(!scope.isThisSite(URL(string: "http://other.co.uk/")!))
        #expect(SiteScope.mainDomain(of: "a.b.example.com") == "example.com")
        #expect(SiteScope.mainDomain(of: "127.0.0.1") == "127.0.0.1")
        #expect(GrabberRules.startURL(from: "example.com/docs")?.absoluteString == "http://example.com/docs")
        #expect(GrabberRules.startURL(from: "https://Example.com")?.absoluteString == "https://example.com/")
        #expect(GrabberRules.startURL(from: "ftp://example.com") == nil)
    }

    @Test func robotsRules() {
        let text = """
        User-agent: OtherBot
        Disallow: /

        User-agent: *
        Disallow: /private/
        Allow: /private/open.html
        Disallow: /*.cgi$
        Crawl-delay: 2
        """
        let rules = RobotsRules(text, agent: "Grabwell")
        func ok(_ path: String) -> Bool { rules.allows(URL(string: "http://example.com" + path)!) }
        #expect(ok("/"))
        #expect(!ok("/private/a.html"))
        #expect(ok("/private/open.html"))
        #expect(!ok("/bin/run.cgi"))
        #expect(ok("/bin/run.cgi?x=1"))
        #expect(rules.crawlDelay == 2)
        #expect(!RobotsRules(text, agent: "OtherBot/1.0").allows(URL(string: "http://example.com/a")!))
        #expect(RobotsRules("User-agent: *\nDisallow:", agent: "x").allows(URL(string: "http://example.com/a")!))
    }
}

/// Explores a small site served on 127.0.0.1; "localhost" on the same port plays another site.
@Suite(.serialized) struct SiteExplorerTests {
    static func page(_ body: String) -> Data { Data("<html><body>\(body)</body></html>".utf8) }

    func site() async throws -> (TestServer, URL) {
        var config = TestServer.Config(body: Data())
        config.onlyRoutes = true
        config.etag = nil
        let server = try TestServer(config)
        let root = try await server.start()
        let other = "http://localhost:\(root.port!)"
        let html = "text/html; charset=utf-8"
        config.routes = [
            "/": Self.page("""
                <a href="a.html">Page A</a> <a href="docs/b.html">B</a> <img src="pic.jpg">
                <a href="big.zip">Big</a> <a href="download.php?id=1">Get it</a> <a href="logout.html">Sign out</a>
                <a href="private/secret.html">Secret</a> <a href="\(other)/other.html">Other site</a>
                <a href="\(other)/ext.zip">External file</a> <a href="javascript:window.open('popup.html')">Pop</a>
                <a href="missing.zip">Gone</a>
                """),
            "/a.html": Self.page(#"<a href="deep.html">Deep</a> <a href="a.zip">A zip</a> <a href="dup/big.zip">Copy</a>"#),
            "/deep.html": Self.page(#"<a href="deeper.zip">Deeper</a>"#),
            "/docs/b.html": Self.page(#"<a href="c.html">C</a> <a href="../a.html">Up</a>"#),
            "/docs/c.html": Self.page(#"<a href="c.pdf">C pdf</a>"#),
            "/popup.html": Self.page(#"<a href="popup.zip">P</a>"#),
            "/logout.html": Self.page("bye"),
            "/private/secret.html": Self.page(#"<a href="secret.zip">S</a>"#),
            "/other.html": Self.page(#"<a href="other.zip">O</a>"#),
            "/robots.txt": Data("User-agent: *\nDisallow: /private/\n".utf8),
            "/pic.jpg": testBytes(300), "/big.zip": testBytes(5000), "/dup/big.zip": testBytes(5000),
            "/a.zip": testBytes(100), "/deeper.zip": testBytes(100), "/c.pdf": testBytes(100), "/popup.zip": testBytes(100),
            "/secret.zip": testBytes(100), "/other.zip": testBytes(100), "/ext.zip": testBytes(100),
            "/download.php": testBytes(2000),
        ]
        for path in ["/", "/a.html", "/deep.html", "/docs/b.html", "/docs/c.html", "/popup.html", "/logout.html",
                     "/private/secret.html", "/other.html"] { config.routeTypes[path] = html }
        config.routeTypes["/robots.txt"] = "text/plain"
        server.config = config
        return (server, root)
    }

    func rules(_ root: URL, _ change: (inout GrabberRules) -> Void = { _ in }) -> GrabberRules {
        var r = GrabberRules(startURL: root)
        r.politeDelay = 0
        change(&r)
        return r
    }

    func names(_ result: SiteExplorer.Result, matching: Bool? = nil) -> Set<String> {
        Set(result.files.filter { matching == nil || $0.matches == matching! }.map { $0.url.path + ($0.url.query.map { "?" + $0 } ?? "") })
    }

    @Test func startPageOnlyStillListsItsFiles() async throws {
        let (server, root) = try await site()
        defer { server.stop() }
        let result = await SiteExplorer(rules: rules(root) { $0.levelsThisSite = 0 }).run()
        #expect(result.pages.map(\.url.path) == ["/"])
        #expect(names(result) == ["/pic.jpg", "/big.zip", "/download.php?id=1", "/ext.zip", "/missing.zip"])
        let php = result.files.first { $0.url.path == "/download.php" }
        #expect(php?.size == 2000 && php?.text == "Get it" && php?.foundOn.path == "/")
        #expect(result.files.first { $0.url.path == "/missing.zip" }?.note == "Not Found")
        #expect(result.files.first { $0.url.path == "/big.zip" }?.size == 5000)
        #expect(!server.requests.contains { $0.path.hasPrefix("/logout") })
    }

    @Test func followsLevelsRobotsAndOtherSites() async throws {
        let (server, root) = try await site()
        defer { server.stop() }
        let one = await SiteExplorer(rules: rules(root)).run()
        let explored = Set(one.pages.filter { $0.state == .explored }.map(\.url.path))
        #expect(explored == ["/", "/a.html", "/docs/b.html", "/popup.html"])
        #expect(one.pages.contains { $0.url.path == "/private/secret.html" && $0.state == .blockedByRobots })
        #expect(names(one).isSuperset(of: ["/a.zip", "/dup/big.zip", "/popup.zip"]))
        #expect(!names(one).contains("/deeper.zip") && !names(one).contains("/other.zip"))
        #expect(!server.requests.contains { $0.path.hasPrefix("/logout") || $0.path.hasPrefix("/private") || $0.path == "/deep.html" })
        #expect(one.stats.pagesExplored == 4 && one.stats.filesFound == one.files.count)

        let wider = await SiteExplorer(rules: rules(root) {
            $0.wholeSite = true; $0.levelsOtherSites = 1; $0.ignorePopups = true; $0.obeyRobots = false
        }).run()
        let paths = Set(wider.pages.map(\.url.path))
        #expect(paths.isSuperset(of: ["/deep.html", "/docs/c.html", "/other.html", "/private/secret.html"]))
        #expect(!paths.contains("/popup.html"))
        #expect(names(wider).isSuperset(of: ["/deeper.zip", "/docs/c.pdf", "/other.zip", "/private/secret.zip"]))
    }

    @Test func fileFilters() async throws {
        let (server, root) = try await site()
        defer { server.stop() }
        let zips = await SiteExplorer(rules: rules(root) {
            $0.fileTypes = "*.zip"; $0.minSize = 1000; $0.hideDuplicates = true; $0.filesThisSiteOnly = true
        }).run()
        // Whichever copy of big.zip is checked first is listed; the other is hidden.
        let kept = names(zips, matching: true)
        #expect(kept.count == 1 && kept.isSubset(of: ["/big.zip", "/dup/big.zip"]))
        #expect(zips.files.first { $0.url.path == "/pic.jpg" }?.note == "Not one of the chosen file types")
        #expect(zips.files.first { $0.url.path == "/a.zip" }?.note == "Smaller than the minimum size")
        #expect(zips.stats.duplicatesHidden == 1)
        #expect(!names(zips).contains("/ext.zip"))
        // A file left out by its name isn't asked about.
        #expect(!server.requests.contains { $0.path == "/pic.jpg" })
    }

    @Test func staysBelowTheStartFolder() async throws {
        let (server, root) = try await site()
        defer { server.stop() }
        let result = await SiteExplorer(rules: rules(root.appendingPathComponent("docs/b.html")) {
            $0.levelsThisSite = 3; $0.noParentFolders = true
        }).run()
        #expect(Set(result.pages.map(\.url.path)) == ["/docs/b.html", "/docs/c.html"])
        #expect(names(result) == ["/docs/c.pdf"])
    }

    @Test func keepsPagesForOfflineCopies() async throws {
        let (server, root) = try await site()
        defer { server.stop() }
        let result = await SiteExplorer(rules: rules(root) { $0.levelsThisSite = 0; $0.includePagesAsFiles = true; $0.fileTypes = "*.jpg" }).run()
        let page = result.files.first { $0.isPage }
        #expect(page?.url.path == "/" && page?.matches == true && page?.fileName == "index.html")
    }
}

struct GrabberRewriteTests {
    @Test func rewritesLinksKeepingFragmentsAndScripts() {
        let html = """
        <html><head><base href="http://example.com/docs/"><style>.a{background:url(img/bg.png)}</style></head>
        <body><a href="a.html#top">A</a> <a href=b.html>B</a> <img src="img/x.jpg" srcset="img/x.jpg 1x, img/y.jpg 2x">
        <div style="background: url('img/bg.png')"></div><a href="#local">here</a>
        <script>var s = "<a href='img/x.jpg'>";</script><a href="?q=1&amp;r=2">Q</a></body></html>
        """
        let out = HTMLLinks.rewrite(html, base: URL(string: "http://example.com/index.html")!) { url in
            url.path == "/docs/img/x.jpg" ? "img/x.jpg" : (url.path == "/docs/a.html" ? "local/a.html" : url.absoluteString)
        }
        #expect(out.contains(#"<base href="./">"#))
        #expect(out.contains(#"href="local/a.html#top""#))
        #expect(out.contains(#"href="http://example.com/docs/b.html""#))
        #expect(out.contains(#"srcset="img/x.jpg 1x, http://example.com/docs/img/y.jpg 2x""#))
        #expect(out.contains("url(http://example.com/docs/img/bg.png)"))
        #expect(out.contains("url('http://example.com/docs/img/bg.png')"))
        #expect(out.contains(##"href="#local""##))
        #expect(out.contains(#"var s = "<a href='img/x.jpg'>";"#), "script text is left alone")
        #expect(out.contains(#"href="http://example.com/docs/?q=1&amp;r=2""#))
    }

    @Test func relativeLinksAndMirrorPaths() {
        let root = URL(fileURLWithPath: "/tmp/site")
        #expect(GrabberPaths.relativeLink(from: root.appendingPathComponent("docs/b.html"), to: root.appendingPathComponent("pic.jpg")) == "../pic.jpg")
        #expect(GrabberPaths.relativeLink(from: root.appendingPathComponent("index.html"), to: root.appendingPathComponent("docs/my file.pdf")) == "docs/my%20file.pdf")
        #expect(GrabberPaths.relativeLink(from: root.appendingPathComponent("a/b/c.html"), to: root.appendingPathComponent("a/d.html")) == "../d.html")

        let scope = SiteScope(rules: GrabberRules(startURL: URL(string: "http://www.example.com/")!))
        func file(_ s: String, _ name: String) -> GrabberFile {
            GrabberFile(url: URL(string: s)!, foundOn: URL(string: "http://example.com/")!, text: "", level: 0, fileName: name,
                        size: nil, mimeType: nil, isPage: false, matches: true, note: nil)
        }
        #expect(GrabberPaths.mirror(file("http://example.com/docs/c.pdf", "c.pdf"), scope: scope) == ["docs", "c.pdf"])
        #expect(GrabberPaths.mirror(file("http://example.com/", "index.html"), scope: scope) == ["index.html"])
        #expect(GrabberPaths.mirror(file("http://example.com/my%20docs/", "index.html"), scope: scope) == ["my docs", "index.html"])
        #expect(GrabberPaths.mirror(file("http://cdn.example.net:8080/x/y.js", "y.js"), scope: scope) == ["cdn.example.net_8080", "x", "y.js"])
        #expect(SiteExplorer.pageFileName(URL(string: "http://e.com/list.php?page=2")!) == "list.php_page=2.html")
        #expect(SiteExplorer.pageFileName(URL(string: "http://e.com/about")!) == "about.html")
        #expect(SiteExplorer.pageFileName(URL(string: "http://e.com/docs/")!) == "index.html")
        #expect(SiteScope(rules: GrabberRules(startURL: URL(string: "http://e.com/docs/")!)).startFolder == "/docs/")
        #expect(SiteScope(rules: GrabberRules(startURL: URL(string: "http://e.com/docs/a.html")!)).startFolder == "/docs/")
        #expect(SiteScope(rules: GrabberRules(startURL: URL(string: "http://e.com")!)).startFolder == "/")
    }
}

/// Explores the test site, downloads what it found into a mirrored folder and converts the saved pages' links.
@MainActor
@Suite(.serialized)
struct GrabberSavingTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("grabber-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        DownloadTask.trashesReplacedFiles = false
    }

    func waitUntil(timeout: TimeInterval = 30, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out")
    }

    func text(_ path: String, in root: URL) -> String { (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? "" }

    @Test func savesAMirrorAndConvertsLinks() async throws {
        let (server, root) = try await SiteExplorerTests().site()
        defer { server.stop(); try? FileManager.default.removeItem(at: folder) }
        var rules = GrabberRules(startURL: root)
        rules.politeDelay = 0
        rules.includePagesAsFiles = true
        let found = await SiteExplorer(rules: rules).run()
        let picked = found.files.filter(\.matches)

        let site = folder.appendingPathComponent("site")
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let group = center.addGrab(title: "Test site", address: root, files: picked, rules: rules, saving: GrabberSaving(folder: site))
        #expect(center.group(group)?.grabber?.layout == .mirror)
        try await waitUntil { center.summary(ofGroup: group).isDone }
        #expect(center.summary(ofGroup: group).failed == 0)
        let port = root.port!
        for path in ["index.html", "a.html", "docs/b.html", "popup.html", "pic.jpg", "big.zip", "dup/big.zip", "a.zip",
                     "localhost_\(port)/ext.zip"] {
            #expect(FileManager.default.fileExists(atPath: site.appendingPathComponent(path).path), "\(path)")
        }
        #expect(try Data(contentsOf: site.appendingPathComponent("big.zip")) == testBytes(5000))

        #expect(center.convertGrabbedLinks(groupID: group) >= 3)
        let index = text("index.html", in: site)
        #expect(index.contains(#"href="a.html""#) && index.contains(#"href="docs/b.html""#) && index.contains(#"src="pic.jpg""#))
        #expect(index.contains(#"href="localhost_\#(port)/ext.zip""#))
        #expect(index.contains(#"href="http://127.0.0.1:\#(port)/logout.html""#), "pages not saved point at the web")
        #expect(text("a.html", in: site).contains(#"href="http://127.0.0.1:\#(port)/deep.html""#))
        #expect(text("docs/b.html", in: site).contains(#"href="../a.html""#))
    }

    @Test func overwritesOnlyWhenAsked() async throws {
        let (server, root) = try await SiteExplorerTests().site()
        defer { server.stop(); try? FileManager.default.removeItem(at: folder) }
        var rules = GrabberRules(startURL: root)
        rules.politeDelay = 0
        rules.levelsThisSite = 0
        rules.fileTypes = "*.jpg"
        let picked = await SiteExplorer(rules: rules).run().files.filter(\.matches)
        #expect(picked.map(\.fileName) == ["pic.jpg"])
        let old = folder.appendingPathComponent("pic.jpg")
        try Data("old".utf8).write(to: old)
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)

        var keep = GrabberSaving(folder: folder)
        keep.layout = .oneFolder
        let first = center.addGrab(title: "Keep", address: root, files: picked, rules: rules, saving: keep)
        try await waitUntil { center.summary(ofGroup: first).isDone }
        #expect(try Data(contentsOf: old) == Data("old".utf8))
        let kept = try #require(center.items(inGroup: first).first)
        #expect(kept.fileName != "pic.jpg")
        #expect(try Data(contentsOf: kept.destination) == testBytes(300))

        var replace = keep
        replace.overwrite = true
        let second = center.addGrab(title: "Replace", address: root, files: picked, rules: rules, saving: replace)
        try await waitUntil { center.summary(ofGroup: second).isDone }
        #expect(try Data(contentsOf: old) == testBytes(300))
    }
}

struct GrabberProjectTests {
    func date(_ s: String) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.date(from: s)!
    }

    @Test func oneTimeSchedule() {
        var s = GrabberSchedule(start: date("2026-12-15 10:00"))
        #expect(!s.isDue(at: date("2026-12-15 09:59")))
        #expect(s.isDue(at: date("2026-12-15 10:00")))
        #expect(s.isDue(at: date("2026-12-15 10:50")))
        #expect(!s.isDue(at: date("2026-12-15 11:05")), "missed by over an hour: skipped")
        s.lastRun = date("2026-12-15 10:00")
        #expect(!s.isDue(at: date("2026-12-15 10:01")))
        s.lastRun = nil; s.enabled = false
        #expect(!s.isDue(at: date("2026-12-15 10:00")))
    }

    @Test func treeBySiteAndFolder() {
        let urls = ["https://example.com/docs/b.pdf", "https://example.com/docs/a.pdf", "https://example.com/",
                    "https://example.com/get?id=7", "https://cdn.example.net:8080/img/x%20y.png"].map { URL(string: $0)! }
        let tree = GrabberTree.build(urls.map { ($0.absoluteString, $0) })
        #expect(tree.map(\.name) == ["cdn.example.net:8080", "example.com"])
        let site = tree[1]
        #expect(site.itemIDs.count == 4)
        #expect(site.children?.map(\.name) == ["docs", "/", "get?id=7"], "folders first, then items")
        #expect(site.children?.first?.children?.map(\.name) == ["a.pdf", "b.pdf"])
        #expect(site.children?.first?.children?.first?.children == nil, "a leaf has no children")
        #expect(tree[0].children?.first?.children?.first?.name == "x y.png")
    }

    @Test func dailyScheduleOnChosenWeekdays() {
        // 2026-12-15 is a Tuesday (3). Runs Tuesdays and Thursdays (5) at 10:00.
        var s = GrabberSchedule(start: date("2026-12-15 10:00"))
        s.kind = .daily; s.days = [3, 5]
        #expect(s.isDue(at: date("2026-12-15 10:01")))
        s.lastRun = date("2026-12-15 10:01")
        #expect(!s.isDue(at: date("2026-12-16 10:05")), "Wednesday isn't chosen")
        #expect(s.nextRun(after: date("2026-12-15 10:01")) == date("2026-12-17 10:00"))
        #expect(s.isDue(at: date("2026-12-17 10:30")))
        #expect(!s.isDue(at: date("2026-12-17 12:00")), "missed by over an hour: wait for the next one")
        #expect(s.isDue(at: date("2026-12-22 10:10")), "and the next one still comes")
        s.days = nil
        #expect(s.nextRun(after: date("2026-12-15 10:01")) == date("2026-12-16 10:00"))
    }

    @Test func runsStopAtTheirStopTime() {
        var s = GrabberSchedule(start: date("2026-12-15 10:00"))
        #expect(s.deadline(forRunAt: date("2026-12-15 10:00")) == nil, "no stop time: runs until done")
        s.stop = date("2026-12-15 11:30")
        #expect(s.deadline(forRunAt: date("2026-12-15 10:00")) == date("2026-12-15 11:30"))
        s.kind = .daily
        #expect(s.deadline(forRunAt: date("2026-12-17 10:00")) == date("2026-12-17 11:30"), "the stop time of the run's own day")
        s.stop = date("2026-12-15 02:00")
        #expect(s.deadline(forRunAt: date("2026-12-17 10:00")) == date("2026-12-18 02:00"), "an earlier time of day means the next morning")
        s.kind = .once
        #expect(s.deadline(forRunAt: date("2026-12-15 10:00")) == nil, "a stop time before the start is ignored")
    }

    @Test func periodicSchedule() {
        var s = GrabberSchedule(start: date("2026-12-15 10:00"))
        s.kind = .periodic; s.every = 30; s.stop = date("2026-12-15 12:00")
        #expect(s.isDue(at: date("2026-12-15 10:00")))
        s.lastRun = date("2026-12-15 10:00")
        #expect(!s.isDue(at: date("2026-12-15 10:29")))
        #expect(s.isDue(at: date("2026-12-15 10:30")))
        // Asleep from 10:31 to 11:45: one run on waking, then on the half hour again.
        s.lastRun = date("2026-12-15 10:31")
        #expect(s.isDue(at: date("2026-12-15 11:45")))
        s.lastRun = date("2026-12-15 11:45")
        #expect(s.nextRun(after: s.lastRun!) == date("2026-12-15 12:00"))
        s.lastRun = date("2026-12-15 12:00")
        #expect(s.nextRun(after: s.lastRun!) == nil)
        #expect(!s.isDue(at: date("2026-12-15 12:40")))
        // Without a stop time: until the end of the start's day.
        s.stop = nil; s.lastRun = date("2026-12-15 23:30")
        #expect(s.nextRun(after: s.lastRun!) == nil)
        #expect(s.nextRun(after: date("2026-12-15 22:10")) == date("2026-12-15 22:30"))
    }

    @Test func changedFilesForAnUpdate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grabber-sync-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func file(_ name: String, size: Int64?, etag: String? = nil) -> GrabberFile {
            var f = GrabberFile(url: URL(string: "http://e.com/\(name)")!, foundOn: URL(string: "http://e.com/")!, text: "", level: 0,
                                fileName: name, size: size, mimeType: nil, isPage: false, matches: true, note: nil)
            f.etag = etag
            return f
        }
        for name in ["same", "bigger", "newtag", "noinfo"] { try Data().write(to: dir.appendingPathComponent(name)) }
        let before = [file("same", size: 10, etag: "a"), file("bigger", size: 10), file("newtag", size: 10, etag: "a"),
                      file("gone", size: 10), file("noinfo", size: nil)]
        let now = [file("same", size: 10, etag: "a"), file("bigger", size: 11), file("newtag", size: 10, etag: "b"),
                   file("gone", size: 10), file("noinfo", size: nil), file("new", size: 1)]
        let changed = GrabberSync.changed(now, since: before) { dir.appendingPathComponent($0.fileName) }
        #expect(changed.map(\.fileName) == ["bigger", "newtag", "gone", "noinfo", "new"])
    }

    @Test func storeAndTemplates() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grabber-store-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GrabberProjectStore(folder: dir)
        var rules = GrabberRules(startURL: URL(string: "http://www.example.com/docs/intro.html")!)
        var saving = GrabberSaving(folder: dir.appendingPathComponent("out"))
        GrabberTemplate.builtIn.first { $0.id == "images" }!.apply(to: &rules, &saving)
        #expect(rules.wholeSite && rules.fileTypes.contains("*.jpg") && !rules.fileTypes.contains("*.mp4"))
        #expect(rules.startURL.path == "/docs/intro.html" && saving.folder.lastPathComponent == "out" && saving.layout == .oneFolder)
        GrabberTemplate.builtIn.first { $0.id == "page" }!.apply(to: &rules, &saving)
        #expect(rules.levelsThisSite == 0 && !rules.wholeSite && rules.includePagesAsFiles && saving.convertLinks)

        var project = GrabberProject(name: GrabberProject.suggestedName(for: rules.startURL), rules: rules, saving: saving,
                                     dateCreated: Date(timeIntervalSince1970: 1_790_000_000))
        #expect(project.name == "example.com – docs")
        project.schedule = GrabberSchedule(start: Date(timeIntervalSince1970: 1_800_000_000))
        try store.save(project)
        #expect(store.load() == [project])
        #expect(store.project(project.id) == project)
        try store.saveTemplates([SavedGrabberTemplate(name: "Mine", rules: rules, saving: saving)])
        #expect(store.templates().map(\.name) == ["Mine"])
        #expect(store.load().count == 1, "the templates file isn't a project")
        store.delete(project.id)
        #expect(store.load().isEmpty)
    }
}

@MainActor
@Suite(.serialized)
struct GrabberStylesheetTests {
    @Test func offlineCopyFollowsStylesheets() async throws {
        var config = TestServer.Config(body: Data())
        config.onlyRoutes = true
        config.routes = [
            "/": Data(#"<html><head><link rel="stylesheet" href="s.css"></head><body><img src="a.png"></body></html>"#.utf8),
            "/s.css": Data("body { background: url(/img/bg.png) } @import \"more.css\";".utf8),
            "/more.css": Data("p { color: red }".utf8),
            "/a.png": testBytes(50), "/img/bg.png": testBytes(60),
        ]
        config.routeTypes = ["/": "text/html", "/s.css": "text/css", "/more.css": "text/css"]
        let server = try TestServer(config)
        let root = try await server.start()
        defer { server.stop() }
        var rules = GrabberRules(startURL: root)
        var saving = GrabberSaving(folder: FileManager.default.temporaryDirectory.appendingPathComponent("grabber-css-" + UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: saving.folder) }
        GrabberTemplate.builtIn.first { $0.id == "page" }!.apply(to: &rules, &saving)
        rules.politeDelay = 0
        let found = await SiteExplorer(rules: rules).run()
        #expect(Set(found.files.filter(\.matches).map(\.url.path)) == ["/", "/s.css", "/more.css", "/a.png", "/img/bg.png"])

        let center = DownloadCenter(stateURL: nil, defaultFolder: saving.folder)
        let group = center.addGrab(title: "Page", address: root, files: found.files.filter(\.matches), rules: rules, saving: saving)
        let deadline = Date().addingTimeInterval(20)
        while !center.summary(ofGroup: group).isDone, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(center.summary(ofGroup: group).completed == 5)
        center.convertGrabbedLinks(groupID: group)
        let css = try String(contentsOf: saving.folder.appendingPathComponent("s.css"), encoding: .utf8)
        #expect(css.contains("url(img/bg.png)") && css.contains("\"more.css\""))
        #expect(FileManager.default.fileExists(atPath: saving.folder.appendingPathComponent("img/bg.png").path))
    }
}

struct GrabberCookieTests {
    @Test func noSessionKeepsServersCookiesOnDisk() {
        // The system's default jar (HTTPCookieStorage.shared) writes cookies to ~/Library; ours stay in memory.
        #expect(NetworkOptions().configuration().httpCookieStorage !== HTTPCookieStorage.shared)
        #expect(URLSession.inMemory.configuration.httpCookieStorage !== HTTPCookieStorage.shared)
        #expect(NetworkOptions().session().configuration.httpCookieStorage !== HTTPCookieStorage.shared)
    }

    @Test func aSitesCookiesGoOnlyToThatSite() {
        let start = URL(string: "https://www.example.co.uk/members/")!
        #expect(SiteCookies.isOnSite(URL(string: "https://files.example.co.uk/a.zip")!, start: start))
        #expect(SiteCookies.isOnSite(URL(string: "http://example.co.uk/")!, start: start))
        #expect(!SiteCookies.isOnSite(URL(string: "https://cdn.other.net/a.zip")!, start: start))
        #expect(!SiteCookies.isOnSite(URL(string: "https://example.co.uk.evil.com/")!, start: start))
        #expect(!SiteCookies.isOnSite(URL(string: "https://notexample.co.uk/")!, start: start))
        let headers = ["Cookie": "s=1", "Accept": "*/*"]
        #expect(SiteCookies.headers(headers, for: URL(string: "https://www.example.co.uk/x")!, start: start) == headers)
        #expect(SiteCookies.headers(headers, for: URL(string: "https://cdn.other.net/x")!, start: start) == ["Accept": "*/*"])
    }

    @MainActor @Test func grabbedFilesOnOtherSitesGetNoCookies() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("grab-cookies-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = URL(string: "https://example.com/")!
        func file(_ s: String) -> GrabberFile {
            GrabberFile(url: URL(string: s)!, foundOn: root, text: "", level: 0, fileName: URL(string: s)!.lastPathComponent,
                        size: nil, mimeType: nil, isPage: false, matches: true, note: nil)
        }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        var saving = GrabberSaving(folder: folder)
        saving.layout = .oneFolder
        let group = center.addGrab(title: "Signed in", address: root, files: [file("https://example.com/a.zip"), file("https://cdn.other.net/b.zip")],
                                   rules: GrabberRules(startURL: root), saving: saving, headers: ["Cookie": "s=1"], start: false)
        let items = center.items(inGroup: group)
        #expect(items.first { $0.url.host == "example.com" }?.headers["Cookie"] == "s=1")
        #expect(items.first { $0.url.host == "cdn.other.net" }?.headers["Cookie"] == nil)
    }
}
