import CFNetwork
import Foundation

/// A user name and password for a server. Never written to disk by the engine.
public struct LoginCredential: Sendable, Equatable {
    public var user: String
    public var password: String
    public init(user: String, password: String) {
        self.user = user
        self.password = password
    }
}

/// How downloads reach the network: logins, and (optionally) a proxy.
public struct NetworkOptions: Sendable {
    /// The login to answer a server's challenge with, for a download (its own login first) and the address asked.
    public var login: (@Sendable (_ downloadID: UUID, _ url: URL) -> LoginCredential?)?
    public var proxy: ProxySettings?

    public init(login: (@Sendable (UUID, URL) -> LoginCredential?)? = nil, proxy: ProxySettings? = nil) {
        self.login = login
        self.proxy = proxy
    }

    /// A session configuration with the proxy applied and nothing remembered between sessions or written to disk:
    /// no cache, no stored credentials, and cookies a server sets kept in memory for that session only (one download,
    /// one grabber run), like a private browser window. The system's default cookie jar would keep them in ~/Library.
    public func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.inMemory
        if let proxy = proxy?.dictionary { config.connectionProxyDictionary = proxy }
        return config
    }

    /// A shared session for small requests (link checks, playlists, video parts).
    public func session() -> URLSession {
        proxy?.dictionary == nil ? .inMemory : URLSession(configuration: configuration())
    }
}

extension URLSessionConfiguration {
    /// Ephemeral (cookies and TLS sessions in memory only), with no cache and no stored credentials.
    public static var inMemory: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.urlCredentialStorage = nil
        return config
    }
}

extension URLSession {
    /// Used in place of `.shared`, which keeps servers' cookies on disk: nothing of it outlives the app.
    public static let inMemory = URLSession(configuration: .inMemory)
}

/// A saved login for a site, or for part of one. The password is kept elsewhere (the Keychain).
///
/// `site` is a host with an optional path: "example.com" covers the site and its subdomains,
/// "files.example.com/private" only addresses under that path. A scheme in front is ignored.
public struct SiteLogin: Codable, Hashable, Sendable, Identifiable {
    public var site: String
    public var user: String
    public var id: String { site + "\u{1}" + user }

    public init(site: String, user: String) {
        self.site = site
        self.user = user
    }

    /// The site as host and path ("example.com", "/private"), cleaned up; nil if it has no host.
    public var parts: (host: String, path: String)? {
        var text = site.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let range = text.range(of: "://") { text = String(text[range.upperBound...]) }
        let pieces = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        var host = String(pieces.first ?? "")
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        if host.hasPrefix("*.") { host.removeFirst(2) }
        if let colon = host.lastIndex(of: ":"), !host.contains("]") { host = String(host[..<colon]) }
        guard !host.isEmpty else { return nil }
        var path = pieces.count > 1 ? "/" + pieces[1] : "/"
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return (host, path)
    }

    /// How well this login fits an address: nil if not at all; higher is a closer fit.
    public func fit(_ url: URL) -> Int? {
        guard let (host, path) = parts, let urlHost = url.host?.lowercased() else { return nil }
        let exact = urlHost == host
        guard exact || urlHost.hasSuffix("." + host) else { return nil }
        let urlPath = url.path.isEmpty ? "/" : url.path
        guard path == "/" || urlPath == path || urlPath.hasPrefix(path + "/") else { return nil }
        return (exact ? 1_000_000 : 0) + host.count * 1000 + path.count
    }

    /// The best-fitting login for an address.
    public static func best(for url: URL, in logins: [SiteLogin]) -> SiteLogin? {
        logins.compactMap { login in login.fit(url).map { (login, $0) } }.max { $0.1 < $1.1 }?.0
    }
}

/// A proxy for downloads. `nil` settings mean the system's (System Settings › Network).
public struct ProxySettings: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case system, none, http, socks, pac }
    public var kind: Kind
    public var host: String
    public var port: Int
    /// For `.pac`: the address of the proxy auto-configuration file.
    public var pacURL: String
    /// Hosts that skip the proxy ("localhost", "*.local", "192.168.0.0/16"…), for manual proxies.
    public var exceptions: [String]
    /// With `.http`: a different proxy for https:// addresses (nil or empty: the same as for http://).
    public var httpsHost: String?
    public var httpsPort: Int?
    /// With `.http`: a SOCKS proxy for the other protocols (FTP). With `.socks` the main host is the SOCKS proxy.
    public var socksHost: String?
    public var socksPort: Int?
    /// 4 or 5 (nil: 5). Version 4 is used as 4a, so the proxy looks up the server's name. Applies to FTP;
    /// web downloads go through macOS, which speaks SOCKS 5.
    public var socksVersion: Int?
    /// An FTP proxy that takes "USER name@server" (nil or empty: none). FTP goes through it instead of SOCKS.
    public var ftpHost: String?
    public var ftpPort: Int?
    /// A SOCKS proxy's login (SOCKS 5 user name and password; SOCKS 4a sends the user name only). The password is
    /// never saved with the settings: the app keeps it in the Keychain and fills it in.
    public var socksUser: String?
    public var socksPassword: String?

    enum CodingKeys: String, CodingKey {
        case kind, host, port, pacURL, exceptions, httpsHost, httpsPort, socksHost, socksPort, socksVersion, ftpHost, ftpPort, socksUser
    }

    /// The SOCKS login, when a user name is set.
    public var socksLogin: (user: String, password: String)? {
        guard let user = socksUser?.trimmingCharacters(in: .whitespaces), !user.isEmpty else { return nil }
        return (user, socksPassword ?? "")
    }

    public init(kind: Kind = .system, host: String = "", port: Int = 8080, pacURL: String = "", exceptions: [String] = ["localhost", "127.0.0.1", "*.local"]) {
        self.kind = kind
        self.host = host
        self.port = port
        self.pacURL = pacURL
        self.exceptions = exceptions
    }

    /// The `connectionProxyDictionary` for URLSession; nil means "use the system's".
    public var dictionary: [AnyHashable: Any]? {
        switch kind {
        case .system:
            return nil
        case .none:
            return [:]
        case .http:
            guard !host.isEmpty else { return nil }
            let secure = httpsHost.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            return ["HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port,
                    "HTTPSEnable": 1, "HTTPSProxy": secure ?? host, "HTTPSPort": secure != nil ? (httpsPort ?? port) : port,
                    "ExceptionsList": exceptions]
        case .socks:
            guard !host.isEmpty else { return nil }
            var d: [AnyHashable: Any] = ["SOCKSEnable": 1, "SOCKSProxy": host, "SOCKSPort": port, "ExceptionsList": exceptions]
            if let login = socksLogin {
                d[kCFStreamPropertySOCKSUser as String] = login.user
                d[kCFStreamPropertySOCKSPassword as String] = login.password
            }
            return d
        case .pac:
            guard let url = URL(string: pacURL), url.scheme != nil else { return nil }
            return ["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": url.absoluteString]
        }
    }
}

/// How an FTP download reaches its server.
public enum FTPRoute: Equatable, Sendable {
    case direct
    /// Through a SOCKS proxy (version 4a or 5): each connection is tunnelled to the server. `user`/`password`:
    /// the proxy's login, if it wants one.
    case socks(host: String, port: Int, version: Int, user: String? = nil, password: String? = nil)
    /// Through an FTP proxy: the control connection goes to the proxy, which is told the server in "USER name@server".
    case ftpProxy(host: String, port: Int)
}

extension ProxySettings {
    /// Whether a host skips the proxy: an exact name, "*.example.com" or ".example.com" (its subdomains), or a
    /// leading part of an address ("192.168." or "10.0.0.0/8" by its first parts).
    public func bypasses(_ host: String) -> Bool {
        let h = host.lowercased()
        return exceptions.contains { raw in
            let e = raw.trimmingCharacters(in: .whitespaces).lowercased()
            guard !e.isEmpty else { return false }
            if e.hasPrefix("*.") { return h.hasSuffix(String(e.dropFirst(1))) }
            if e.hasPrefix(".") { return h.hasSuffix(e) }
            if let slash = e.firstIndex(of: "/"), let bits = Int(e[e.index(after: slash)...]) {
                let parts = e[..<slash].split(separator: ".").prefix(max(0, min(4, bits / 8)))
                return !parts.isEmpty && h.split(separator: ".").starts(with: parts)
            }
            return h == e
        }
    }

    /// The way to an FTP server: the FTP proxy if one is set, else a SOCKS proxy, else directly (also for
    /// hosts in the exceptions). With `.system`, the Mac's own SOCKS or FTP proxy, from `system`.
    public func ftpRoute(for host: String, system: [String: Any]? = nil) -> FTPRoute {
        func clean(_ s: String?) -> String? { s.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0.trimmingCharacters(in: .whitespaces) } }
        switch kind {
        case .none, .pac:
            return .direct
        case .system:
            guard let system else { return .direct }
            let skip = (system["ExceptionsList"] as? [String]) ?? []
            if ProxySettings(kind: .system, exceptions: skip).bypasses(host) { return .direct }
            if (system["FTPEnable"] as? Int) == 1, let h = clean(system["FTPProxy"] as? String) {
                return .ftpProxy(host: h, port: system["FTPPort"] as? Int ?? 21)
            }
            if (system["SOCKSEnable"] as? Int) == 1, let h = clean(system["SOCKSProxy"] as? String) {
                return .socks(host: h, port: system["SOCKSPort"] as? Int ?? 1080, version: 5)
            }
            return .direct
        case .http, .socks:
            if bypasses(host) { return .direct }
            if let h = clean(ftpHost) { return .ftpProxy(host: h, port: ftpPort ?? 21) }
            let version = socksVersion == 4 ? 4 : 5
            let login = socksLogin
            if kind == .socks, let h = clean(self.host) {
                return .socks(host: h, port: port, version: version, user: login?.user, password: login?.password)
            }
            if kind == .http, let h = clean(socksHost) {
                return .socks(host: h, port: socksPort ?? 1080, version: version, user: login?.user, password: login?.password)
            }
            return .direct
        }
    }
}

/// "Use at most N connections per download from this site", for servers that refuse or throttle many connections.
public struct ServerConnectionRule: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    /// A host: "example.com" covers the site and its subdomains. A scheme or path is ignored.
    public var site: String
    public var maxConnections: Int

    public init(site: String, maxConnections: Int) {
        self.site = site
        self.maxConnections = maxConnections
    }

    var host: String {
        var text = site.trimmingCharacters(in: .whitespaces).lowercased()
        if let r = text.range(of: "://") { text = String(text[r.upperBound...]) }
        return String(text.split(separator: "/").first ?? "").split(separator: ":").first.map(String.init) ?? ""
    }

    /// The limit for a link: the rule for the closest matching site, if any.
    public static func limit(for url: URL, in rules: [ServerConnectionRule]) -> Int? {
        guard let host = url.host?.lowercased() else { return nil }
        return rules
            .filter { !$0.host.isEmpty && (host == $0.host || host.hasSuffix("." + $0.host)) }
            .max { $0.host.count < $1.host.count }
            .map { max(1, $0.maxConnections) }
    }
}
