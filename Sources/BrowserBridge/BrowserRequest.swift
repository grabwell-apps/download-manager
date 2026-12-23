import DownloadEngine
import Foundation

/// A message from the browser extension, as JSON. Every field except `type` is optional so
/// older and newer extensions keep working with each other.
public struct BrowserRequest: Codable, Equatable, Sendable {
    /// "ping" (is the app there?) or "download".
    public var type: String
    /// For downloads: "link" (one link the user chose), "links" (several, user picks in the app),
    /// "capture" (a download the browser started), or "media".
    public var kind: String?
    public var items: [Link]?
    public var pageURL: String?
    public var pageTitle: String?
    public var userAgent: String?
    /// e.g. "chrome", "firefox"; shown in the app and used to pick the right wording.
    public var browser: String?
    public var extensionVersion: String?
    /// For videos: the quality picked in the browser's player menu. Missing: the app's setting decides.
    public var quality: Quality?
    /// Only from the app's own command-line tool (never passed on from a browser): where and how to download,
    /// or (with `type` "command") a queue to start.
    public var command: Command?

    public struct Command: Codable, Equatable, Sendable {
        /// An absolute folder to save into.
        public var folder: String?
        /// "ask" (the start window, as for a browser link), "now" (no questions) or "later" (add without starting).
        public var start: String?
        /// A queue's name; missing is the main queue.
        public var queue: String?
        /// Quit the app once these downloads have finished.
        public var quitWhenDone: Bool?
        /// With `type` "command": the queue to start ("" for the main queue).
        public var startQueue: String?
        /// With `type` "command": "pauseAll" or "resumeAll".
        public var action: String?

        public init(folder: String? = nil, start: String? = nil, queue: String? = nil, quitWhenDone: Bool? = nil,
                    startQueue: String? = nil, action: String? = nil) {
            self.folder = folder
            self.start = start
            self.queue = queue
            self.quitWhenDone = quitWhenDone
            self.startQueue = startQueue
            self.action = action
        }
    }

    public struct Quality: Codable, Equatable, Sendable {
        /// Nearest video height (e.g. 720); nil is the best.
        public var height: Int?
        public var audioOnly: Bool?
        /// "Other qualities…": show the app's full list.
        public var ask: Bool?

        public init(height: Int? = nil, audioOnly: Bool? = nil, ask: Bool? = nil) {
            self.height = height
            self.audioOnly = audioOnly
            self.ask = ask
        }
    }

    public struct Link: Codable, Equatable, Sendable {
        public var url: String
        public var fileName: String?
        public var referrer: String?
        /// "name=value; name2=value2" for this link's site.
        public var cookies: String?
        /// The link's text on the page.
        public var text: String?
        public var size: Int64?
        public var mime: String?
        /// A picture shown on the page (Download All Links), not a link.
        public var image: Bool?

        public init(url: String, fileName: String? = nil, referrer: String? = nil, cookies: String? = nil,
                    text: String? = nil, size: Int64? = nil, mime: String? = nil, image: Bool? = nil) {
            self.url = url
            self.fileName = fileName
            self.referrer = referrer
            self.cookies = cookies
            self.text = text
            self.size = size
            self.mime = mime
            self.image = image
        }
    }

    public init(type: String, kind: String? = nil, items: [Link]? = nil, pageURL: String? = nil,
                pageTitle: String? = nil, userAgent: String? = nil, browser: String? = nil) {
        self.type = type
        self.kind = kind
        self.items = items
        self.pageURL = pageURL
        self.pageTitle = pageTitle
        self.userAgent = userAgent
        self.browser = browser
    }
}

/// A link the app accepted from a browser: checked, de-duplicated, with request headers ready.
public struct IncomingLink: Hashable, Identifiable, Sendable {
    public var id: URL { url }
    public var url: URL
    public var fileName: String?
    public var referrer: String?
    public var headers: [String: String]
    public var text: String?
    public var size: Int64?
    /// A picture shown on the page rather than a link to something.
    public var isPageImage = false

    public init(url: URL, fileName: String? = nil, referrer: String? = nil, headers: [String: String] = [:],
                text: String? = nil, size: Int64? = nil, isPageImage: Bool = false) {
        self.url = url
        self.fileName = fileName
        self.referrer = referrer
        self.headers = headers
        self.text = text
        self.size = size
        self.isPageImage = isPageImage
    }

    /// What to show in a list: the file name if known, else the name in the address, else the address.
    public var displayName: String { fileName ?? FileNaming.name(fromURL: url) ?? url.absoluteString }
}

/// A browser request after validation.
public struct IncomingBatch: Identifiable, Sendable {
    public let id = UUID()
    public var kind: String
    public var links: [IncomingLink]
    public var pageTitle: String?
    public var pageURL: String?
    public var browser: String?
    public var quality: BrowserRequest.Quality?

    /// Most links one request may carry; the rest are dropped.
    public static let maxLinks = 5000

    /// Links from somewhere other than a browser (pasted text, an imported list): web addresses only, once each.
    public init?(kind: String, urls: [URL], title: String? = nil) {
        var seen = Set<URL>()
        let links = urls.filter { DownloadItem.schemes.contains($0.scheme?.lowercased() ?? "") && $0.host != nil && seen.insert($0).inserted }
            .prefix(Self.maxLinks).map { IncomingLink(url: $0) }
        guard !links.isEmpty else { return nil }
        self.kind = kind
        self.links = Array(links)
        pageTitle = title
    }

    /// Keeps only http(s) links, drops duplicates and anything that could inject headers.
    /// Returns nil when nothing usable is left.
    public init?(_ request: BrowserRequest) {
        guard request.type == "download" else { return nil }
        let userAgent = request.userAgent.flatMap(Self.headerValue)
        var seen = Set<URL>()
        var links: [IncomingLink] = []
        for item in request.items ?? [] {
            guard links.count < Self.maxLinks,
                  let url = URL(string: item.url.trimmingCharacters(in: .whitespacesAndNewlines)),
                  DownloadItem.schemes.contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false,
                  seen.insert(url).inserted else { continue }
            var headers: [String: String] = [:]
            if let userAgent { headers["User-Agent"] = userAgent }
            if let cookies = item.cookies.flatMap(Self.headerValue) { headers["Cookie"] = cookies }
            let referrer = item.referrer.flatMap(Self.headerValue).flatMap { ref in
                URL(string: ref).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? ref : nil }
            }
            links.append(IncomingLink(url: url, fileName: item.fileName.flatMap { FileNaming.sanitize($0) },
                                      referrer: referrer, headers: headers,
                                      text: item.text.map { String($0.prefix(300)) }, size: item.size.flatMap { $0 > 0 ? $0 : nil },
                                      isPageImage: item.image == true))
        }
        guard !links.isEmpty else { return nil }
        kind = request.kind ?? "link"
        self.links = links
        pageTitle = request.pageTitle.map { String($0.prefix(300)) }
        pageURL = request.pageURL
        browser = request.browser
        quality = request.quality.map { q in
            BrowserRequest.Quality(height: q.height.map { min(max($0, 1), 10_000) }, audioOnly: q.audioOnly, ask: q.ask)
        }
    }

    /// A header value with no line breaks or other control characters, or nil.
    static func headerValue(_ s: String) -> String? {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 16_384,
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        return trimmed
    }
}

/// Sites whose downloads stay in the browser: the app's Settings › Browsers list, which the browser helper
/// also reads (from the app's settings) so it can turn those downloads back at once.
public enum CaptureExceptions {
    public static let defaultsKey = "browserExceptions"

    public static func load(_ defaults: UserDefaults? = UserDefaults(suiteName: Branding.bundleID)) -> [String] {
        defaults?.stringArray(forKey: defaultsKey) ?? []
    }

    /// "https://www.Example.com/x" → "example.com"; nil for something that isn't a site.
    public static func site(_ text: String) -> String? {
        var s = text.trimmingCharacters(in: .whitespaces).lowercased()
        if let r = s.range(of: "://") { s = String(s[r.upperBound...]) }
        s = String(s.split(separator: "/").first ?? "")
        s = String(s.split(separator: ":").first ?? "")
        if s.hasPrefix("*.") { s.removeFirst(2) }
        if s.hasPrefix("www.") { s.removeFirst(4) }
        return s.contains(".") || s == "localhost" ? s : nil
    }

    public static func covers(_ host: String?, sites: [String]) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return sites.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// A line with a `*` (other than a leading "*.") is an address pattern rather than a site.
    public static func isPattern(_ text: String) -> Bool {
        let s = text.trimmingCharacters(in: .whitespaces)
        return s.contains("*") && !(s.hasPrefix("*.") && !s.dropFirst(2).contains("*"))
    }

    /// One line of the list as kept: a site's name, or a pattern as typed. Nil for neither.
    public static func entry(_ text: String) -> String? {
        let s = text.trimmingCharacters(in: .whitespaces)
        return isPattern(s) ? s : site(s)
    }

    /// `*` is any run of characters; case is ignored; a pattern without a scheme also matches the address without one.
    public static func matches(_ address: String, pattern: String) -> Bool {
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard let re = try? NSRegularExpression(pattern: "^" + parts.joined(separator: ".*") + "$", options: [.caseInsensitive]) else { return false }
        func test(_ s: String) -> Bool { re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        if test(address) { return true }
        guard !pattern.contains("://"), let r = address.range(of: "://") else { return false }
        return test(String(address[r.upperBound...]))
    }

    /// An address on a listed site, or matching a listed pattern.
    public static func lists(_ address: String?, entries: [String]) -> Bool {
        guard let address, !address.isEmpty else { return false }
        return covers(URL(string: address)?.host, sites: entries.filter { !isPattern($0) })
            || entries.filter(isPattern).contains { matches(address, pattern: $0) }
    }

    /// A pattern for one download's address: the same file whatever its query ("https://example.com/get.php*").
    public static func pattern(for url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.query = nil
        parts?.fragment = nil
        parts?.user = nil
        parts?.password = nil
        return (parts?.string ?? url.absoluteString) + "*"
    }

    /// A download the browser started (kind "capture") from one of these sites or addresses, by its address or its page.
    public static func keepsInBrowser(_ request: BrowserRequest, sites: [String]) -> Bool {
        guard request.kind == "capture", !sites.isEmpty else { return false }
        return (request.items ?? []).contains { item in lists(item.url, entries: sites) || lists(item.referrer, entries: sites) }
    }
}

/// Links the app handed back to the browser ("Let the Browser Download It"): the next capture of the same
/// address within a few minutes is left to the browser once. Shared through the app's settings, like
/// `CaptureExceptions`, so the browser helper sees it.
public enum BrowserPass {
    public static let defaultsKey = "browserPassOnce"
    static let lifetime: TimeInterval = 300

    public static func allow(_ url: URL, defaults: UserDefaults = .standard, now: Date = Date()) {
        var list = fresh(defaults, now: now)
        list[url.absoluteString] = now.timeIntervalSince1970
        defaults.set(list, forKey: defaultsKey)
    }

    /// True (and used up) when a captured download is one the app handed back.
    public static func takes(_ request: BrowserRequest, defaults: UserDefaults? = UserDefaults(suiteName: Branding.bundleID),
                             now: Date = Date()) -> Bool {
        guard request.kind == "capture", let defaults else { return false }
        var list = fresh(defaults, now: now)
        guard let hit = (request.items ?? []).first(where: { list[$0.url] != nil }) else { return false }
        list[hit.url] = nil
        defaults.set(list, forKey: defaultsKey)
        return true
    }

    /// A link the browser was downloading as a page itself (saving an .html), where a page is the right answer.
    public static func looksLikePage(_ link: IncomingLink) -> Bool {
        let ext = ((link.fileName ?? link.url.lastPathComponent) as NSString).pathExtension.lowercased()
        return ["htm", "html", "xhtml", "shtml", "mht", "mhtml"].contains(ext)
    }

    static func fresh(_ defaults: UserDefaults, now: Date) -> [String: Double] {
        (defaults.dictionary(forKey: defaultsKey) as? [String: Double] ?? [:]).filter { now.timeIntervalSince1970 - $0.value < lifetime }
    }
}

/// The proxy a browser uses, for trying a taken-over download again the browser's way when it can't connect.
/// Safari and the Chromium browsers use the Mac's settings; Firefox can have its own (Settings › Network
/// Settings), read from its default profile's prefs.js. Only the proxy preferences are read.
public enum BrowserProxy {
    public static func settings(for browser: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ProxySettings? {
        guard let browser, !browser.isEmpty else { return nil }
        guard browser == "firefox" else { return ProxySettings(kind: .system) }
        let root = home.appendingPathComponent("Library/Application Support/Firefox", isDirectory: true)
        guard let profile = defaultProfile(in: root),
              let text = try? String(contentsOf: profile.appendingPathComponent("prefs.js"), encoding: .utf8) else { return nil }
        return firefox(prefs: text)
    }

    /// The profile Firefox opens: the install's default, else the one marked Default=1, else the only one.
    static func defaultProfile(in root: URL) -> URL? {
        guard let ini = try? String(contentsOf: root.appendingPathComponent("profiles.ini"), encoding: .utf8) else { return nil }
        var sections: [(name: String, values: [String: String])] = []
        for raw in ini.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("["), line.hasSuffix("]") { sections.append((String(line.dropFirst().dropLast()), [:])) }
            else if let eq = line.firstIndex(of: "="), !sections.isEmpty {
                sections[sections.count - 1].values[String(line[..<eq])] = String(line[line.index(after: eq)...])
            }
        }
        func url(_ path: String, relative: Bool) -> URL { relative ? root.appendingPathComponent(path, isDirectory: true) : URL(fileURLWithPath: path, isDirectory: true) }
        if let install = sections.first(where: { $0.name.hasPrefix("Install") }), let path = install.values["Default"] {
            return url(path, relative: !path.hasPrefix("/"))
        }
        let profiles = sections.filter { $0.name.hasPrefix("Profile") }
        guard let chosen = profiles.first(where: { $0.values["Default"] == "1" }) ?? (profiles.count == 1 ? profiles.first : nil),
              let path = chosen.values["Path"] else { return nil }
        return url(path, relative: chosen.values["IsRelative"] != "0")
    }

    /// Firefox's network.proxy.* preferences as our settings; nil for "auto-detect" (which can't be copied).
    static func firefox(prefs: String) -> ProxySettings? {
        var values: [String: String] = [:]
        let pattern = #/user_pref\("(network\.proxy\.[a-z_]+)",\s*(.+?)\);/#
        for match in prefs.matches(of: pattern) {
            values[String(match.1)] = String(match.2).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        }
        func text(_ key: String) -> String? { values[key].flatMap { $0.isEmpty ? nil : $0 } }
        func number(_ key: String) -> Int? { values[key].flatMap { Int($0) } }
        let exceptions = (text("network.proxy.no_proxies_on") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        switch number("network.proxy.type") ?? 5 {
        case 0:
            return ProxySettings(kind: .none)
        case 1:
            let shared = values["network.proxy.share_proxy_settings"] == "true"
            if let http = text("network.proxy.http") {
                var p = ProxySettings(kind: .http, host: http, port: number("network.proxy.http_port") ?? 80, exceptions: exceptions)
                if !shared, let ssl = text("network.proxy.ssl"), ssl != http || number("network.proxy.ssl_port") != p.port {
                    p.httpsHost = ssl
                    p.httpsPort = number("network.proxy.ssl_port")
                }
                if !shared, let socks = text("network.proxy.socks") {
                    p.socksHost = socks
                    p.socksPort = number("network.proxy.socks_port")
                    p.socksVersion = number("network.proxy.socks_version") == 4 ? 4 : nil
                }
                return p
            }
            if let socks = text("network.proxy.socks") {
                var p = ProxySettings(kind: .socks, host: socks, port: number("network.proxy.socks_port") ?? 1080, exceptions: exceptions)
                p.socksVersion = number("network.proxy.socks_version") == 4 ? 4 : nil
                return p
            }
            return ProxySettings(kind: .none)
        case 2:
            guard let pac = text("network.proxy.autoconfig_url") else { return nil }
            return ProxySettings(kind: .pac, pacURL: pac)
        case 4:
            return nil
        default:
            return ProxySettings(kind: .system)
        }
    }
}
