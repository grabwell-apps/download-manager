import Foundation

/// A file the grabber found.
public struct GrabberFile: Codable, Hashable, Sendable, Identifiable {
    public var id: String { url.absoluteString }
    public var url: URL
    /// The page it was found on (the referrer when downloading).
    public var foundOn: URL
    /// The link's text, used as the description.
    public var text: String
    /// Link level of the page it was found on (0 = the start page).
    public var level: Int
    public var fileName: String
    public var size: Int64?
    public var mimeType: String?
    /// An explored web page rather than a linked file (listed for saving a site for offline browsing).
    public var isPage: Bool
    /// Matches the file filters, so it starts out checked.
    public var matches: Bool
    /// Why it doesn't match, or why checking it failed.
    public var note: String?
    /// The server's version marks, to tell later whether it changed.
    public var etag: String?
    public var lastModified: String?
}

/// A web page the grabber explored or tried to.
public struct GrabberPage: Codable, Hashable, Sendable, Identifiable {
    public var id: String { url.absoluteString }
    public enum State: String, Codable, Sendable { case explored, failed, blockedByRobots }
    public var url: URL
    public var level: Int
    public var state: State
    public var note: String?
    public var links: Int
}

public struct GrabberStats: Codable, Hashable, Sendable {
    public var pagesExplored = 0
    public var pagesFailed = 0
    public var pagesQueued = 0
    public var filesFound = 0
    public var filesChecked = 0
    public var filesMatching = 0
    public var duplicatesHidden = 0
    public init() {}
}

/// Explores a site from its start page and lists the files it links to, applying `GrabberRules`.
/// Reads pages without running their scripts; scans script text for quoted addresses instead.
/// Cancel the task running `run` to stop.
public actor SiteExplorer {
    public enum Event: Sendable {
        case page(GrabberPage)
        case file(GrabberFile)
        case stats(GrabberStats)
    }

    public let rules: GrabberRules
    private let scope: SiteScope
    private let session: URLSession
    private let headers: [String: String]
    private let agentName: String
    private let pageLimit = 8 << 20

    private var pending: [PageJob] = []
    private var probes: [FileJob] = []
    private var seenPages: Set<String> = []
    private var seenFiles: Set<String> = []
    private var nameAndSize: Set<String> = []
    private var robots: [String: Task<RobotsRules, Never>] = [:]
    private var nextSlot: [String: Date] = [:]
    private var robotDelay: [String: Double] = [:]
    private(set) var pages: [GrabberPage] = []
    private(set) var files: [GrabberFile] = []
    private(set) var stats = GrabberStats()
    private var onEvent: (@Sendable (Event) -> Void)?

    private let fileTypes, excludeFileTypes, includeFiles, excludeFiles, includePages, excludePages, logoutPages: MaskList

    struct PageJob: Sendable { var url: URL; var level: Int; var offSite: Int; var referrer: URL? }
    struct FileJob: Sendable { var file: GrabberFile; var mayBePage: Bool }

    public init(rules: GrabberRules, session: URLSession = .inMemory, headers: [String: String] = [:], agentName: String = Branding.appName) {
        self.rules = rules
        self.scope = SiteScope(rules: rules)
        self.session = session
        self.headers = headers
        self.agentName = agentName
        fileTypes = MaskList(rules.fileTypes)
        excludeFileTypes = MaskList(rules.excludeFileTypes)
        includeFiles = MaskList(rules.includeFiles)
        excludeFiles = MaskList(rules.excludeFiles)
        includePages = MaskList(rules.includePages)
        excludePages = MaskList(rules.excludePages)
        logoutPages = MaskList(rules.logoutPages)
    }

    public struct Result: Sendable {
        public var pages: [GrabberPage]
        public var files: [GrabberFile]
        public var stats: GrabberStats
        public var stopped: Bool
    }

    /// Explores until there is nothing left or the task is cancelled.
    @discardableResult
    public func run(_ onEvent: (@Sendable (Event) -> Void)? = nil) async -> Result {
        self.onEvent = onEvent
        let start = rules.startURL
        seenPages.insert(start.absoluteString)
        pending.append(PageJob(url: start, level: 0, offSite: scope.isThisSite(start) ? 0 : 1, referrer: nil))
        stats.pagesQueued = 1
        let width = max(1, min(10, rules.pagesAtOnce))

        await withTaskGroup(of: Bool.self) { group in
            var runningPages = 0, runningProbes = 0
            func launch() {
                while runningPages < width, !pending.isEmpty, !Task.isCancelled {
                    let job = pending.removeFirst()
                    runningPages += 1
                    group.addTask { await self.explore(job); return true }
                }
                while runningProbes < width, !probes.isEmpty, !Task.isCancelled {
                    let job = probes.removeFirst()
                    runningProbes += 1
                    group.addTask { await self.check(job); return false }
                }
            }
            launch()
            while let wasPage = await group.next() {
                if wasPage { runningPages -= 1 } else { runningProbes -= 1 }
                if Task.isCancelled { group.cancelAll(); continue }
                launch()
            }
        }
        let stopped = Task.isCancelled
        emit(.stats(stats))
        return Result(pages: pages, files: files, stats: stats, stopped: stopped)
    }

    // MARK: - Pages

    private func explore(_ job: PageJob) async {
        let host = job.url.host ?? ""
        if rules.obeyRobots, !(await robotsRules(for: job.url).allows(job.url)) {
            record(GrabberPage(url: job.url, level: job.level, state: .blockedByRobots, note: String(localized: "The site's robots.txt asks crawlers not to open it."), links: 0))
            return
        }
        await waitTurn(host)
        if Task.isCancelled { return }
        var request = URLRequest(url: job.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        prepare(&request, referrer: job.referrer)
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard (200...299).contains(http.statusCode) else {
                bytes.task.cancel()
                record(GrabberPage(url: job.url, level: job.level, state: .failed, note: Self.statusText(http.statusCode), links: 0))
                return
            }
            let mime = http.mimeType
            if !FileKinds.isPage(mimeType: mime) {
                // Not a page after all: it's a file linked from the page before.
                bytes.task.cancel()
                stats.pagesQueued -= 1
                let facts = ResponseFacts(status: http.statusCode, headers: Self.headerMap(http))
                var file = makeFile(job.url, foundOn: job.referrer ?? job.url, text: "", level: max(0, job.level - 1))
                file.fileName = FileNaming.choose(suggested: facts.suggestedName, url: http.url ?? job.url, mimeType: facts.mimeType)
                file.mimeType = mime
                file.size = http.expectedContentLength > 0 ? http.expectedContentLength : nil
                if seenFiles.insert(job.url.absoluteString).inserted { finish(file, checked: true) }
                return
            }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count >= pageLimit { bytes.task.cancel(); break }
            }
            let finalURL = HTMLLinks.normalized(http.url ?? job.url)
            let html = Self.decode(data, charset: http.textEncodingName)
            let links = HTMLLinks.extract(html, base: finalURL)
            record(GrabberPage(url: job.url, level: job.level, state: .explored, note: nil, links: links.count))
            if rules.includePagesAsFiles {
                var page = makeFile(job.url, foundOn: job.referrer ?? job.url, text: Self.title(html), level: job.level)
                page.isPage = true
                page.mimeType = mime
                page.size = Int64(data.count)
                page.fileName = Self.pageFileName(finalURL)
                page.matches = true
                if seenFiles.insert(job.url.absoluteString).inserted { add(page) }
            }
            for link in links { follow(link, from: job, page: finalURL) }
        } catch {
            if Task.isCancelled { return }
            record(GrabberPage(url: job.url, level: job.level, state: .failed, note: error.localizedDescription, links: 0))
        }
    }

    private func follow(_ link: PageLink, from parent: PageJob, page: URL) {
        let url = link.url
        if logoutPages.matches(address: url) { return }
        if link.role == .popup, rules.ignorePopups { return }
        let guess = link.role == .resource ? FileKinds.Guess.file : FileKinds.guess(url)
        if guess == .file { offerFile(url, foundOn: page, text: link.text, level: parent.level, mayBePage: false); return }

        // A page, or an address that may be either.
        let thisSite = scope.isThisSite(url)
        let level = parent.level + 1
        let offSite = thisSite ? 0 : parent.offSite + 1
        var explore = url.scheme != "ftp"
        if thisSite {
            explore = explore && (rules.wholeSite || level <= rules.levelsThisSite)
            if rules.noParentFolders, scope.isStartSite(url), !scope.isInStartFolder(url) { explore = false }
        } else {
            explore = explore && offSite <= rules.levelsOtherSites
        }
        if !includePages.isEmpty, !includePages.matches(address: url) { explore = false }
        if excludePages.matches(address: url) { explore = false }

        if explore {
            if seenPages.insert(url.absoluteString).inserted {
                pending.append(PageJob(url: url, level: level, offSite: offSite, referrer: page))
                stats.pagesQueued += 1
            }
        } else if guess == .unknown, link.role != .script, Self.mightBeFile(url) {
            // Not explored, but a link like download.php?id=3 may be a file: the server's answer decides.
            offerFile(url, foundOn: page, text: link.text, level: parent.level, mayBePage: true)
        }
    }

    /// A script page with a query, or a folder-less address with one, is worth asking about.
    static func mightBeFile(_ url: URL) -> Bool {
        url.query != nil || FileKinds.pageExtensions.contains(url.pathExtension.lowercased())
    }

    // MARK: - Files

    private func offerFile(_ url: URL, foundOn: URL, text: String, level: Int, mayBePage: Bool) {
        let thisSite = scope.isThisSite(url)
        if rules.filesThisSiteOnly, !thisSite { return }
        guard !seenPages.contains(url.absoluteString), seenFiles.insert(url.absoluteString).inserted else { return }
        let file = makeFile(url, foundOn: foundOn, text: text, level: level)
        // Ask the server only when its answer can change the outcome.
        let nameDecides = !(file.fileName as NSString).pathExtension.isEmpty && !mayBePage
        if nameDecides, filterNote(file) != nil { finish(file, checked: false); return }
        if rules.checkFiles || mayBePage {
            probes.append(FileJob(file: file, mayBePage: mayBePage))
        } else {
            finish(file, checked: false)
        }
    }

    private func check(_ job: FileJob) async {
        var file = job.file
        await waitTurn(file.url.host ?? "")
        if Task.isCancelled { return }
        do {
            let info = try await LinkProbe.probe(file.url, headers: SiteCookies.headers(headers, for: file.url, start: rules.startURL), referrer: file.foundOn.absoluteString, session: session)
            if job.mayBePage, FileKinds.isPage(mimeType: info.mimeType) { seenFiles.remove(file.url.absoluteString); return }
            file.fileName = info.fileName
            file.size = info.size
            file.mimeType = info.mimeType
            file.etag = info.etag
            file.lastModified = info.lastModified
            finish(file, checked: true)
            // A saved copy of a page needs what its stylesheets use (backgrounds, fonts) too.
            if rules.includePagesAsFiles, Self.isStylesheet(file), files.last?.url == file.url, files.last?.matches == true {
                await followStylesheet(file)
            }
        } catch {
            if Task.isCancelled { return }
            if job.mayBePage { seenFiles.remove(file.url.absoluteString); return }
            file.note = (error as NSError).domain == "LinkProbe" ? Self.statusText((error as NSError).code) : error.localizedDescription
            file.matches = false
            stats.filesChecked += 1
            add(file)
        }
    }

    static func isStylesheet(_ file: GrabberFile) -> Bool {
        file.url.pathExtension.lowercased() == "css" || (file.mimeType?.lowercased().hasPrefix("text/css") ?? false)
    }

    private func followStylesheet(_ file: GrabberFile) async {
        await waitTurn(file.url.host ?? "")
        if Task.isCancelled { return }
        var request = URLRequest(url: file.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        prepare(&request, referrer: file.foundOn)
        guard let (data, response) = try? await session.data(for: request), data.count < 4 << 20,
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
        let css = Self.decode(data, charset: http.textEncodingName)
        for raw in HTMLLinks.cssURLs(css) {
            if let url = HTMLLinks.resolve(raw, against: file.url) {
                offerFile(url, foundOn: file.url, text: "", level: file.level, mayBePage: false)
            }
        }
    }

    private func finish(_ file: GrabberFile, checked: Bool) {
        var file = file
        if checked { stats.filesChecked += 1 }
        if rules.hideDuplicates, let size = file.size {
            let key = file.fileName.lowercased() + "\u{1}" + String(size)
            if !nameAndSize.insert(key).inserted { stats.duplicatesHidden += 1; emit(.stats(stats)); return }
        }
        file.note = filterNote(file)
        file.matches = file.note == nil
        add(file)
    }

    /// Why a file doesn't match the file filters, or nil when it does.
    func filterNote(_ file: GrabberFile) -> String? {
        if !fileTypes.matchesEverything, !fileTypes.matches(file.fileName) { return String(localized: "Not one of the chosen file types") }
        if excludeFileTypes.matches(file.fileName) { return String(localized: "An excluded file type") }
        if !includeFiles.isEmpty, !includeFiles.matches(address: file.url) { return String(localized: "Not in the chosen locations") }
        if excludeFiles.matches(address: file.url) { return String(localized: "In an excluded location") }
        if let size = file.size {
            if let min = rules.minSize, size < min { return String(localized: "Smaller than the minimum size") }
            if let max = rules.maxSize, size > max { return String(localized: "Larger than the maximum size") }
        }
        return nil
    }

    private func makeFile(_ url: URL, foundOn: URL, text: String, level: Int) -> GrabberFile {
        GrabberFile(url: url, foundOn: foundOn, text: text, level: level,
                    fileName: FileNaming.name(fromURL: url) ?? FileNaming.choose(suggested: nil, url: url, mimeType: nil),
                    size: nil, mimeType: nil, isPage: false, matches: false, note: nil)
    }

    private func add(_ file: GrabberFile) {
        files.append(file)
        stats.filesFound += 1
        if file.matches { stats.filesMatching += 1 }
        emit(.file(file))
        emit(.stats(stats))
    }

    private func record(_ page: GrabberPage) {
        pages.append(page)
        if page.state == .explored { stats.pagesExplored += 1 } else { stats.pagesFailed += 1 }
        emit(.page(page))
        emit(.stats(stats))
    }

    private func emit(_ event: Event) { onEvent?(event) }

    // MARK: - Manners

    private func prepare(_ request: inout URLRequest, referrer: URL?) {
        if let referrer { request.setValue(referrer.absoluteString, forHTTPHeaderField: "Referer") }
        let headers = SiteCookies.headers(headers, for: request.url ?? rules.startURL, start: rules.startURL)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        if !headers.keys.contains(where: { $0.lowercased() == "user-agent" }), let agent = DownloadTask.userAgent {
            request.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
    }

    /// Spaces requests to one server by the politeness delay (or the site's Crawl-delay, if longer).
    private func waitTurn(_ host: String) async {
        let gap = max(rules.politeDelay, robotDelay[host] ?? 0)
        guard gap > 0 else { return }
        let now = Date()
        let slot = max(now, nextSlot[host] ?? now)
        nextSlot[host] = slot.addingTimeInterval(gap)
        let wait = slot.timeIntervalSince(now)
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
    }

    private func robotsRules(for url: URL) async -> RobotsRules {
        guard let scheme = url.scheme, let host = url.host else { return .allowAll }
        let key = scheme + "://" + host + (url.port.map { ":\($0)" } ?? "")
        if let task = robots[key] { return await task.value }
        let session = session, agent = agentName
        let headers = SiteCookies.headers(headers, for: url, start: rules.startURL)
        let task = Task<RobotsRules, Never> {
            guard let robotsURL = URL(string: key + "/robots.txt") else { return .allowAll }
            var request = URLRequest(url: robotsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            if let ua = DownloadTask.userAgent { request.setValue(ua, forHTTPHeaderField: "User-Agent") }
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse, http.statusCode == 200 else { return .allowAll }
            return RobotsRules(String(decoding: data.prefix(512 * 1024), as: UTF8.self), agent: agent)
        }
        robots[key] = task
        let rules = await task.value
        if let delay = rules.crawlDelay { robotDelay[host] = min(delay, 30) }
        return rules
    }

    // MARK: - Helpers

    /// A saved page's name: `index.html` for a folder address, else its last part with `.html` added when it has no page extension.
    static func pageFileName(_ url: URL) -> String {
        if url.hasDirectoryPath || url.path.isEmpty { return "index.html" }
        var name = FileNaming.name(fromURL: url) ?? "index"
        // list.php?page=2 and list.php?page=3 are different pages.
        if let query = url.query, !query.isEmpty {
            let text = FileNaming.sanitize(query.removingPercentEncoding ?? query) ?? ""
            name += "_" + (text.count > 60 ? String(text.prefix(48)) + "-" + String(stableHash(query), radix: 36) : text)
        }
        let ext = (name as NSString).pathExtension.lowercased()
        return ["html", "htm", "shtml", "xhtml"].contains(ext) ? name : name + ".html"
    }

    /// FNV-1a: the same text gives the same number in every run (unlike `hashValue`).
    static func stableHash(_ text: String) -> UInt32 {
        text.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
    }

    static func statusText(_ code: Int) -> String {
        switch code {
        case 404, 410: return String(localized: "Not Found")
        case 401, 403: return String(localized: "Forbidden")
        default: return String(localized: "Error \(code)")
        }
    }

    static func headerMap(_ http: HTTPURLResponse) -> [String: String] {
        http.allHeaderFields.reduce(into: [String: String]()) { $0["\($1.key)"] = "\($1.value)" }
    }

    static func decode(_ data: Data, charset: String?) -> String {
        if let charset {
            let cf = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if cf != kCFStringEncodingInvalidId,
               let s = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))) {
                return s
            }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    static func title(_ html: String) -> String {
        guard let open = html.range(of: "<title", options: .caseInsensitive),
              let gt = html[open.upperBound...].firstIndex(of: ">"),
              let close = html[gt...].range(of: "</title", options: .caseInsensitive) else { return "" }
        return HTMLLinks.plainText(String(html[html.index(after: gt)..<close.lowerBound]))
    }
}
