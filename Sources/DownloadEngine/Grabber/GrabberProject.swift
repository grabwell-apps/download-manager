import Foundation

/// A saved site grabber project: its settings, and what its last exploration found.
public struct GrabberProject: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var rules: GrabberRules
    public var saving: GrabberSaving
    /// The template it started from (a built-in id or a saved template's name).
    public var template: String?
    /// Sign in on the site in a browser window before exploring (its cookies are kept in memory only).
    public var manualLogin: Bool?
    public var dateCreated: Date
    public var lastExplored: Date?
    public var lastStats: GrabberStats?
    /// The files the last exploration found.
    public var files: [GrabberFile]?
    /// Files the user checked (ids); nil means the ones matching the filters.
    public var checked: [String]?
    /// The list entry of its latest download.
    public var groupID: UUID?
    /// When it runs by itself.
    public var schedule: GrabberSchedule?
    /// Save names the user gave files (by address), kept when the site is explored again.
    public var renames: [String: String]?

    public init(id: UUID = UUID(), name: String, rules: GrabberRules, saving: GrabberSaving, dateCreated: Date = Date()) {
        self.id = id; self.name = name; self.rules = rules; self.saving = saving; self.dateCreated = dateCreated
    }

    /// A name from the start address: its site, and its folder when it doesn't start at the top.
    public static func suggestedName(for url: URL) -> String {
        let host = SiteScope.siteHost(url.host ?? "Site")
        let folder = url.hasDirectoryPath ? url.path : (url.path as NSString).deletingLastPathComponent
        let trimmed = folder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? host : host + " – " + (trimmed.removingPercentEncoding ?? trimmed)
    }
}

/// When a project runs by itself (set up in its Schedule sheet).
public struct GrabberSchedule: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// Once, at `start`.
        case once
        /// Every `every` minutes from `start` until `stop` (or the end of that day): re-explores and fetches what changed.
        case periodic
        /// Every day (or on `days`) at `start`'s time of day, from `start` on.
        case daily
    }
    public enum Action: String, Codable, Sendable, CaseIterable {
        case explore, exploreAndDownload, downloadChecked
    }
    public var kind: Kind = .once
    public var action: Action = .exploreAndDownload
    public var enabled = true
    public var start: Date
    /// Minutes between periodic runs.
    public var every: Int = 60
    /// Periodic runs stop here; nil means the end of the start's day. For a single run, when it is stopped; for
    /// daily runs, its time of day is when each day's run is stopped (nil: they run until done).
    public var stop: Date?
    public var lastRun: Date?
    /// What to do once the run (and its downloads) ends.
    public var afterwards: CompletionAction?
    /// Weekdays for daily runs (1 = Sunday … 7 = Saturday); nil or empty means every day.
    public var days: Set<Int>?

    public init(start: Date) { self.start = start }

    /// Daily runs from `start`'s day on, at its time, on the chosen weekdays.
    private func dailyRun(after time: Date, calendar: Calendar) -> Date? {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: start)
        let from = max(time, start.addingTimeInterval(-1))
        for offset in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: from)),
                  let moment = calendar.date(bySettingHour: parts.hour ?? 0, minute: parts.minute ?? 0, second: parts.second ?? 0, of: day),
                  moment > from else { continue }
            if let days, !days.isEmpty, !days.contains(calendar.component(.weekday, from: moment)) { continue }
            return moment
        }
        return nil
    }

    /// When periodic runs end: `stop`, or the end of the start's day.
    public func end(calendar: Calendar = .current) -> Date {
        stop ?? calendar.date(bySettingHour: 23, minute: 59, second: 59, of: start) ?? start.addingTimeInterval(86_400)
    }

    /// When a run that started at `runStart` is stopped (exploring ends and its downloads pause); nil: it runs until done.
    public func deadline(forRunAt runStart: Date, calendar: Calendar = .current) -> Date? {
        guard let stop else { return nil }
        switch kind {
        case .once:
            return stop > runStart ? stop : nil
        case .periodic:
            return stop
        case .daily:
            let parts = calendar.dateComponents([.hour, .minute, .second], from: stop)
            guard let sameDay = calendar.date(bySettingHour: parts.hour ?? 0, minute: parts.minute ?? 0, second: parts.second ?? 0,
                                              of: runStart) else { return nil }
            return sameDay > runStart ? sameDay : calendar.date(byAdding: .day, value: 1, to: sameDay)
        }
    }

    /// The first run time after `time` (nil when it won't run again).
    public func nextRun(after time: Date, calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        switch kind {
        case .once:
            return lastRun == nil && start > time ? start : nil
        case .periodic:
            let step = TimeInterval(max(1, every) * 60)
            if time < start { return start }
            let next = start.addingTimeInterval(((time.timeIntervalSince(start) / step).rounded(.down) + 1) * step)
            return next <= end(calendar: calendar) ? next : nil
        case .daily:
            return dailyRun(after: time, calendar: calendar)
        }
    }

    /// Whether it should run now. A run missed by more than an hour (the Mac was off or asleep) is skipped;
    /// periodic runs missed while away run once on return, not once per missed time.
    public func isDue(at now: Date, calendar: Calendar = .current) -> Bool {
        guard enabled else { return false }
        let since = lastRun ?? start.addingTimeInterval(-1)
        switch kind {
        case .once:
            return lastRun == nil && start <= now && now.timeIntervalSince(start) < 3600
        case .periodic:
            guard let next = nextRun(after: since, calendar: calendar), next <= now else { return false }
            return now <= end(calendar: calendar).addingTimeInterval(3600)
        case .daily:
            // Only a run time in the last hour counts: one missed by longer waits for the next day's time.
            guard let next = dailyRun(after: max(since, now.addingTimeInterval(-3600)), calendar: calendar) else { return false }
            return next <= now
        }
    }
}

/// A starting point for a project's settings. Choosing one only fills in the settings; every one stays editable.
public struct GrabberTemplate: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var detail: String

    public static let builtIn: [GrabberTemplate] = [
        GrabberTemplate(id: "custom", name: String(localized: "Custom"), detail: String(localized: "Start from the usual settings and change them yourself.")),
        GrabberTemplate(id: "images", name: String(localized: "All Images on the Site"), detail: String(localized: "Every picture on the site's pages.")),
        GrabberTemplate(id: "audio", name: String(localized: "Audio on This Page and the Next Level"), detail: String(localized: "Sound files linked from the start page and the pages it links to.")),
        GrabberTemplate(id: "video", name: String(localized: "All Video on the Site"), detail: String(localized: "Every video file the site's pages link to.")),
        GrabberTemplate(id: "files", name: String(localized: "All Files Except Pages and Images"), detail: String(localized: "Archives, documents, programs, audio and video from the whole site.")),
        GrabberTemplate(id: "site", name: String(localized: "The Whole Site for Offline Browsing"), detail: String(localized: "Pages, pictures, styles and scripts, with links pointed at the saved copies.")),
        GrabberTemplate(id: "page", name: String(localized: "The Complete Start Page"), detail: String(localized: "The start page with its pictures, styles and scripts, to read offline.")),
    ]

    static func masks(_ ids: [String]) -> String {
        ids.compactMap { id in FileKinds.filters.first { $0.id == id }?.masks }.joined(separator: ",")
    }

    static let pageMasks = "*.html,*.htm,*.shtml,*.xhtml,*.php,*.asp,*.aspx,*.jsp"
    static let pageParts = "*.css,*.js,*.mjs,*.woff,*.woff2,*.ttf,*.otf,*.eot,*.ico"

    /// Fills in the settings this template is about; the start page and the folder stay as they are.
    public func apply(to rules: inout GrabberRules, _ saving: inout GrabberSaving) {
        let start = rules.startURL, folder = saving.folder
        rules = GrabberRules(startURL: start)
        saving = GrabberSaving(folder: folder)
        switch id {
        case "images":
            rules.wholeSite = true
            rules.fileTypes = Self.masks(["images"])
            saving.layout = .oneFolder; saving.convertLinks = false
        case "audio":
            rules.levelsThisSite = 1
            rules.fileTypes = Self.masks(["audio"])
            saving.layout = .oneFolder; saving.convertLinks = false
        case "video":
            rules.wholeSite = true
            rules.fileTypes = Self.masks(["video"])
            saving.layout = .oneFolder; saving.convertLinks = false
        case "files":
            rules.wholeSite = true
            rules.excludeFileTypes = [Self.masks(["images"]), Self.pageMasks, Self.pageParts].joined(separator: ",")
            saving.layout = .mirror; saving.convertLinks = false
        case "site":
            rules.wholeSite = true
            rules.includePagesAsFiles = true
            rules.filesThisSiteOnly = true
            saving.layout = .mirror; saving.convertLinks = true
        case "page":
            rules.levelsThisSite = 0
            rules.includePagesAsFiles = true
            rules.fileTypes = [Self.masks(["images"]), Self.pageParts].joined(separator: ",")
            saving.layout = .mirror; saving.convertLinks = true
        default:
            break
        }
    }
}

/// A template the user saved from a project's settings.
public struct SavedGrabberTemplate: Codable, Hashable, Sendable, Identifiable {
    public var id: String { name }
    public var name: String
    public var rules: GrabberRules
    public var saving: GrabberSaving

    public init(name: String, rules: GrabberRules, saving: GrabberSaving) { self.name = name; self.rules = rules; self.saving = saving }

    public func apply(to rules: inout GrabberRules, _ saving: inout GrabberSaving) {
        let start = rules.startURL, folder = saving.folder
        rules = self.rules; rules.startURL = start
        saving = self.saving; saving.folder = folder
    }
}

/// Projects and saved templates as files in a folder (one JSON file per project).
public final class GrabberProjectStore: @unchecked Sendable {
    public let folder: URL
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init(folder: URL = Branding.supportFolder.appendingPathComponent("Grabber Projects", isDirectory: true)) {
        self.folder = folder
    }

    private func url(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }
    private var templatesURL: URL { folder.appendingPathComponent("templates.json") }
    private var filtersURL: URL { folder.appendingPathComponent("filters.json") }

    public func load() -> [GrabberProject] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && $0 != "templates.json" && $0 != "filters.json" }
            .compactMap { try? decoder.decode(GrabberProject.self, from: Data(contentsOf: folder.appendingPathComponent($0))) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func project(_ id: UUID) -> GrabberProject? {
        try? decoder.decode(GrabberProject.self, from: Data(contentsOf: url(id)))
    }

    public func save(_ project: GrabberProject) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try encoder.encode(project).write(to: url(project.id), options: .atomic)
    }

    public func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(id))
    }

    public func templates() -> [SavedGrabberTemplate] {
        (try? decoder.decode([SavedGrabberTemplate].self, from: Data(contentsOf: templatesURL))) ?? []
    }

    public func saveTemplates(_ templates: [SavedGrabberTemplate]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try encoder.encode(templates).write(to: templatesURL, options: .atomic)
    }

    /// The user's own named file filters (added to the built-in ones in the file-type menus).
    public func filters() -> [FileKinds.Filter] {
        (try? decoder.decode([FileKinds.Filter].self, from: Data(contentsOf: filtersURL))) ?? []
    }

    public func saveFilters(_ filters: [FileKinds.Filter]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try encoder.encode(filters).write(to: filtersURL, options: .atomic)
    }
}

/// Answers a server's login challenge for the explorer's requests.
public final class GrabberLoginAnswerer: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let login: @Sendable (URL) -> LoginCredential?
    /// The project's start address: a redirect to another site drops the site's cookies.
    private let start: URL?
    public init(start: URL? = nil, login: @escaping @Sendable (URL) -> LoginCredential?) { self.start = start; self.login = login }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let start, let url = request.url, request.value(forHTTPHeaderField: "Cookie") != nil,
              !SiteCookies.isOnSite(url, start: start) else { completionHandler(request); return }
        var request = request
        request.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(request)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM].contains(method),
              challenge.previousFailureCount == 0, let url = task.currentRequest?.url, let credential = login(url) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(user: credential.user, password: credential.password, persistence: .forSession))
    }
}
