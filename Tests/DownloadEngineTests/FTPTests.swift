import Foundation
import Testing
@testable import DownloadEngine

struct FTPParsingTests {
    @Test func passiveRepliesAndDates() {
        #expect(FTPClient.epsvPort("Entering Extended Passive Mode (|||6446|)") == 6446)
        #expect(FTPClient.pasvPort("Entering Passive Mode (192,168,1,2,25,10)") == 25 * 256 + 10)
        #expect(FTPClient.pasvPort("Entering Passive Mode") == nil)
        let date = FTPClient.mdtmDate("20240131120000")
        #expect(date.map(FTPClient.httpDateText) == "Wed, 31 Jan 2024 12:00:00 GMT")
        #expect(FTPClient(url: URL(string: "ftp://h/pub/a%20b.iso")!).path == "pub/a b.iso")
    }
}

/// One at a time: a download list's proxy settings are also the ones FTP links are checked with (one list in the app),
/// so a test that sets an FTP or SOCKS proxy would otherwise send another test's link check through its proxy.
@MainActor
@Suite(.serialized)
struct FTPDownloadTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ftp-tests-" + UUID().uuidString)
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

    @Test func anonymousDownloadWithTheServersFacts() async throws {
        let body = testBytes(300_000, seed: 51)
        let server = try FTPTestServer(.init(files: ["pub/file.iso": body], offersEPSV: false))
        let base = try await server.start()
        defer { server.stop() }
        let url = base.appendingPathComponent("pub/file.iso")

        let info = try await LinkProbe.probe(url)
        #expect(info.fileName == "file.iso")
        #expect(info.size == 300_000)
        #expect(info.lastModified == "Wed, 31 Jan 2024 12:00:00 GMT")

        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.add(url: url)
        try await wait("the download") { center.item(id)?.status == .completed || center.item(id)?.status == .failed }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(item.fileName == "file.iso")
        #expect(try Data(contentsOf: item.destination) == body)
        #expect(server.commands.contains("USER anonymous"))
        #expect(server.commands.contains("PASV"), "falls back to PASV")
    }

    @Test func anFTPDownloadWaitsInTheUnfinishedFolder() async throws {
        let body = testBytes(200_000, seed: 52)
        let server = try FTPTestServer(.init(files: ["pub/apart.iso": body]))
        let base = try await server.start()
        defer { server.stop() }
        let unfinished = folder.appendingPathComponent("Unfinished", isDirectory: true)
        let target = folder.appendingPathComponent("Not yet made", isDirectory: true)
        let center = DownloadCenter(stateURL: nil, defaultFolder: target)
        center.unfinishedFolder = unfinished
        let id = center.add(url: base.appendingPathComponent("pub/apart.iso"))
        try await wait("the download") { center.item(id)?.status == .completed || center.item(id)?.status == .failed }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(item.unfinishedFolder == unfinished)
        #expect(try Data(contentsOf: target.appendingPathComponent("apart.iso")) == body)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: unfinished.path)) ?? []).isEmpty)
    }

    @Test(arguments: [5, 4]) func throughASOCKSProxy(version: Int) async throws {
        let body = testBytes(120_000, seed: 54)
        let server = try FTPTestServer(.init(files: ["pub/s.bin": body]))
        let base = try await server.start()
        defer { server.stop() }
        let proxy = try SOCKSTestProxy()
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        var settings = ProxySettings(kind: .socks, host: "127.0.0.1", port: proxyPort, exceptions: [])
        settings.socksVersion = version
        center.network.proxy = settings
        let id = center.add(url: base.appendingPathComponent("pub/s.bin"))
        try await wait("the download") { center.item(id)?.status == .completed || center.item(id)?.status == .failed }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(try Data(contentsOf: item.destination) == body)
        #expect(proxy.targets.count >= 2, "control and data connections both tunnelled: \(proxy.targets)")
        #expect(proxy.targets.first == "127.0.0.1:\(base.port!)")
        #expect(Set(proxy.versions) == [version])
    }

    @Test(arguments: [5, 4]) func throughASOCKSProxyThatWantsALogin(version: Int) async throws {
        let body = testBytes(50_000, seed: 56)
        let server = try FTPTestServer(.init(files: ["pub/l.bin": body]))
        let base = try await server.start()
        defer { server.stop() }
        let proxy = try SOCKSTestProxy(login: ("alice", "s3cret"))
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        var settings = ProxySettings(kind: .socks, host: "127.0.0.1", port: proxyPort, exceptions: [])
        settings.socksVersion = version
        settings.socksUser = "alice"
        settings.socksPassword = "s3cret"
        center.network.proxy = settings
        let id = center.add(url: base.appendingPathComponent("pub/l.bin"))
        try await wait("the download") { center.item(id)?.status == .completed || center.item(id)?.status == .failed }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(try Data(contentsOf: item.destination) == body)
        #expect(Set(proxy.users) == ["alice"])
        if version == 5 {
            // A wrong password is refused, with a message that says so.
            settings.socksPassword = "wrong"
            center.network.proxy = settings
            let bad = center.add(url: base.appendingPathComponent("pub/l.bin"), fileName: "again.bin")
            try await wait("the refusal") { center.item(bad)?.status == .failed }
            #expect(center.item(bad)?.errorMessage?.contains("user name and password") == true)
        }
    }

    @Test func webDownloadsLogInToTheSOCKSProxy() async throws {
        let body = testBytes(30_000, seed: 57)
        let server = try TestServer(.init(body: body))
        let base = try await server.start()
        defer { server.stop() }
        let proxy = try SOCKSTestProxy(login: ("bob", "pw"))
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }
        var settings = ProxySettings(kind: .socks, host: "127.0.0.1", port: proxyPort, exceptions: [])
        settings.socksUser = "bob"
        settings.socksPassword = "pw"
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.network.proxy = settings
        // macOS connects to 127.0.0.1 directly whatever the proxy settings say; a name only the proxy knows can't be.
        var parts = URLComponents(url: base.appendingPathComponent("w.bin"), resolvingAgainstBaseURL: false)!
        parts.host = SOCKSTestProxy.testHost
        let id = center.add(url: parts.url!)
        try await wait("the download") { center.item(id)?.status == .completed || center.item(id)?.status == .failed }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(proxy.users.contains("bob"), "went through the proxy, logged in: \(proxy.targets)")
    }

    @Test func theSOCKSPasswordIsNeverSavedWithTheSettings() throws {
        var settings = ProxySettings(kind: .socks, host: "p", port: 1080)
        settings.socksUser = "alice"
        settings.socksPassword = "s3cret"
        let data = try JSONEncoder().encode(settings)
        #expect(!String(decoding: data, as: UTF8.self).contains("s3cret"))
        let back = try JSONDecoder().decode(ProxySettings.self, from: data)
        #expect(back.socksUser == "alice" && back.socksPassword == nil)
        #expect(settings.dictionary?[kCFStreamPropertySOCKSUser as String] as? String == "alice")
        #expect(settings.ftpRoute(for: "h") == .socks(host: "p", port: 1080, version: 5, user: "alice", password: "s3cret"))
    }

    @Test func throughAnFTPProxyThatTakesTheServerInTheUserName() async throws {
        // The test server stands in for the proxy: it accepts any login and serves by path.
        let body = testBytes(40_000, seed: 55)
        let proxyServer = try FTPTestServer(.init(files: ["pub/p.bin": body]))
        let proxyURL = try await proxyServer.start()
        defer { proxyServer.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        var settings = ProxySettings(kind: .http, host: "unused.invalid", port: 3128, exceptions: [])
        settings.ftpHost = "127.0.0.1"
        settings.ftpPort = proxyURL.port
        center.network.proxy = settings
        let id = center.add(url: URL(string: "ftp://files.example.invalid:2121/pub/p.bin")!)
        try await wait("the download") { center.item(id)?.status == .completed || center.item(id)?.status == .failed }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(try Data(contentsOf: item.destination) == body)
        #expect(proxyServer.commands.contains("USER anonymous@files.example.invalid:2121"))
    }

    @Test func proxyRoutesAndExceptions() {
        var p = ProxySettings(kind: .http, host: "web.proxy", port: 3128, exceptions: ["*.local", "10.0.0.0/8", "intranet"])
        #expect(p.ftpRoute(for: "ftp.example.com") == .direct, "an HTTP proxy alone doesn't carry FTP")
        p.socksHost = "socks.proxy"; p.socksPort = 1081; p.socksVersion = 4
        #expect(p.ftpRoute(for: "ftp.example.com") == .socks(host: "socks.proxy", port: 1081, version: 4))
        #expect(p.ftpRoute(for: "nas.local") == .direct)
        #expect(p.ftpRoute(for: "10.1.2.3") == .direct)
        #expect(p.ftpRoute(for: "intranet") == .direct)
        p.ftpHost = "ftp.proxy"
        #expect(p.ftpRoute(for: "ftp.example.com") == .ftpProxy(host: "ftp.proxy", port: 21))
        p.httpsHost = "secure.proxy"; p.httpsPort = 8443
        #expect(p.dictionary?["HTTPSProxy"] as? String == "secure.proxy")
        #expect(p.dictionary?["HTTPSPort"] as? Int == 8443)
        #expect(p.dictionary?["HTTPProxy"] as? String == "web.proxy")
        let system = ProxySettings(kind: .system)
        #expect(system.ftpRoute(for: "h", system: ["SOCKSEnable": 1, "SOCKSProxy": "s", "SOCKSPort": 9]) == .socks(host: "s", port: 9, version: 5))
        #expect(system.ftpRoute(for: "h", system: [:]) == .direct)
    }

    @Test func pauseAndResumeContinueWithREST() async throws {
        let body = testBytes(700_000, seed: 52)
        let server = try FTPTestServer(.init(files: ["big.bin": body], bytesPerSecond: 300_000))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.add(url: base.appendingPathComponent("big.bin"))
        try await wait("some bytes") { (center.item(id)?.receivedBytes ?? 0) > 120_000 }
        center.pause([id])
        #expect(center.item(id)?.status == .paused)
        var config = server.config
        config.bytesPerSecond = nil
        server.config = config
        center.resume([id])
        try await wait("the download") { center.item(id)?.status == .completed || center.item(id)?.status == .failed }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(try Data(contentsOf: item.destination) == body)
        let rest = server.commands.first { $0.hasPrefix("REST ") }.flatMap { Int64($0.dropFirst(5)) }
        #expect((rest ?? 0) > 0, "resumed from where it stopped")
    }

    @Test func aPasswordInTheAddressIsKeptOutOfTheList() async throws {
        let body = testBytes(50_000, seed: 53)
        let server = try FTPTestServer(.init(files: ["private/f.bin": body], login: ("ann", "pw")))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let store = LoginBox()
        center.onAddressLogin = { id, login in store.set(id, login) }
        center.network = NetworkOptions(login: { id, _ in store.get(id) })
        let url = URL(string: "ftp://ann:pw@127.0.0.1:\(base.port!)/private/f.bin")!
        let id = center.add(url: url)
        #expect(center.item(id)?.url.password == nil)
        #expect(center.item(id)?.url.user == "ann")
        try await wait("the download") { center.item(id)?.status == .completed || center.item(id)?.status == .failed }
        #expect(center.item(id)?.status == .completed, "\(center.item(id)?.errorMessage ?? "")")

        // A wrong login stops at once and asks for one.
        let bad = center.add(url: URL(string: "ftp://ann:nope@127.0.0.1:\(base.port!)/private/f.bin")!)
        try await wait("the refusal") { center.item(bad)?.status == .failed }
        #expect(center.item(bad)?.needsLogin == true)
    }
}

final class LoginBox: @unchecked Sendable {
    private let lock = NSLock()
    private var logins: [UUID: LoginCredential] = [:]
    func set(_ id: UUID, _ login: LoginCredential) { lock.withLock { logins[id] = login } }
    func get(_ id: UUID) -> LoginCredential? { lock.withLock { logins[id] } }
}
