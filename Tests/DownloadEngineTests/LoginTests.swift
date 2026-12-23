import Foundation
import Testing
@testable import BrowserBridge
@testable import DownloadEngine

struct SiteLoginTests {
    @Test func theClosestLoginWins() {
        let logins = [SiteLogin(site: "example.com", user: "site"),
                      SiteLogin(site: "https://files.example.com/private/", user: "private"),
                      SiteLogin(site: "files.example.com", user: "files"),
                      SiteLogin(site: "other.org", user: "other")]
        func user(_ s: String) -> String? { SiteLogin.best(for: URL(string: s)!, in: logins)?.user }
        #expect(user("https://example.com/a.zip") == "site")
        #expect(user("https://cdn.example.com/a.zip") == "site", "subdomains are covered")
        #expect(user("https://files.example.com/public/a.zip") == "files")
        #expect(user("https://files.example.com/private/a.zip") == "private")
        #expect(user("https://files.example.com/privateer/a.zip") == "files", "a path matches whole segments only")
        #expect(user("https://notexample.com/a.zip") == nil)
        #expect(user("https://other.org:8443/x") == "other")
    }

    @Test func proxySettingsBecomeSessionSettings() {
        #expect(ProxySettings(kind: .system).dictionary == nil)
        #expect(ProxySettings(kind: .none).dictionary?.isEmpty == true)
        let http = ProxySettings(kind: .http, host: "proxy.lan", port: 3128).dictionary
        #expect(http?["HTTPSProxy"] as? String == "proxy.lan")
        #expect(http?["HTTPPort"] as? Int == 3128)
        #expect(ProxySettings(kind: .socks, host: "").dictionary == nil, "incomplete settings fall back to the system's")
        #expect(ProxySettings(kind: .pac, pacURL: "http://wpad/proxy.pac").dictionary?["ProxyAutoConfigURLString"] as? String == "http://wpad/proxy.pac")
    }
}

@MainActor
@Suite(.serialized)
struct LoginDownloadTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("login-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func finish(_ center: DownloadCenter, _ id: UUID) async throws -> DownloadItem {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if let item = center.item(id), item.status == .completed || item.status == .failed { return item }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out")
        return try #require(center.item(id))
    }

    @Test func aSavedLoginIsUsedOnEveryConnection() async throws {
        let body = testBytes(2_000_000, seed: 21)
        let server = try TestServer(.init(body: body, bytesPerSecond: 2_000_000, basicLogin: "ann:secret"))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 4
        let host = base.host!
        center.network = NetworkOptions(login: { _, url in
            SiteLogin.best(for: url, in: [SiteLogin(site: host, user: "ann")]) != nil ? LoginCredential(user: "ann", password: "secret") : nil
        })
        let id = center.add(url: base.appendingPathComponent("members/file.bin"))
        let item = try await finish(center, id)
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(try Data(contentsOf: item.destination) == body)
        #expect(item.segments.count > 1, "the extra connections logged in too")
    }

    @Test func downloadsGoThroughTheChosenProxy() async throws {
        // The test server answers any address, so it can stand in for an HTTP proxy.
        let body = testBytes(1_500_000, seed: 22)
        let proxy = try TestServer(.init(body: body))
        let proxyURL = try await proxy.start()
        defer { proxy.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 3
        center.network = NetworkOptions(proxy: ProxySettings(kind: .http, host: proxyURL.host!, port: proxyURL.port!, exceptions: []))
        // This host doesn't exist: the download only works if it goes through the proxy.
        let id = center.add(url: URL(string: "http://files.example.invalid/archive.bin")!)
        let item = try await finish(center, id)
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(try Data(contentsOf: item.destination) == body)
        #expect(proxy.requests.allSatisfy { $0.path == "http://files.example.invalid/archive.bin" })
    }

    @Test func aTakenOverDownloadThatCantConnectTriesTheBrowsersProxy() async throws {
        // The app connects directly and can't reach the made-up host; the browser used a proxy (the test server).
        let body = testBytes(200_000, seed: 23)
        let proxy = try TestServer(.init(body: body))
        let proxyURL = try await proxy.start()
        defer { proxy.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.network = NetworkOptions(proxy: ProxySettings(kind: .none))
        let id = center.add(url: URL(string: "http://files.example.invalid/from-browser.bin")!, start: false)
        center.edit(id) { $0.browserProxy = ProxySettings(kind: .http, host: proxyURL.host!, port: proxyURL.port!, exceptions: []) }
        center.resume([id])
        // Five quick retries back off for about half a minute before the browser's way is tried.
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline, center.item(id)?.status != .completed, center.item(id)?.status != .failed {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(item.triedBrowserProxy == true, "server \(String(describing: item.server)) bytes \(item.receivedBytes) proxy \(String(describing: item.browserProxy)) login \(String(describing: item.needsLogin))")
        #expect(try Data(contentsOf: item.destination) == body)
    }

    @Test func firefoxProxySettingsAreRead() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("ff-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent("Library/Application Support/Firefox")
        let profile = root.appendingPathComponent("Profiles/abc.default-release")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try "[Profile0]\nName=default\nIsRelative=1\nPath=Profiles/old.default\n\n[Install4F96D1932A9F858E]\nDefault=Profiles/abc.default-release\nLocked=1\n"
            .write(to: root.appendingPathComponent("profiles.ini"), atomically: true, encoding: .utf8)
        try """
        user_pref("browser.startup.page", 3);
        user_pref("network.proxy.type", 1);
        user_pref("network.proxy.http", "web.proxy");
        user_pref("network.proxy.http_port", 3128);
        user_pref("network.proxy.ssl", "tls.proxy");
        user_pref("network.proxy.ssl_port", 3129);
        user_pref("network.proxy.socks", "socks.proxy");
        user_pref("network.proxy.socks_port", 1081);
        user_pref("network.proxy.socks_version", 4);
        user_pref("network.proxy.no_proxies_on", "localhost, .lan");
        """.write(to: profile.appendingPathComponent("prefs.js"), atomically: true, encoding: .utf8)
        let p = try #require(BrowserProxy.settings(for: "firefox", home: home))
        #expect(p.kind == .http && p.host == "web.proxy" && p.port == 3128)
        #expect(p.httpsHost == "tls.proxy" && p.httpsPort == 3129)
        #expect(p.socksHost == "socks.proxy" && p.socksPort == 1081 && p.socksVersion == 4)
        #expect(p.exceptions == ["localhost", ".lan"])
        #expect(BrowserProxy.settings(for: "chrome", home: home)?.kind == .system)
        #expect(BrowserProxy.firefox(prefs: "")?.kind == .system, "Firefox's default is the Mac's settings")
        #expect(BrowserProxy.firefox(prefs: #"user_pref("network.proxy.type", 0);"#)?.kind == ProxySettings.Kind.none)
        #expect(BrowserProxy.firefox(prefs: #"user_pref("network.proxy.type", 2); user_pref("network.proxy.autoconfig_url", "http://w/p.pac");"#)?.pacURL == "http://w/p.pac")
        #expect(BrowserProxy.firefox(prefs: #"user_pref("network.proxy.type", 4);"#) == nil)
    }

    @Test func withoutALoginItStopsAndSaysSo() async throws {
        let server = try TestServer(.init(body: testBytes(10_000), basicLogin: "ann:secret"))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.network = NetworkOptions(login: { _, _ in LoginCredential(user: "ann", password: "wrong") })
        let id = center.add(url: base.appendingPathComponent("members/file.bin"))
        let item = try await finish(center, id)
        #expect(item.status == .failed)
        #expect(item.needsLogin == true)
        #expect(item.errorMessage?.contains("asks for a login") == true)
        // With the right login it goes through on resume, and the flag clears.
        center.network = NetworkOptions(login: { _, _ in LoginCredential(user: "ann", password: "secret") })
        center.resume([id])
        let again = try await finish(center, id)
        #expect(again.status == .completed)
        #expect(again.needsLogin == nil)
    }
}

@MainActor
struct ServerRuleTests {
    @Test func theClosestSiteRuleSetsTheConnections() {
        let rules = [ServerConnectionRule(site: "example.com", maxConnections: 2),
                     ServerConnectionRule(site: "https://cdn.example.com/files", maxConnections: 1)]
        #expect(ServerConnectionRule.limit(for: URL(string: "https://example.com/a")!, in: rules) == 2)
        #expect(ServerConnectionRule.limit(for: URL(string: "https://www.example.com/a")!, in: rules) == 2)
        #expect(ServerConnectionRule.limit(for: URL(string: "https://cdn.example.com/a")!, in: rules) == 1)
        #expect(ServerConnectionRule.limit(for: URL(string: "https://notexample.com/a")!, in: rules) == nil)
        let center = DownloadCenter(stateURL: nil, defaultFolder: FileManager.default.temporaryDirectory)
        center.defaultConnections = 8
        center.serverRules = rules
        let a = center.add(url: URL(string: "https://cdn.example.com/x.iso")!, start: false)
        let b = center.add(url: URL(string: "https://other.org/x.iso")!, start: false)
        #expect(center.item(a)?.maxConnections == 1)
        #expect(center.item(b)?.maxConnections == 8)
    }
}
