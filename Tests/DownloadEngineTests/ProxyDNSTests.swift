import Foundation
import Testing
@testable import DownloadEngine

/// Proxy DNS: whether a site's name is looked up by the SOCKS proxy rather than
/// on this Mac. Each test uses a name only the test proxy knows (`SOCKSTestProxy.testHost`), so it succeeds only if
/// the name reaches the proxy unresolved; the proxy also refuses requests that carry an address instead of a name.
@MainActor
@Suite(.serialized)
struct ProxyDNSTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-dns-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func wait(_ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if done() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out")
    }

    func onlyTheProxyKnows(_ url: URL) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.host = SOCKSTestProxy.testHost
        return parts.url!
    }

    func socks(_ port: Int, version: Int? = nil) -> ProxySettings {
        var settings = ProxySettings(kind: .socks, host: "127.0.0.1", port: port, exceptions: [])
        settings.socksVersion = version
        return settings
    }

    @Test func aWebDownloadLetsTheSOCKSProxyLookUpTheName() async throws {
        let body = testBytes(40_000, seed: 61)
        let server = try TestServer(.init(body: body))
        let base = try await server.start()
        defer { server.stop() }
        let proxy = try SOCKSTestProxy()
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.network.proxy = socks(proxyPort)
        let id = center.add(url: onlyTheProxyKnows(base.appendingPathComponent("named.bin")))
        try await wait { center.item(id)?.status == .completed || center.item(id)?.status == .failed }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(try Data(contentsOf: item.destination) == body)
        #expect(proxy.targets.contains("\(SOCKSTestProxy.testHost):\(base.port!)"), "\(proxy.targets)")
    }

    @Test func theStartWindowsLinkCheckGoesThroughTheProxyToo() async throws {
        let server = try TestServer(.init(body: testBytes(25_000, seed: 62)))
        let base = try await server.start()
        defer { server.stop() }
        let proxy = try SOCKSTestProxy()
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }
        let network = NetworkOptions(proxy: socks(proxyPort))
        let info = try await LinkProbe.probe(onlyTheProxyKnows(base.appendingPathComponent("probe.bin")), session: network.session())
        #expect(info.size == 25_000)
        #expect(proxy.targets.contains("\(SOCKSTestProxy.testHost):\(base.port!)"), "\(proxy.targets)")
    }

    @Test(arguments: [5, 4]) func anFTPDownloadLetsTheSOCKSProxyLookUpTheName(version: Int) async throws {
        let body = testBytes(60_000, seed: 63)
        let server = try FTPTestServer(.init(files: ["pub/named.bin": body]))
        let base = try await server.start()
        defer { server.stop() }
        let proxy = try SOCKSTestProxy()
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.network.proxy = socks(proxyPort, version: version)
        let id = center.add(url: onlyTheProxyKnows(base.appendingPathComponent("pub/named.bin")))
        try await wait { center.item(id)?.status == .completed || center.item(id)?.status == .failed }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(try Data(contentsOf: item.destination) == body)
        #expect(proxy.targets.first == "\(SOCKSTestProxy.testHost):\(base.port!)", "\(proxy.targets)")
        #expect(Set(proxy.versions) == [version])
    }
}
