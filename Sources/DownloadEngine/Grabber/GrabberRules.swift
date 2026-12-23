import Foundation

/// What the site grabber explores and which of the files it finds it picks. Every setting a template
/// fills in stays editable.
public struct GrabberRules: Codable, Hashable, Sendable {
    public var startURL: URL

    // MARK: Where to look

    /// Follow links on the start page's site with no level limit.
    public var wholeSite = false
    /// Link levels on the start page's site; 0 explores the start page only. Ignored with `wholeSite`.
    public var levelsThisSite = 1
    /// Link levels on other sites, counted from the first page off the site.
    public var levelsOtherSites = 0
    /// Explore only the start page's folder and the folders below it (on its own site).
    public var noParentFolders = false
    /// Treat every site in the start page's main domain (e.g. `docs.example.com` for `www.example.com`) as this site.
    public var allSitesInMainDomain = false
    /// Masks of pages to explore and not to explore, e.g. `*/docs/*,example.org*`. Empty explores all.
    public var includePages = ""
    public var excludePages = ""
    /// Pages never opened (sign-out links), e.g. `*logout*,*signout*`.
    public var logoutPages = "*logout*,*log-out*,*signout*,*sign-out*,*logoff*"
    /// Skip pages a browser would open as script popups.
    public var ignorePopups = false
    /// Respect the site's robots.txt for pages.
    public var obeyRobots = true
    /// Pages fetched at the same time, 1–10.
    public var pagesAtOnce = 4
    /// Seconds between two requests to the same server.
    public var politeDelay: Double = 0.25

    // MARK: Which files

    /// File name masks to pick and to leave out, e.g. `*.jpg,*.png`. Empty or `*` picks all.
    public var fileTypes = "*"
    public var excludeFileTypes = ""
    /// Address masks of files to pick and to leave out.
    public var includeFiles = ""
    public var excludeFiles = ""
    /// List only files on the explored site(s); others are left out without asking their servers.
    public var filesThisSiteOnly = false
    /// List a file only once when the same name and size turn up in different places.
    public var hideDuplicates = false
    /// Size bounds in bytes; a file of unknown size passes.
    public var minSize: Int64?
    public var maxSize: Int64?
    /// Ask each file's server for its size and type (needed for size bounds and for links without an extension).
    public var checkFiles = true
    /// Also pick the explored pages themselves (for saving the site for offline browsing).
    public var includePagesAsFiles = false

    public init(startURL: URL) { self.startURL = HTMLLinks.normalized(startURL) }

    /// Accepts an address typed without a scheme ("example.com/docs"), which means http.
    public static func startURL(from typed: String) -> URL? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        let withScheme = text.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*://", options: .regularExpression) == nil ? "http://" + text : text
        guard let url = URL(string: withScheme), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = url.host, !host.isEmpty else { return nil }
        return HTMLLinks.normalized(url)
    }
}

// MARK: - Masks

/// A comma-separated list of `*`/`?` masks, compared without regard to case.
public struct MaskList: Hashable, Sendable {
    public let masks: [String]

    public init(_ text: String) {
        masks = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
    }

    public var isEmpty: Bool { masks.isEmpty }
    public var matchesEverything: Bool { masks.isEmpty || masks.contains("*") }

    public func matches(_ text: String) -> Bool {
        let lower = text.lowercased()
        return masks.contains { Self.wildcard($0, lower) }
    }

    /// Matches an address by its whole text without the scheme ("host/path?query"), or by its path.
    public func matches(address url: URL) -> Bool {
        matches(Self.schemeless(url)) || matches(url.path)
    }

    static func schemeless(_ url: URL) -> String {
        let s = url.absoluteString
        guard let r = s.range(of: "://") else { return s }
        return String(s[r.upperBound...])
    }

    static func wildcard(_ pattern: String, _ text: String) -> Bool {
        let p = Array(pattern), t = Array(text)
        var pi = 0, ti = 0, star = -1, mark = 0
        while ti < t.count {
            if pi < p.count, p[pi] == "?" || p[pi] == t[ti] { pi += 1; ti += 1 }
            else if pi < p.count, p[pi] == "*" { star = pi; mark = ti; pi += 1 }
            else if star >= 0 { pi = star + 1; mark += 1; ti = mark }
            else { return false }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

// MARK: - Sites

/// Decides which addresses belong to the start page's site.
public struct SiteScope: Sendable {
    public let startHost: String
    public let startFolder: String
    public let mainDomain: String
    public let wholeMainDomain: Bool

    public init(rules: GrabberRules) {
        startHost = Self.siteHost(rules.startURL.host ?? "")
        let path = rules.startURL.path
        startFolder = rules.startURL.hasDirectoryPath ? (path.hasSuffix("/") ? path : path + "/")
            : (path as NSString).deletingLastPathComponent.appending("/").replacingOccurrences(of: "//", with: "/")
        mainDomain = Self.mainDomain(of: startHost)
        wholeMainDomain = rules.allSitesInMainDomain
    }

    /// The start page's own site: the same server name over http, https or ftp ("www." ignored).
    public func isStartSite(_ url: URL) -> Bool { Self.siteHost(url.host ?? "") == startHost }

    /// This site, or (with "all sites in the main domain") a site sharing the main domain.
    public func isThisSite(_ url: URL) -> Bool {
        isStartSite(url) || (wholeMainDomain && Self.mainDomain(of: Self.siteHost(url.host ?? "")) == mainDomain)
    }

    /// Inside the start page's folder (only meaningful on the start site).
    public func isInStartFolder(_ url: URL) -> Bool {
        let path = url.path.isEmpty ? "/" : url.path
        return (path.hasSuffix("/") ? path : path + "/").hasPrefix(startFolder) || path.hasPrefix(startFolder)
    }

    static func siteHost(_ host: String) -> String {
        let h = host.lowercased()
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }

    /// The registrable part of a server name: the last two labels, or three under common two-part endings
    /// like `co.uk`. Addresses by number are their own domain.
    public static func mainDomain(of host: String) -> String {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        guard labels.count > 2, !labels.allSatisfy({ Int($0) != nil }) else { return labels.joined(separator: ".") }
        let lastTwo = labels.suffix(2).joined(separator: ".")
        let secondLevel = ["co", "com", "net", "org", "gov", "edu", "ac", "or", "ne", "go", "gob", "nic", "mil"]
        if secondLevel.contains(labels[labels.count - 2]), labels.last!.count == 2 {
            return labels.suffix(3).joined(separator: ".")
        }
        return lastTwo
    }
}

// MARK: - File kinds

/// Named file filters and which links lead to pages.
public enum FileKinds {
    public struct Filter: Codable, Hashable, Sendable, Identifiable {
        public var id: String
        public var name: String
        public var masks: String
        public init(id: String = "own-" + UUID().uuidString.prefix(8).lowercased(), name: String, masks: String) {
            self.id = id; self.name = name; self.masks = masks
        }
    }

    static func masks(_ categoryID: String, adding extra: [String] = []) -> String {
        let exts = (Category.defaults.first { $0.id == categoryID }?.extensions ?? []) + extra
        return exts.map { "*." + $0 }.joined(separator: ",")
    }

    public static let filters: [Filter] = [
        Filter(id: "all", name: String(localized: "All Files"), masks: "*"),
        Filter(id: "images", name: String(localized: "Images"), masks: masks("images", adding: ["ico", "avif"])),
        Filter(id: "video", name: String(localized: "Video"), masks: masks("video", adding: ["3gp", "ogv"])),
        Filter(id: "audio", name: String(localized: "Audio"), masks: masks("music", adding: ["wma", "mid", "m4b"])),
        Filter(id: "programs", name: String(localized: "Programs"), masks: masks("programs", adding: ["bin", "sh", "command"])),
        Filter(id: "archives", name: String(localized: "Archives"), masks: masks("archives", adding: ["lz", "cab"])),
        Filter(id: "pdf", name: String(localized: "PDF"), masks: "*.pdf"),
        Filter(id: "documents", name: String(localized: "Documents"), masks: masks("documents")),
    ]

    /// Extensions of addresses that are (usually) web pages. A link without an extension may be either.
    public static let pageExtensions: Set<String> = ["html", "htm", "shtml", "shtm", "xhtml", "php", "php3", "php4", "phtml",
                                                     "asp", "aspx", "jsp", "jspx", "cfm", "cgi", "pl", "do", "action"]

    /// Extensions known to be files rather than pages.
    public static let knownFileExtensions: Set<String> = {
        var set = Set(Category.defaults.flatMap(\.extensions))
        set.formUnion(["css", "js", "mjs", "json", "xml", "ico", "avif", "woff", "woff2", "ttf", "otf", "eot", "ogv", "3gp",
                       "wma", "mid", "m4b", "bin", "cab", "lz", "swf", "m3u8", "mpd", "srt", "vtt", "md"])
        return set
    }()

    /// Whether a MIME type is a web page the explorer reads for links.
    public static func isPage(mimeType: String?) -> Bool {
        guard let mime = mimeType?.lowercased() else { return false }
        return mime.hasPrefix("text/html") || mime.hasPrefix("application/xhtml")
    }

    public enum Guess { case page, file, unknown }

    /// A first guess from the address alone. `unknown` (no extension, or a script page with a query) needs the server's answer.
    public static func guess(_ url: URL) -> Guess {
        if url.scheme?.lowercased() == "ftp" { return url.hasDirectoryPath ? .unknown : .file }
        let ext = url.pathExtension.lowercased()
        if url.hasDirectoryPath || ext.isEmpty { return .unknown }
        if ["html", "htm", "shtml", "shtm", "xhtml"].contains(ext) { return .page }
        if pageExtensions.contains(ext) { return .unknown }   // download.php?id=3 can be a file
        if knownFileExtensions.contains(ext) { return .file }
        return .unknown
    }
}
