import Foundation
import Observation

/// Everything saved between launches.
public struct SavedState: Codable, Sendable {
    public var items: [DownloadItem] = []
    public var queues: [DownloadQueue] = [.main]
    public var categories: [Category] = Category.defaults
    /// Recent downloaded amounts, for the download allowance.
    public var usage: QuotaMeter?
    /// Playlists downloaded as one entry.
    public var groups: [DownloadGroup]?

    public init() {}

    enum CodingKeys: String, CodingKey { case items, queues, categories, usage, groups }

    /// Every field is optional on disk so older files still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([DownloadItem].self, forKey: .items) ?? []
        queues = try c.decodeIfPresent([DownloadQueue].self, forKey: .queues) ?? [.main]
        categories = try c.decodeIfPresent([Category].self, forKey: .categories) ?? Category.defaults
        usage = try c.decodeIfPresent(QuotaMeter.self, forKey: .usage)
        groups = try c.decodeIfPresent([DownloadGroup].self, forKey: .groups)
        if !queues.contains(where: { $0.id == DownloadQueue.mainID }) { queues.insert(.main, at: 0) }
    }
}

/// The download list and its queues. Owns one `DownloadTask` per running download.
@MainActor
@Observable
public final class DownloadCenter {
    public private(set) var items: [DownloadItem] = []
    public private(set) var queues: [DownloadQueue] = [.main]
    public var categories: [Category] = Category.defaults { didSet { scheduleSave() } }
    /// Playlists shown as one entry each; their videos are in `items` with `groupID` set.
    public internal(set) var groups: [DownloadGroup] = [] { didSet { scheduleSave() } }
    /// Current transfer rate per running download, bytes per second.
    public private(set) var speeds: [UUID: Double] = [:]
    public private(set) var connections: [UUID: Int] = [:]
    /// Per running download: its connections, for the connections table.
    public private(set) var connectionDetails: [UUID: [ConnectionInfo]] = [:]
    /// Logins and proxy for new connections (running downloads keep what they started with).
    @ObservationIgnored public var network = NetworkOptions() { didSet { FTPClient.defaultProxy = network.proxy } }
    /// Resume even if the server's Last-Modified date changed (some servers change it for every request).
    public var ignoresDateChanges = false

    public var defaultFolder: URL
    public var defaultConnections = 8
    /// Sites that get a different number of connections per download.
    @ObservationIgnored public var serverRules: [ServerConnectionRule] = []
    /// Connections a new download from this address gets.
    public func connections(for url: URL) -> Int { ServerConnectionRule.limit(for: url, in: serverRules) ?? defaultConnections }
    /// Put files into a subfolder named after their category (e.g. Downloads/Video).
    public var useCategoryFolders = false
    /// The folder of unfinished downloads, when the user keeps them apart (nil: each next to its finished file).
    /// Downloads that start from nothing use it; data already on disk stays where it is.
    @ObservationIgnored public var unfinishedFolder: URL?
    public let limiter = SpeedLimiter()
    /// Called when a download finishes or fails, for notifications.
    @ObservationIgnored public var onFinished: ((DownloadItem) -> Void)?
    /// Called when an added address has a login in it, to keep it with the download's other login (the Keychain).
    @ObservationIgnored public var onAddressLogin: ((UUID, LoginCredential) -> Void)?
    /// Called with the ids of downloads taken off the list (e.g. to forget their logins).
    @ObservationIgnored public var onRemoved: (([UUID]) -> Void)?
    /// Called when a queue starts (by hand or on its schedule).
    @ObservationIgnored public var onQueueStarted: ((DownloadQueue) -> Void)?
    /// Called when a started queue has worked through all its downloads.
    @ObservationIgnored public var onQueueFinished: ((DownloadQueue) -> Void)?
    /// Seconds before a queue tries a failed download again (30, like the original).
    @ObservationIgnored public var queueRetryDelay: TimeInterval = 30
    /// yt-dlp and ffmpeg for video downloads. Without it, only HLS/DASH streams work.
    @ObservationIgnored public var mediaTools: MediaToolProvider?

    /// The download allowance; nil means none.
    public var quota: DownloadQuota? { didSet { if quota != oldValue { quotaOverrideUntil = nil; checkQuota() } } }
    /// Ask (via `onQuotaReached`) before stopping downloads when the allowance runs out.
    @ObservationIgnored public var asksBeforeQuotaStop = false
    /// Called when the allowance runs out: with `.asking` to ask the user, or `.holding` once downloads were stopped.
    @ObservationIgnored public var onQuotaReached: ((QuotaState) -> Void)?
    public private(set) var quotaState: QuotaState = .open
    /// Bytes downloaded in the allowance's period.
    public var quotaUsed: Int64 { quota.map { quotaMeter.used(within: $0.window, at: clock()) } ?? 0 }
    /// The time, replaceable in tests.
    @ObservationIgnored public var clock: () -> Date = Date.init
    @ObservationIgnored private var quotaMeter = QuotaMeter()
    @ObservationIgnored private var quotaOverrideUntil: Date?
    @ObservationIgnored private var quotaCheckScheduled: Date?

    @ObservationIgnored private var tasks: [UUID: Transfer] = [:]
    /// Counts each download's launches, so reports from an earlier (stopped) run are told apart.
    @ObservationIgnored private var launches: [UUID: Int] = [:]
    /// Queues checking their finished files right now.
    public private(set) var syncing: Set<String> = []
    /// Called when a synchronization queue has checked its finished files.
    @ObservationIgnored public var onSynced: ((DownloadQueue, SyncSummary) -> Void)?
    @ObservationIgnored private let names = NameRegistry()
    @ObservationIgnored private let stateURL: URL?
    @ObservationIgnored private var saveScheduled = false
    /// Failed downloads a started queue will try again shortly.
    @ObservationIgnored private var retryWaiting: Set<UUID> = []

    public init(stateURL: URL?, defaultFolder: URL) {
        self.stateURL = stateURL
        self.defaultFolder = defaultFolder
        stagingRoot = stateURL.map { $0.deletingLastPathComponent().appendingPathComponent("Starting", isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("DownloadCenter-Starting-\(UUID().uuidString)", isDirectory: true)
        let state = Self.load(stateURL)
        items = state.items.map { item in
            var item = item
            // Downloads that were running when the app quit go back in their queue.
            if item.status == .downloading { item.status = .queued }
            if item.categoryID == nil {
                item.categoryID = Category.match(fileName: item.fileName.isEmpty ? (FileNaming.name(fromURL: item.url) ?? "") : item.fileName,
                                                 url: item.url, in: state.categories)?.id
            }
            return item
        }
        queues = state.queues
        categories = state.categories
        quotaMeter = state.usage ?? QuotaMeter()
        let groupIDs = Set(items.compactMap(\.groupID))
        groups = (state.groups ?? []).filter { groupIDs.contains($0.id) }
        for item in items { names.reserve(item.fileName, in: item.folder) }
        // Downloads whose start window was still open when the app quit were never accepted: they go.
        let unaccepted = items.filter { $0.awaitingStart == true }
        for item in unaccepted { names.release(item.fileName, in: item.folder) }
        items.removeAll { $0.awaitingStart == true }
        try? FileManager.default.removeItem(at: stagingRoot)
    }

    /// `~/Library/Application Support/<product name>/downloads.json`.
    public nonisolated static var defaultStateURL: URL { Branding.supportFolder.appendingPathComponent("downloads.json") }

    // MARK: - Adding

    /// Adds a download. With `start`, it joins its queue and runs when a slot is free.
    @discardableResult
    public func add(url: URL, fileName: String = "", folder: URL? = nil, categoryID: String? = nil,
                    referrer: String? = nil, headers: [String: String] = [:], note: String = "",
                    queueID: String = DownloadQueue.mainID, start: Bool = true, groupID: UUID? = nil,
                    replacing: Bool = false) -> UUID {
        let chosenName = FileNaming.sanitize(fileName) ?? ""
        let category = categoryID.flatMap { id in categories.first { $0.id == id } }
            ?? Category.match(fileName: chosenName.isEmpty ? (FileNaming.name(fromURL: url) ?? "") : chosenName, url: url, in: categories)
        var item = DownloadItem(url: url, referrer: referrer, fileName: chosenName,
                                folder: folder ?? self.folder(for: category), categoryID: category?.id,
                                queueID: queueID, note: note, maxConnections: connections(for: url), headers: headers)
        // A password in the address (ftp://user:password@…) goes to the login store, not into the saved list.
        if let password = url.password(percentEncoded: false), let keep = onAddressLogin {
            keep(item.id, LoginCredential(user: url.user(percentEncoded: false) ?? "", password: password))
            item.url = DownloadItem.withoutPassword(url)
        }
        item.status = start ? .queued : .paused
        item.groupID = groupID
        if replacing, !chosenName.isEmpty {
            // Keeps the name; the file already there goes to the Trash when this one finishes.
            item.replacesExisting = true
            names.reserve(chosenName, in: item.folder)
        } else if !chosenName.isEmpty {
            item.fileName = names.claim(chosenName, in: item.folder)
        }
        items.append(item)
        scheduleSave()
        pump()
        return item.id
    }

    // MARK: - Started while asking

    /// Where downloads started behind an open start window wait (one folder each), so nothing lands in the
    /// user's folders before they say Start.
    public let stagingRoot: URL

    /// Starts a download at once in a temporary folder while the user decides about it in a start window.
    /// It stays out of the list's sight (`awaitingStart`) and its finish shouldn't be announced until
    /// `confirmStart`; `discardAwaiting` throws it away.
    @discardableResult
    public func addAwaitingStart(url: URL, fileName: String = "", referrer: String? = nil,
                                 headers: [String: String] = [:]) -> UUID {
        let folder = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = add(url: url, fileName: fileName, folder: folder, referrer: referrer, headers: headers, start: false)
        if let i = index(id) {
            items[i].awaitingStart = true
            items[i].status = .queued
        }
        scheduleSave()
        pump()
        return id
    }

    /// The user accepted a download started early: it moves (running, paused or finished) to the chosen
    /// name and folder and becomes an ordinary download. A finished one is then reported to the caller.
    public func confirmStart(_ id: UUID, fileName: String?, folder: URL, replacing: Bool) throws {
        guard let staging = item(id)?.folder else { return }
        // A running download is stopped first: stopping writes its own copy (still waiting) back to the list,
        // and the copy it restarts from must no longer wait, or its end would go unannounced.
        let wasRunning = tasks[id] != nil
        if wasRunning { pause([id]) }
        if let i = index(id) { items[i].awaitingStart = nil }
        defer {
            if isStaging(staging), (try? FileManager.default.contentsOfDirectory(atPath: staging.path))?.isEmpty ?? true {
                try? FileManager.default.removeItem(at: staging)
            }
            if wasRunning { resume([id]) }
            scheduleSave()
        }
        try relocate(id, fileName: fileName, folder: folder, replacing: replacing)
    }

    /// `confirmStart` for a download started early, else `relocate`.
    public func confirmOrRelocate(_ id: UUID, early: Bool, fileName: String?, folder: URL, replacing: Bool) throws {
        if early {
            try confirmStart(id, fileName: fileName, folder: folder, replacing: replacing)
        } else {
            try relocate(id, fileName: fileName, folder: folder, replacing: replacing)
        }
    }

    /// Throws away a download started early that the user cancelled, with whatever it downloaded.
    public func discardAwaiting(_ id: UUID) {
        guard let item = item(id) else { return }
        remove([id], deleteFiles: false)
        if isStaging(item.folder) { try? FileManager.default.removeItem(at: item.folder) }
    }

    private func hasUnfinishedData(_ item: DownloadItem) -> Bool {
        let fm = FileManager.default
        return item.receivedBytes > 0 || fm.fileExists(atPath: item.partialFile.path) || fm.fileExists(atPath: item.partsFolder.path)
    }

    private func isStaging(_ folder: URL) -> Bool {
        let root = stagingRoot.standardizedFileURL.path
        let path = folder.standardizedFileURL.path
        return path.hasPrefix(root + "/") && path != root
    }

    /// Adds a video download built from parts (an HLS/DASH stream, or a page yt-dlp understands).
    /// `fileName` without an extension is completed once the format is known; empty uses the video's title.
    @discardableResult
    public func addMedia(_ plan: MediaPlan, fileName: String = "", folder: URL? = nil, referrer: String? = nil,
                         headers: [String: String] = [:], queueID: String = DownloadQueue.mainID, groupID: UUID? = nil,
                         start: Bool = true) -> UUID {
        let category = categories.first { $0.id == "video" } ?? Category.match(fileName: "video.mp4", in: categories)
        let chosenName = FileNaming.sanitize(fileName) ?? ""
        var item = DownloadItem(url: plan.address, referrer: referrer, fileName: chosenName,
                                folder: folder ?? self.folder(for: category), categoryID: category?.id,
                                queueID: queueID, maxConnections: connections(for: plan.address), headers: headers)
        item.media = plan
        item.groupID = groupID
        item.status = start ? .queued : .paused
        if !chosenName.isEmpty { item.fileName = names.claim(chosenName, in: item.folder) }
        items.append(item)
        scheduleSave()
        pump()
        return item.id
    }

    // MARK: - Categories

    /// Adds a category at the end and returns its id.
    @discardableResult
    public func addCategory(named name: String) -> String {
        var base = name.trimmingCharacters(in: .whitespaces)
        if base.isEmpty { base = String(localized: "New Category") }
        var unique = base, n = 2
        while categories.contains(where: { $0.name.caseInsensitiveCompare(unique) == .orderedSame }) { unique = "\(base) \(n)"; n += 1 }
        let category = Category.new(name: unique)
        categories.append(category)
        return category.id
    }

    /// Removes a category. Its downloads (files stay where they are) are sorted again by the categories left.
    public func removeCategory(_ id: String) {
        categories.removeAll { $0.id == id }
        recategorize { $0.categoryID == id }
    }

    /// Puts back the built-in categories as they came; categories added by the user are removed.
    public func restoreDefaultCategories() {
        let ids = Set(Category.defaults.map(\.id))
        categories = Category.defaults
        recategorize { item in item.categoryID.map { !ids.contains($0) } ?? true }
    }

    /// Sorts the matching downloads into categories again (after categories changed).
    public func recategorize(where condition: (DownloadItem) -> Bool = { _ in true }) {
        for i in items.indices where condition(items[i]) {
            let name = items[i].fileName.isEmpty ? (FileNaming.name(fromURL: items[i].url) ?? "") : items[i].fileName
            items[i].categoryID = Category.match(fileName: name, url: items[i].url, in: categories)?.id
        }
        scheduleSave()
    }

    public func folder(for category: Category?) -> URL {
        if let folder = category?.folder { return folder }
        if useCategoryFolders, let category { return defaultFolder.appendingPathComponent(category.name, isDirectory: true) }
        return defaultFolder
    }

    // MARK: - Control

    public func resume(_ ids: some Sequence<UUID>) {
        for id in ids {
            guard let i = index(id), items[i].status == .paused || items[i].status == .failed else { continue }
            items[i].status = .queued
            items[i].errorMessage = nil
        }
        scheduleSave()
        pump()
    }

    public func pause(_ ids: some Sequence<UUID>) {
        for id in ids {
            retryWaiting.remove(id)
            if let task = tasks.removeValue(forKey: id) {
                task.pause()
                if let i = index(id) { items[i] = task.snapshot }
            }
            if let i = index(id), items[i].status.isActive { items[i].status = .paused }
            speeds[id] = nil
            connections[id] = nil
        }
        scheduleSave()
        pump()
    }

    public func pauseAll() { pause(items.filter { $0.status.isActive }.map(\.id)) }

    /// Set once the app is quitting: nothing new starts.
    @ObservationIgnored public private(set) var isQuitting = false

    /// For quitting: stops every running download, keeps what each has written and saves the list at once.
    /// Each task stops its writing before this returns. The downloads stay queued, so they carry on at the next launch,
    /// with their speed limits kept.
    public func stopForQuit() {
        isQuitting = true
        retryWaiting.removeAll()
        for (id, task) in tasks {
            task.pause()
            guard let i = index(id) else { continue }
            let listed = items[i]
            var item = task.snapshot
            item.note = listed.note
            item.categoryID = listed.categoryID ?? item.categoryID
            item.queueID = listed.queueID
            item.whenDone = listed.whenDone
            item.showsCompleteWindow = listed.showsCompleteWindow
            item.speedLimit = listed.speedLimit
            item.status = .queued
            item.errorMessage = nil
            items[i] = item
            speeds[id] = nil
            connections[id] = nil
        }
        tasks = [:]
        saveNow()
    }
    public func resumeAll() { resume(items.filter { $0.status == .paused || $0.status == .failed }.map(\.id)) }

    /// Removes downloads from the list. Unfinished parts are always deleted; finished files only if asked.
    public func remove(_ ids: some Sequence<UUID>, deleteFiles: Bool) {
        for id in Array(ids) {
            retryWaiting.remove(id)
            if let task = tasks.removeValue(forKey: id) { task.cancelAndDiscard() }
            guard let i = index(id) else { continue }
            let item = items[i]
            try? FileManager.default.removeItem(at: item.partialFile)
            if item.media != nil { try? FileManager.default.removeItem(at: MediaTask.partsFolder(for: item)) }
            names.release(item.fileName, in: item.folder)
            if deleteFiles, item.status == .completed { try? FileManager.default.trashItem(at: item.destination, resultingItemURL: nil) }
            items.remove(at: i)
            speeds[id] = nil
            connections[id] = nil
        }
        // A playlist whose last video was removed goes too.
        let left = Set(items.compactMap(\.groupID))
        if groups.contains(where: { !left.contains($0.id) }) { groups.removeAll { !left.contains($0.id) } }
        onRemoved?(Array(ids))
        scheduleSave()
        pump()
    }

    public func removeCompleted() { remove(items.filter { $0.status == .completed }.map(\.id), deleteFiles: false) }

    /// Starts a download again from the beginning, e.g. after the file on the server changed.
    public func restart(_ id: UUID) {
        if let task = tasks.removeValue(forKey: id) { task.cancelAndDiscard() }
        guard let i = index(id) else { return }
        try? FileManager.default.removeItem(at: items[i].partialFile)
        if items[i].media != nil {
            try? FileManager.default.removeItem(at: MediaTask.partsFolder(for: items[i]))
            items[i].media?.parts = [:]
            items[i].media?.phase = nil
        }
        if !items[i].fileNameChosenByUser { names.release(items[i].fileName, in: items[i].folder) }
        items[i].segments = []
        items[i].streamedBytes = 0
        items[i].server = nil
        items[i].dateCompleted = nil
        if !items[i].fileNameChosenByUser { items[i].fileName = "" }
        items[i].status = .queued
        scheduleSave()
        pump()
    }

    public func setLimit(bytesPerSecond: Double?) { limiter.setLimit(bytesPerSecond) }

    /// One download's own speed limit (nil: none). Applies at once if it is running.
    public func setSpeedLimit(_ id: UUID, bytesPerSecond: Double?, keep: Bool) {
        guard let i = index(id) else { return }
        let value = bytesPerSecond.flatMap { $0 > 0 ? $0 : nil }
        items[i].speedLimit = value
        items[i].keepsSpeedLimit = keep
        (tasks[id] as? DownloadTask)?.setSpeedLimit(value, keep: keep)
        (tasks[id] as? FTPTask)?.setSpeedLimit(value, keep: keep)
        scheduleSave()
    }

    /// Changes things about a download that don't affect its transfer (also while it runs).
    public func edit(_ id: UUID, _ change: (inout DownloadItem) -> Void) {
        guard let i = index(id) else { return }
        var copy = items[i]
        change(&copy)
        // Only the fields that are safe to change under a running task.
        items[i].note = copy.note
        items[i].categoryID = copy.categoryID
        items[i].whenDone = copy.whenDone
        items[i].showsCompleteWindow = copy.showsCompleteWindow
        items[i].loginUser = copy.loginUser
        items[i].fromBrowserCapture = copy.fromBrowserCapture
        items[i].browserProxy = copy.browserProxy
        scheduleSave()
    }

    /// Points a download at a new address (e.g. the old link expired). What was downloaded is kept: on resume the
    /// server's file tag and size are checked, and if it turns out to be a different file it starts again.
    public func changeAddress(_ id: UUID, to url: URL, referrer: String?, headers: [String: String]? = nil) {
        guard let first = index(id), items[first].url != url || items[first].referrer != referrer || (headers != nil && headers != items[first].headers)
        else { return }
        let wasRunning = tasks[id] != nil
        if wasRunning { pause([id]) }
        guard let i = index(id) else { return }
        items[i].url = url
        items[i].referrer = referrer
        if let headers { items[i].headers = headers }
        if items[i].status == .failed { items[i].errorMessage = nil; items[i].needsLogin = nil }
        scheduleSave()
        if wasRunning { resume([id]) }
    }

    /// An unfinished download that a new link probably replaces (its old link expired): same file name, and the
    /// same size when both are known. Without a size, only a download that failed counts.
    public func expiredMatch(url: URL, fileName: String?, size: Int64?) -> DownloadItem? {
        guard let name = (fileName.flatMap(FileNaming.sanitize) ?? FileNaming.name(fromURL: url))?.lowercased(), !name.isEmpty else { return nil }
        return items.last { item in
            guard item.media == nil, item.status != .completed, item.url != url,
                  item.fileName.lowercased() == name || item.requestedName?.lowercased() == name else { return false }
            if let size, size > 0, let total = item.totalBytes { return size == total }
            return item.status == .failed && item.receivedBytes > 0
        }
    }

    /// The download with this address already in the list, if any (newest first).
    public func existing(url: URL) -> DownloadItem? { items.last { $0.url == url && $0.media == nil } }

    /// Moves or renames a download (running, paused or finished): its partial or finished file moves with it.
    /// With `replacing`, the exact name is kept even if a file has it, and that file is replaced when done.
    public func relocate(_ id: UUID, fileName: String? = nil, folder: URL? = nil, replacing: Bool = false) throws {
        guard let first = index(id) else { return }
        let targetFolder = folder ?? items[first].folder
        let targetName = fileName.flatMap(FileNaming.sanitize) ?? items[first].fileName
        let moved = targetFolder.standardizedFileURL != items[first].folder.standardizedFileURL || targetName != items[first].fileName
        guard moved || replacing != (items[first].replacesExisting ?? false) else { return }
        let wasRunning = tasks[id] != nil
        if wasRunning { pause([id]) } // the task stops and its latest state is in the list
        guard let i = index(id) else { return }
        let old = items[i]
        var new = old
        new.folder = targetFolder
        if targetName != old.fileName {
            new.fileName = targetName
            new.fileNameChosenByUser = true
        }
        new.replacesExisting = replacing ? true : nil
        // Leaving the start window's temporary folder: the unfinished data goes where the setting says.
        if isStaging(old.folder), !isStaging(new.folder) { new.unfinishedFolder = unfinishedFolder }
        let fm = FileManager.default
        if moved {
            try fm.createDirectory(at: new.folder, withIntermediateDirectories: true)
            if !new.fileName.isEmpty {
                names.release(old.fileName, in: old.folder)
                if replacing { names.reserve(new.fileName, in: new.folder) } else { new.fileName = names.claim(new.fileName, in: new.folder) }
            }
            if old.status == .completed, fm.fileExists(atPath: old.destination.path) {
                if replacing, fm.fileExists(atPath: new.destination.path) { try fm.trashItem(at: new.destination, resultingItemURL: nil) }
                try fm.moveItem(at: old.destination, to: new.destination)
            } else if old.partialFile.standardizedFileURL != new.partialFile.standardizedFileURL,
                      fm.fileExists(atPath: old.partialFile.path) {
                try fm.createDirectory(at: new.partialFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: new.partialFile)
                try fm.moveItem(at: old.partialFile, to: new.partialFile)
            }
            if old.media != nil, new.partsFolder.standardizedFileURL != old.partsFolder.standardizedFileURL,
               fm.fileExists(atPath: old.partsFolder.path) {
                try fm.createDirectory(at: new.partsFolder.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: old.partsFolder, to: new.partsFolder)
            }
        }
        items[i] = new
        scheduleSave()
        if wasRunning { resume([id]) }
    }

    // MARK: - Queues

    public func queue(_ id: String) -> DownloadQueue? { queues.first { $0.id == id } }

    /// Adds a queue and returns its id.
    @discardableResult
    public func addQueue(name: String, maxSimultaneous: Int = 1) -> String {
        let id = "q-" + UUID().uuidString.prefix(8).lowercased()
        queues.append(DownloadQueue(id: id, name: name, maxSimultaneous: max(1, maxSimultaneous)))
        scheduleSave()
        return id
    }

    /// Changes a queue's name, limit, retries, schedule or when-done action.
    public func updateQueue(_ id: String, _ change: (inout DownloadQueue) -> Void) {
        guard let q = queues.firstIndex(where: { $0.id == id }) else { return }
        var copy = queues[q]
        change(&copy)
        copy.id = id
        copy.maxSimultaneous = max(1, copy.maxSimultaneous)
        queues[q] = copy
        scheduleSave()
        pump()
    }

    /// Deletes a queue; its downloads move to the main queue. The main queue can't be deleted.
    public func removeQueue(_ id: String) {
        guard id != DownloadQueue.mainID else { return }
        for i in items.indices where items[i].queueID == id { items[i].queueID = DownloadQueue.mainID }
        queues.removeAll { $0.id == id }
        scheduleSave()
        pump()
    }

    /// Starts a queue: every unfinished download in it runs, `maxSimultaneous` at a time, in queue order.
    public func startQueue(_ id: String) {
        guard let q = queues.firstIndex(where: { $0.id == id }) else { return }
        onQueueStarted?(queues[q])
        var any = false
        for i in items.indices where items[i].queueID == id && items[i].groupID == nil && items[i].status != .completed {
            if items[i].status == .paused || items[i].status == .failed {
                items[i].status = .queued
                items[i].errorMessage = nil
            }
            items[i].queueRetries = nil
            any = true
        }
        if queues[q].synchronizes == true {
            queues[q].isRunning = true
            scheduleSave()
            pump()
            synchronize(id)
            return
        }
        queues[q].isRunning = any ? true : nil
        scheduleSave()
        pump()
        if !any { onQueueFinished?(queues[q]) }
    }

    /// Stops a queue: its running and waiting downloads pause.
    public func stopQueue(_ id: String) {
        guard let q = queues.firstIndex(where: { $0.id == id }) else { return }
        queues[q].isRunning = nil
        retryWaiting.subtract(items.filter { $0.queueID == id }.map(\.id))
        pause(items.filter { $0.queueID == id && $0.groupID == nil && $0.status.isActive }.map(\.id))
    }

    /// Moves downloads to another queue (at its end).
    public func moveToQueue(_ ids: some Sequence<UUID>, queueID: String) {
        guard queueID == DownloadQueue.noneID || queues.contains(where: { $0.id == queueID }) else { return }
        let set = Set(ids)
        let moving = items.filter { set.contains($0.id) && $0.queueID != queueID }
        guard !moving.isEmpty else { return }
        items.removeAll { m in moving.contains { $0.id == m.id } }
        items += moving.map { var m = $0; m.queueID = queueID; return m }
        scheduleSave()
        pump()
    }

    /// The downloads of one queue, in the order the queue runs them.
    public func items(inQueue id: String) -> [DownloadItem] { items.filter { $0.queueID == id } }

    /// Moves downloads earlier (negative) or later in their queue's order, past other downloads of the same queue.
    public func moveInQueue(_ ids: Set<UUID>, by steps: Int) {
        guard steps != 0 else { return }
        var order = items
        let positions = order.indices.filter { ids.contains(order[$0].id) }
        for p in (steps < 0 ? positions : positions.reversed()) {
            var at = p
            for _ in 0..<abs(steps) {
                var next = at + (steps < 0 ? -1 : 1)
                while order.indices.contains(next), order[next].queueID != order[at].queueID { next += steps < 0 ? -1 : 1 }
                guard order.indices.contains(next), !ids.contains(order[next].id) else { break }
                order.swapAt(at, next)
                at = next
            }
        }
        items = order
        scheduleSave()
    }

    /// After a download in a started queue ends: retry it if the queue allows, and see whether the queue is done.
    ///
    /// Like the original, a queue tries a failed download again without end unless the queue sets a number of retries.
    /// The download goes to the end of the queue, so the next one starts, and it waits `queueRetryDelay` before its turn
    /// (alone in the queue, it is tried again every 30 seconds). With no limit the queue only finishes once it downloads.
    private func queueAfter(_ item: DownloadItem) -> Bool {
        guard item.groupID == nil, let q = queues.firstIndex(where: { $0.id == item.queueID }), queues[q].isRunning == true else { return false }
        var retrying = false
        let tries = (item.queueRetries ?? 0) + 1
        if item.status == .failed, item.needsLogin != true, var moved = index(item.id).map({ items[$0] }),
           queues[q].retries.map({ tries <= $0 }) ?? true {
            moved.queueRetries = tries
            moved.status = .paused
            let note = queues[q].retries.map { String(localized: "Trying again (\(tries) of \($0))…") }
                ?? String(localized: "Trying again (retry \(tries))…")
            moved.errorMessage = (item.errorMessage ?? String(localized: "Failed")) + " " + note
            items.removeAll { $0.id == moved.id }
            items.append(moved)
            retrying = true
            let id = item.id, delay = queueRetryDelay
            retryWaiting.insert(id)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, self.retryWaiting.remove(id) != nil, let j = self.index(id), self.items[j].status == .paused,
                      self.queue(self.items[j].queueID)?.isRunning == true else { return }
                self.items[j].status = .queued
                self.pump()
            }
        }
        let busy = syncing.contains(item.queueID)
            || items.contains { $0.queueID == item.queueID && $0.groupID == nil && ($0.status.isActive || retryWaiting.contains($0.id)) }
        if !busy {
            queues[q].isRunning = nil
            onQueueFinished?(queues[q])
        }
        return retrying
    }

    public func setMaxSimultaneous(_ value: Int, queueID: String = DownloadQueue.mainID) {
        guard let q = queues.firstIndex(where: { $0.id == queueID }) else { return }
        queues[q].maxSimultaneous = max(1, value)
        scheduleSave()
        pump()
    }

    // MARK: - Totals

    public var totalSpeed: Double { speeds.values.reduce(0, +) }
    public var activeCount: Int { items.filter { $0.status == .downloading }.count }

    // MARK: - Queue

    /// Starts queued downloads while their queue (or playlist) has free slots, oldest first.
    public func pump() {
        guard !isQuitting, quotaState == .open || quotaOverrideUntil != nil else { return }
        for queue in queues {
            let running = items.filter { $0.queueID == queue.id && $0.groupID == nil && $0.status == .downloading }.count
            var free = queue.maxSimultaneous - running
            for item in items where free > 0 && item.queueID == queue.id && item.groupID == nil && item.status == .queued {
                launch(item.id)
                free -= 1
            }
        }
        // Downloads outside every queue start as soon as they're resumed.
        for item in items where item.queueID == DownloadQueue.noneID && item.groupID == nil && item.status == .queued {
            launch(item.id)
        }
        for group in groups {
            let running = items.filter { $0.groupID == group.id && $0.status == .downloading }.count
            var free = group.maxSimultaneous - running
            for item in items where free > 0 && item.groupID == group.id && item.status == .queued {
                launch(item.id)
                free -= 1
            }
        }
    }

    private func launch(_ id: UUID) {
        guard let i = index(id), tasks[id] == nil else { return }
        items[i].status = .downloading
        // Starting from nothing: its unfinished data goes where the setting says now.
        if items[i].awaitingStart != true, !isStaging(items[i].folder),
           items[i].unfinishedFolder?.standardizedFileURL != unfinishedFolder?.standardizedFileURL, !hasUnfinishedData(items[i]) {
            items[i].unfinishedFolder = unfinishedFolder
        }
        // A site rule added since the download was added still applies.
        if let cap = ServerConnectionRule.limit(for: items[i].url, in: serverRules) { items[i].maxConnections = min(items[i].maxConnections, cap) }
        let launch = (launches[id] ?? 0) + 1
        launches[id] = launch
        let onUpdate: (DownloadTask.Update) -> Void = { [weak self] update in
            MainActor.assumeIsolated { self?.apply(update, launch: launch) }
        }
        // Taken over from a browser and couldn't connect the app's way: the browser's proxy.
        var network = self.network
        if items[i].triedBrowserProxy == true, let proxy = items[i].browserProxy { network.proxy = proxy }
        let task: Transfer
        if items[i].url.scheme?.lowercased() == "ftp" {
            task = FTPTask(item: items[i], limiter: limiter, names: names, ignoresDateChanges: ignoresDateChanges, network: network,
                           onUpdate: onUpdate)
        } else if items[i].media != nil {
            task = MediaTask(item: items[i], limiter: limiter, names: names, resolver: MediaResolver(tools: mediaTools, session: network.session()),
                             network: network, onUpdate: onUpdate)
        } else {
            task = DownloadTask(item: items[i], limiter: limiter, names: names, ignoresDateChanges: ignoresDateChanges, network: network,
                                onUpdate: onUpdate)
        }
        tasks[id] = task
        task.start()
    }

    private func apply(_ update: DownloadTask.Update, launch: Int) {
        let id = update.item.id
        guard let i = index(id), launches[id] == launch else { return }
        // Ignore late updates from a task that was paused or removed.
        if tasks[id] == nil && update.item.status == .downloading { return }
        var item = update.item
        // Fields the list owns (changed with `edit` or by moving it) win over the task's copy from when it started.
        let listed = items[i]
        item.note = listed.note
        item.categoryID = listed.categoryID ?? item.categoryID
        item.queueID = listed.queueID
        item.whenDone = listed.whenDone
        item.showsCompleteWindow = listed.showsCompleteWindow
        item.loginUser = listed.loginUser
        item.fromBrowserCapture = listed.fromBrowserCapture
        item.browserProxy = listed.browserProxy
        item.triedBrowserProxy = listed.triedBrowserProxy
        if tasks[id] == nil {
            // A task the list already stopped reporting its last bytes: keep them, but not its status.
            item.status = items[i].status
            item.errorMessage = items[i].errorMessage
            items[i] = item
            scheduleSave()
            return
        }
        if item.categoryID == nil, !item.fileName.isEmpty {
            item.categoryID = Category.match(fileName: item.fileName, url: item.url, in: categories)?.id
        }
        let wasActive = items[i].status == .downloading
        let gained = item.receivedBytes - items[i].receivedBytes
        items[i] = item
        speeds[id] = item.status == .downloading ? update.bytesPerSecond : nil
        connections[id] = item.status == .downloading ? update.activeConnections : nil
        if !update.connections.isEmpty || item.status != .downloading { connectionDetails[id] = update.connections }
        if gained > 0 {
            quotaMeter.add(gained, at: clock())
            if quota != nil { checkQuota() }
        }
        if item.status != .downloading {
            tasks[id] = nil
            if wasActive, item.status == .failed, item.browserProxy != nil, item.triedBrowserProxy != true,
               item.server == nil, item.receivedBytes == 0, item.needsLogin != true {
                // Never reached the server: once more, through the proxy the browser used.
                items[i].triedBrowserProxy = true
                items[i].status = .queued
                items[i].errorMessage = String(localized: "Couldn't connect (\(item.errorMessage ?? String(localized: "no answer"))). Trying the browser's proxy…")
                scheduleSave()
                pump()
                return
            }
            if wasActive && (item.status == .completed || item.status == .failed) {
                let retrying = queueAfter(item)
                if !retrying { onFinished?(item) }
            }
            scheduleSave()
            pump()
        } else {
            scheduleSave()
        }
    }

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    public func item(_ id: UUID) -> DownloadItem? { index(id).map { items[$0] } }

    public func update(_ id: UUID, _ change: (inout DownloadItem) -> Void) {
        guard let i = index(id), tasks[id] == nil else { return }
        change(&items[i])
        scheduleSave()
    }

    // MARK: - Saving

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                self?.saveScheduled = false
                self?.saveNow()
            }
        }
    }

    /// Set when everything the app keeps is being removed: nothing is written to disk again.
    @ObservationIgnored public private(set) var savingStopped = false

    /// Never writes the list again (for removing everything the app keeps, just before quitting).
    public func stopSaving() { savingStopped = true }

    /// Where unfinished downloads' cookies are kept between launches (see `keepCookies(with:)`); nil: memory only.
    @ObservationIgnored public internal(set) var cookieKeeper: CookieKeeper?
    /// What `cookieKeeper` holds now, so only changes reach it.
    @ObservationIgnored var keptCookies: [UUID: KeptCookies] = [:]

    public func saveNow() {
        guard let stateURL, !savingStopped else { return }
        syncKeptCookies()
        var state = SavedState()
        state.items = items.map(\.withoutCredentials)
        state.queues = queues
        state.categories = categories
        state.groups = groups.isEmpty ? nil : groups
        quotaMeter.prune(keeping: max(24 * 3600, quota?.window ?? 0), at: clock())
        state.usage = quotaMeter
        do {
            try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoder.encode(state).write(to: stateURL, options: .atomic)
        } catch {
            NSLog("\(Branding.appName): could not save the download list: \(error)")
        }
    }

    /// The saved list, read only (for the command-line tool, while the app may be running). Nil if unreadable.
    public nonisolated static func readSaved(_ url: URL = defaultStateURL) -> SavedState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SavedState.self, from: data)
    }

    static func load(_ url: URL?) -> SavedState {
        guard let url, let data = try? Data(contentsOf: url) else { return SavedState() }
        if let state = try? decoder.decode(SavedState.self, from: data) { return state }
        let backup = url.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.copyItem(at: url, to: backup)
        NSLog("\(Branding.appName): could not read \(url.lastPathComponent); kept a copy as \(backup.lastPathComponent)")
        return SavedState()
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

// MARK: - Download allowance

extension DownloadCenter {
    /// Works out whether downloads may run under the allowance, stopping or restarting them as needed.
    /// Runs after every bit of progress; the app also calls it now and then (the period moves on with time).
    public func checkQuota() {
        let now = clock()
        if let until = quotaOverrideUntil, now >= until { quotaOverrideUntil = nil }
        guard let quota else {
            if quotaState != .open {
                setQuotaState(.open)
                pump()
            }
            return
        }
        if let until = quotaOverrideUntil {
            setQuotaState(.overridden(until: until))
            return
        }
        if quotaMeter.used(within: quota.window, at: now) < quota.maxBytes {
            if quotaState != .open {
                setQuotaState(.open)
                pump()
            }
            return
        }
        switch quotaState {
        case .asking:
            return
        case .holding:
            setQuotaState(.holding(until: quotaMeter.freesUp(quota, at: now)))
        case .open, .overridden:
            if asksBeforeQuotaStop && activeCount > 0 {
                setQuotaState(.asking)
                onQuotaReached?(.asking)
            } else {
                stopForQuota()
            }
        }
    }

    /// Stops running downloads until the allowance frees up; they start again on their own then.
    public func stopForQuota() {
        guard let quota else { return }
        let until = quotaMeter.freesUp(quota, at: clock())
        let time = until.formatted(date: Calendar.current.isDateInToday(until) ? .omitted : .abbreviated, time: .shortened)
        for item in items where item.status == .downloading {
            if let task = tasks.removeValue(forKey: item.id), let i = index(item.id) {
                task.pause()
                items[i] = task.snapshot
            }
            if let i = index(item.id) {
                items[i].status = .queued
                items[i].errorMessage = String(localized: "Waiting for the download allowance (until \(time)).")
            }
            speeds[item.id] = nil
            connections[item.id] = nil
        }
        setQuotaState(.holding(until: until))
        onQuotaReached?(quotaState)
        scheduleSave()
    }

    /// Lets downloads go past the allowance until the current period is over.
    public func keepDownloadingPastQuota() {
        guard let quota else { return }
        quotaOverrideUntil = clock().addingTimeInterval(quota.window)
        setQuotaState(.overridden(until: quotaOverrideUntil!))
        for i in items.indices where items[i].status == .queued && items[i].errorMessage.map(Self.isAllowanceWait) == true {
            items[i].errorMessage = nil
        }
        pump()
    }

    /// Whether a message is the "waiting for the download allowance" one, in whatever language it was written.
    private static func isAllowanceWait(_ message: String) -> Bool {
        let marker = "\u{1}"
        let sample = String(localized: "Waiting for the download allowance (until \(marker)).")
        guard let range = sample.range(of: marker) else { return false }
        let head = sample[..<range.lowerBound], tail = sample[range.upperBound...]
        return message.hasPrefix(head) && message.hasSuffix(tail)
    }

    private func setQuotaState(_ state: QuotaState) {
        if quotaState != state { quotaState = state }
        if state == .open {
            for i in items.indices where items[i].status == .queued && items[i].errorMessage.map(Self.isAllowanceWait) == true {
                items[i].errorMessage = nil
            }
        }
        // Look again when the period moves on far enough.
        let wake: Date? = switch state {
        case .holding(let until), .overridden(let until): until
        default: nil
        }
        guard let wake, quotaCheckScheduled != wake else { return }
        quotaCheckScheduled = wake
        let delay = max(1, wake.timeIntervalSince(clock()) + 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.quotaCheckScheduled == wake else { return }
                self.quotaCheckScheduled = nil
                self.checkQuota()
            }
        }
    }
}

// MARK: - Synchronization

extension DownloadCenter {
    /// Asks the server whether each finished download changed since it was downloaded,
    /// and downloads the changed ones again (the old file goes to the Trash when the new one is in place).
    @discardableResult
    public func checkForNewerVersions(_ ids: [UUID]) async -> SyncSummary {
        var summary = SyncSummary()
        let session = network.session()
        for id in ids {
            guard let item = item(id), item.status == .completed else { continue }
            let result: VersionCheck
            do {
                let now = try await LinkProbe.probe(item.url, headers: item.headers, referrer: item.referrer, session: session)
                result = VersionCheck.compare(before: item.server, now: now, ignoringDateChanges: ignoresDateChanges)
            } catch {
                result = .unknown(error.localizedDescription)
            }
            guard let i = index(id), items[i].status == .completed else { continue }
            items[i].lastChecked = clock()
            switch result {
            case .unchanged:
                summary.unchanged.append(id)
            case .unknown(let why):
                summary.unknown[id] = why
            case .changed:
                summary.updated.append(id)
                downloadAgain(id)
            }
        }
        scheduleSave()
        return summary
    }

    /// Downloads a finished file again under the same name, replacing it when done.
    func downloadAgain(_ id: UUID) {
        guard let i = index(id), tasks[id] == nil else { return }
        items[i].segments = []
        items[i].streamedBytes = 0
        items[i].server = nil
        items[i].dateCompleted = nil
        items[i].replacesExisting = true
        items[i].status = .queued
        items[i].errorMessage = String(localized: "A newer version is on the server; downloading it again.")
        pump()
    }

    private func synchronize(_ queueID: String) {
        guard syncing.insert(queueID).inserted else { return }
        let finished = items.filter { $0.queueID == queueID && $0.status == .completed }.map(\.id)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let summary = await self.checkForNewerVersions(finished)
            self.syncing.remove(queueID)
            guard let q = self.queues.firstIndex(where: { $0.id == queueID }) else { return }
            self.queues[q].lastSync = self.clock()
            self.onSynced?(self.queues[q], summary)
            // Nothing left to download: the queue is done.
            let busy = self.items.contains { $0.queueID == queueID && ($0.status.isActive || self.retryWaiting.contains($0.id)) }
            if !busy, self.queues[q].isRunning == true {
                self.queues[q].isRunning = nil
                self.onQueueFinished?(self.queues[q])
            }
            self.scheduleSave()
        }
    }
}

// MARK: - Kept cookies (see KeptCookies)

extension DownloadCenter {
    /// Starts keeping unfinished downloads' cookies with `keeper`: puts back those kept last time and forgets the ones
    /// no longer needed. Call before downloads start. With nil, forgets every kept cookie and stops keeping them.
    public func keepCookies(with keeper: CookieKeeper?) {
        guard let keeper else {
            if let old = cookieKeeper { for id in old.keptIDs() { old.forget(id) } }
            cookieKeeper = nil
            keptCookies = [:]
            return
        }
        cookieKeeper = keeper
        keptCookies = [:]
        for id in keeper.keptIDs() {
            guard let index = items.firstIndex(where: { $0.id == id }), items[index].status != .completed,
                  let kept = keeper.cookies(for: id) else { keeper.forget(id); continue }
            kept.apply(to: &items[index])
            keptCookies[id] = KeptCookies(of: items[index])
        }
        syncKeptCookies()
    }

    /// Keeps the cookies of unfinished downloads that changed, and forgets finished and removed ones.
    func syncKeptCookies() {
        guard let keeper = cookieKeeper else { return }
        var wanted: [UUID: KeptCookies] = [:]
        for item in items where item.status != .completed {
            if let kept = KeptCookies(of: item) { wanted[item.id] = kept }
        }
        for (id, kept) in wanted where keptCookies[id] != kept { keeper.keep(kept, for: id) }
        for id in keptCookies.keys where wanted[id] == nil { keeper.forget(id) }
        keptCookies = wanted
    }
}
