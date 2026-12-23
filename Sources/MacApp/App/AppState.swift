import AppKit
import BrowserBridge
import DownloadEngine
import Observation
import SwiftUI
import UserNotifications

/// The product name comes from Info.plist (set from branding.env by scripts/build-app.sh).
enum AppInfo {
    static var name: String { Branding.appName }
}

/// A field the Find field looks in.
enum FindField: String, CaseIterable, Identifiable {
    case name, note, site, address, referrer
    var id: String { rawValue }
    var title: String {
        switch self {
        case .name: return String(localized: "Name")
        case .note: return String(localized: "Description")
        case .site: return String(localized: "Site")
        case .address: return String(localized: "Address")
        case .referrer: return String(localized: "Referring Page")
        }
    }
    func value(of item: DownloadItem) -> String {
        switch self {
        case .name: return item.displayName
        case .note: return item.note
        case .site: return item.url.host ?? ""
        case .address: return item.url.absoluteString
        case .referrer: return item.referrer ?? ""
        }
    }
}

/// Which downloads the list shows.
enum ListFilter: Hashable {
    case all, downloading, unfinished, finished
    case category(String)
    case uncategorized
    case queue(String)

    var title: String {
        switch self {
        case .all: return String(localized: "All Downloads")
        case .downloading: return String(localized: "Downloading")
        case .unfinished: return String(localized: "Unfinished")
        case .finished: return String(localized: "Finished")
        case .category: return String(localized: "Category")
        case .uncategorized: return String(localized: "Other")
        case .queue: return String(localized: "Queue")
        }
    }

    func includes(_ item: DownloadItem) -> Bool {
        switch self {
        case .all: return true
        case .downloading: return item.status.isActive
        case .unfinished: return item.status != .completed
        case .finished: return item.status == .completed
        case .category(let id): return item.categoryID == id
        case .uncategorized: return item.categoryID == nil
        case .queue(let id): return item.queueID == id
        }
    }
}

/// What the Add sheet starts with.
struct AddRequest: Identifiable {
    let id = UUID()
    var url: String = ""
    var referrer: String?
}

/// App-wide state: the download centre, preferences (UserDefaults) and window-level UI state.
@MainActor
@Observable
final class AppState {
    let center: DownloadCenter
    @ObservationIgnored private let defaults = UserDefaults.standard

    var filter: ListFilter = .all
    var selection: Set<UUID> = []
    /// Find (⌘F): matches name, description, address and referring page.
    var searchText = ""
    var addRequest: AddRequest?
    var showInspector = false
    /// Links from a browser waiting for the user to pick (shown as a sheet).
    var linkBatch: IncomingBatch?
    /// A video waiting for the user to pick a quality (shown as a sheet).
    var mediaRequest: MediaRequest?
    /// Links waiting in a start window, by window.
    var startRequests: [UUID: StartRequest] = [:]
    /// Downloads to remove once the user confirms.
    var removeRequest: RemoveRequest?
    /// The queue whose settings sheet is open.
    var queueEditor: QueueEditRequest?
    /// A category being edited from the sidebar (its id).
    var categoryEditor: CategoryEditRequest?
    @ObservationIgnored var lastScheduleCheck = Date()
    @ObservationIgnored var schedulerTimer: Timer?
    /// A sleep / shut down / quit about to happen after a download, with its countdown.
    /// A countdown to sleep, shut down or quit. It runs on its own timer, not the window's: a window on a locked or
    /// sleeping screen isn't redrawn, and the countdown must still end then (that is when it matters most).
    var powerAction: PowerAction? {
        didSet {
            powerTimer?.invalidate()
            powerTimer = nil
            guard let action = powerAction else { return }
            let timer = Timer(fire: action.deadline, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.powerAction?.id == action.id else { return }
                    self.performPowerAction()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            powerTimer = timer
        }
    }
    @ObservationIgnored private var powerTimer: Timer?
    /// Addresses from the command line's --quit-when-done that haven't finished yet (see `commandDownloadEnded`).
    @ObservationIgnored var quitWhenDone: Set<URL> = []
    @ObservationIgnored var quitWhenDoneOutcome = (finished: 0, failed: 0)
    /// Windows to open; the menu-bar item (always present) opens them.
    @ObservationIgnored var pendingWindows: [AppWindow] = []
    /// The topic the Help window shows.
    var helpTopic: HelpTopic = .start
    /// Windows opened in this run, so ones macOS restores from an earlier run close themselves.
    @ObservationIgnored var openedThisRun: Set<UUID> = []
    /// Download windows to minimize as soon as they open.
    @ObservationIgnored var minimizeOnOpen: Set<UUID> = []
    let videoTools = VideoTools()
    let logins = Logins()
    /// Site grabber projects: saved ones (for the sidebar), and the ones open or running now.
    @ObservationIgnored let grabberStore = GrabberProjectStore()
    var grabberProjects: [GrabberProject] = []
    /// The user's own grabber file filters.
    var grabberFilters: [FileKinds.Filter] = [] { didSet { if grabberFilters != oldValue { try? grabberStore.saveFilters(grabberFilters) } } }
    var grabberRuns: [UUID: GrabberRun] = [:]
    /// Projects whose window is open (a scheduled run skips one being edited).
    var grabberWindowsOpen: Set<UUID> = []
    /// The project whose schedule sheet is open.
    var grabberScheduleEditor: UUID?
    /// A download waiting for a fresh link from the browser ("Refresh Download Address").
    var refreshTarget: RefreshTarget?
    /// A download waiting for the user to log in.
    var loginRequest: LoginRequest?
    /// Bumped to ask the menu-bar item (which can always open windows) to bring the main window up.
    var windowRequests = 0
    let browsers = BrowserConnections()

    var downloadFolder: URL {
        didSet { defaults.set(downloadFolder.path, forKey: "downloadFolder"); center.defaultFolder = downloadFolder }
    }
    var connectionsPerDownload: Int {
        didSet { defaults.set(connectionsPerDownload, forKey: "connections"); center.defaultConnections = connectionsPerDownload }
    }
    var simultaneousDownloads: Int {
        didSet { defaults.set(simultaneousDownloads, forKey: "simultaneous"); center.setMaxSimultaneous(simultaneousDownloads) }
    }
    var limitEnabled: Bool { didSet { defaults.set(limitEnabled, forKey: "limitEnabled"); applyLimit() } }
    /// Kilobytes per second.
    var limitKBps: Int { didSet { defaults.set(limitKBps, forKey: "limitKBps"); applyLimit() } }
    /// Whether the limit for all downloads is on when the app opens.
    var limitAtLaunch: LimitAtLaunch { didSet { defaults.set(limitAtLaunch.rawValue, forKey: "limitAtLaunch") } }
    /// The limit a single download's window starts with when you switch its limit on.
    var perDownloadLimitKBps: Int { didSet { defaults.set(perDownloadLimitKBps, forKey: "perDownloadLimitKBps") } }
    /// Show a speed-limit switch on the download window itself, not only in its Speed Limit tab.
    var showLimitInWindow: Bool { didSet { defaults.set(showLimitInWindow, forKey: "showLimitInWindow") } }
    var useCategoryFolders: Bool {
        didSet { defaults.set(useCategoryFolders, forKey: "categoryFolders"); center.useCategoryFolders = useCategoryFolders }
    }
    /// Keep unfinished downloads in a folder of their own. Off (the default): each is a `.partial` file next to
    /// where it will be saved.
    var keepUnfinishedApart: Bool {
        didSet { defaults.set(keepUnfinishedApart, forKey: "unfinishedApart"); applyUnfinishedFolder() }
    }
    /// The folder for unfinished downloads (used while `keepUnfinishedApart` is on).
    var unfinishedFolder: URL {
        didSet {
            if unfinishedFolder.standardizedFileURL == Self.defaultUnfinishedFolder.standardizedFileURL {
                defaults.removeObject(forKey: "unfinishedFolder")
            } else {
                defaults.set(unfinishedFolder.path, forKey: "unfinishedFolder")
            }
            applyUnfinishedFolder()
        }
    }
    /// `~/Library/Application Support/<product name>/Unfinished Downloads`.
    static var defaultUnfinishedFolder: URL { Branding.supportFolder.appendingPathComponent("Unfinished Downloads", isDirectory: true) }
    private func applyUnfinishedFolder() { center.unfinishedFolder = keepUnfinishedApart ? unfinishedFolder : nil }
    var notifyWhenDone: Bool { didSet { defaults.set(notifyWhenDone, forKey: "notify") } }
    var watchClipboard: Bool { didSet { defaults.set(watchClipboard, forKey: "watchClipboard"); clipboard.isEnabled = watchClipboard } }
    /// Show the link list for every browser request, not only for "all links" ones.
    var askBeforeBrowserDownloads: Bool { didSet { defaults.set(askBeforeBrowserDownloads, forKey: "askBrowser") } }
    var videoQuality: VideoQuality { didSet { defaults.set(videoQuality.rawValue, forKey: "videoQuality") } }
    /// Subtitle languages saved with videos when the site has them ("en, de"); empty saves none.
    var subtitleLanguages: String { didSet { defaults.set(subtitleLanguages, forKey: "subtitleLanguages") } }
    /// How many videos of a new playlist download at the same time (each playlist can change its own).
    var playlistSimultaneous: Int { didSet { defaults.set(playlistSimultaneous, forKey: "playlistSimultaneous") } }
    var subtitleList: [String] {
        subtitleLanguages.split(whereSeparator: { $0 == "," || $0 == " " || $0 == ";" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    /// Settings › Downloads.
    var showStartWindow: Bool { didSet { defaults.set(showStartWindow, forKey: "showStartWindow") } }
    var startWhileAsking: Bool { didSet { defaults.set(startWhileAsking, forKey: "startWhileAsking") } }
    /// …except on a connection that costs per byte (a phone's hotspot, Low Data Mode).
    var earlyStartSkipsMetered: Bool { didSet { defaults.set(earlyStartSkipsMetered, forKey: "earlyStartSkipsMetered") } }
    let connectionCost = ConnectionCost()
    /// Whether a link that arrives now starts downloading behind its start window.
    var startsEarlyNow: Bool { startWhileAsking && !(earlyStartSkipsMetered && connectionCost.isMetered) }
    var progressWindowStart: WindowStart { didSet { defaults.set(progressWindowStart.rawValue, forKey: "progressWindow") } }
    var showCompleteWindow: Bool { didSet { defaults.set(showCompleteWindow, forKey: "showCompleteWindow") } }
    var duplicateAction: DuplicateAction { didSet { defaults.set(duplicateAction.rawValue, forKey: "duplicateAction") } }
    var ignoreDateChanges: Bool {
        didSet { defaults.set(ignoreDateChanges, forKey: "ignoreDateChanges"); center.ignoresDateChanges = ignoreDateChanges }
    }
    /// The queue last picked in a start window or the Add sheet (where "Download Later" puts things).
    var lastQueueID: String { didSet { defaults.set(lastQueueID, forKey: "lastQueue") } }
    var doubleClickAction: DoubleClickAction { didSet { defaults.set(doubleClickAction.rawValue, forKey: "doubleClick") } }
    /// Ask before removing downloads from the list.
    var confirmRemoval: Bool { didSet { defaults.set(confirmRemoval, forKey: "confirmRemoval") } }
    /// Settings › Proxy.
    var proxy: ProxySettings {
        didSet {
            defaults.set(try? JSONEncoder().encode(proxy), forKey: "proxy")
            // The password goes to the Keychain only (the settings above leave it out).
            if proxy.socksPassword != oldValue.socksPassword { logins.keychain.saveProxyPassword(proxy.socksPassword ?? "") }
            center.network.proxy = proxy
        }
    }
    /// The download allowance (Settings › Connections).
    var quotaEnabled: Bool { didSet { defaults.set(quotaEnabled, forKey: "quotaEnabled"); applyQuota() } }
    var quotaMB: Int { didSet { defaults.set(quotaMB, forKey: "quotaMB"); applyQuota() } }
    var quotaHours: Int { didSet { defaults.set(quotaHours, forKey: "quotaHours"); applyQuota() } }
    var quotaAsks: Bool { didSet { defaults.set(quotaAsks, forKey: "quotaAsks"); applyQuota() } }
    /// Sites that get a different number of connections per download.
    var serverRules: [ServerConnectionRule] {
        didSet {
            defaults.set(try? JSONEncoder().encode(serverRules), forKey: "serverRules")
            center.serverRules = serverRules
        }
    }
    /// Sounds per event (a system sound's name; missing means none).
    var sounds: [String: String] { didSet { defaults.set(sounds, forKey: "sounds") } }
    /// A program run on each finished file (e.g. a virus scanner), and its arguments (%f is the file).
    var scanProgram: String { didSet { defaults.set(scanProgram, forKey: "scanProgram") } }
    var scanArguments: String { didSet { defaults.set(scanArguments, forKey: "scanArguments") } }
    /// Don't let the Mac go to sleep on its own while downloading (or between a scheduled wake and its queue's start).
    var keepAwake: Bool { didSet { defaults.set(keepAwake, forKey: "keepAwake") } }
    /// Keep unfinished downloads' cookies in the Keychain, so a download that needs a site's sign-in (e.g. a web
    /// player's video) can still resume after the app restarts. Off: cookies are kept in memory only.
    var keepDownloadCookies: Bool {
        didSet {
            defaults.set(keepDownloadCookies, forKey: "keepDownloadCookies")
            center.keepCookies(with: keepDownloadCookies ? logins.keychain : nil)
        }
    }
    /// Look for a new version of the app every two weeks (when the build has an update feed).
    var autoCheckUpdates: Bool { didSet { defaults.set(autoCheckUpdates, forKey: "autoCheckUpdates") } }
    var lastUpdateCheck: Date? { didSet { defaults.set(lastUpdateCheck, forKey: "lastUpdateCheck") } }
    /// Folders chosen lately (start window, Add sheet, link list), newest first, to pick again without browsing.
    var recentFolders: [URL] { didSet { defaults.set(recentFolders.map(\.path), forKey: "recentFolders") } }
    /// Addresses typed into the Add sheet, newest first.
    var recentAddresses: [String] { didSet { defaults.set(recentAddresses, forKey: "recentAddresses") } }
    /// Closing a grabber window adds its checked files to the list (paused), unless they're there already.
    var grabberAddOnClose: Bool { didSet { defaults.set(grabberAddOnClose, forKey: "grabberAddOnClose") } }
    /// Cancelling two taken-over downloads from one site asks whether to leave that site (or address) to the browser.
    var askToLeaveToBrowser: Bool { didSet { defaults.set(askToLeaveToBrowser, forKey: "askToLeaveToBrowser") } }
    /// A download taken over from the browser came back as a web page: offer to let the browser download it.
    var askWhenPageArrives: Bool { didSet { defaults.set(askWhenPageArrives, forKey: "askWhenPageArrives") } }
    /// With the start window off: empty starts each link at once; a queue's id adds it there, paused.
    var quietQueueID: String { didSet { defaults.set(quietQueueID, forKey: "quietQueue") } }
    var checkingForUpdates = false
    /// Bumped by View › Reset List Columns: the list goes back to its default columns, order and widths.
    var columnsReset = 0
    /// Edit › Find Options: which fields the Find field looks in, and how it matches.
    var findFields: Set<FindField> { didSet { defaults.set(findFields.map(\.rawValue).sorted(), forKey: "findFields") } }
    var findMatchCase: Bool { didSet { defaults.set(findMatchCase, forKey: "findMatchCase") } }
    var findWholeText: Bool { didSet { defaults.set(findWholeText, forKey: "findWholeText") } }
    @ObservationIgnored let sleepGuard = SleepGuard()
    @ObservationIgnored var lastWakeReminder: Date?
    /// The floating window links can be dropped on. Reopens at launch when it was open.
    var showDropTarget: Bool {
        didSet {
            defaults.set(showDropTarget, forKey: "showDropTarget")
            if showDropTarget { open(.dropTarget) }
        }
    }
    var listTextSize: ListTextSize { didSet { defaults.set(listTextSize.rawValue, forKey: "listTextSize") } }
    /// Sites whose downloads stay in the browser (read by the browser helper too).
    var browserExceptions: [String] { didSet { defaults.set(browserExceptions, forKey: CaptureExceptions.defaultsKey) } }
    /// Captured downloads cancelled per site this session, to offer an exception the second time.
    @ObservationIgnored var cancelledCaptures: [String: Int] = [:]
    /// Give finished files the server's date instead of today's.
    var useServerFileDate: Bool {
        didSet { defaults.set(useServerFileDate, forKey: "serverFileDate"); DownloadTask.usesServerFileDate = useServerFileDate }
    }
    var userAgent: String {
        didSet { defaults.set(userAgent, forKey: "userAgent"); DownloadTask.userAgent = userAgent.isEmpty ? nil : userAgent }
    }

    @ObservationIgnored private let clipboard = ClipboardWatcher()
    @ObservationIgnored private var spoolWatcher: SpoolWatcher?
    @ObservationIgnored private var waitingBatches: [IncomingBatch] = []
    @ObservationIgnored private var waitingMedia: [MediaRequest] = []

    init() {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        let folder = defaults.string(forKey: "downloadFolder").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? downloads
        // Every session keeps servers' cookies in memory only (URLSession.inMemory); older versions used the system's
        // jar, which keeps them in ~/Library/Cookies. Empty it, so nothing of those stays on disk.
        HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        center = DownloadCenter(stateURL: DownloadCenter.defaultStateURL, defaultFolder: folder)
        downloadFolder = folder
        connectionsPerDownload = defaults.object(forKey: "connections") as? Int ?? 8
        simultaneousDownloads = defaults.object(forKey: "simultaneous") as? Int ?? 3
        let atLaunch = defaults.string(forKey: "limitAtLaunch").flatMap(LimitAtLaunch.init(rawValue:)) ?? .asLeft
        limitAtLaunch = atLaunch
        switch atLaunch {
        case .asLeft: limitEnabled = defaults.object(forKey: "limitEnabled") as? Bool ?? false
        case .on: limitEnabled = true
        case .off: limitEnabled = false
        }
        perDownloadLimitKBps = defaults.object(forKey: "perDownloadLimitKBps") as? Int ?? 512
        showLimitInWindow = defaults.object(forKey: "showLimitInWindow") as? Bool ?? false
        limitKBps = defaults.object(forKey: "limitKBps") as? Int ?? 1024
        useCategoryFolders = defaults.object(forKey: "categoryFolders") as? Bool ?? false
        keepUnfinishedApart = defaults.object(forKey: "unfinishedApart") as? Bool ?? false
        unfinishedFolder = defaults.string(forKey: "unfinishedFolder").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultUnfinishedFolder
        notifyWhenDone = defaults.object(forKey: "notify") as? Bool ?? true
        watchClipboard = defaults.object(forKey: "watchClipboard") as? Bool ?? false
        askBeforeBrowserDownloads = defaults.object(forKey: "askBrowser") as? Bool ?? false
        videoQuality = defaults.string(forKey: "videoQuality").flatMap(VideoQuality.init(rawValue:)) ?? .ask
        subtitleLanguages = defaults.string(forKey: "subtitleLanguages") ?? ""
        playlistSimultaneous = (defaults.object(forKey: "playlistSimultaneous") as? Int)
            .map { min(DownloadGroup.simultaneousRange.upperBound, max(1, $0)) } ?? DownloadGroup.defaultSimultaneous
        showStartWindow = defaults.object(forKey: "showStartWindow") as? Bool ?? true
        startWhileAsking = defaults.object(forKey: "startWhileAsking") as? Bool ?? true
        earlyStartSkipsMetered = defaults.object(forKey: "earlyStartSkipsMetered") as? Bool ?? true
        progressWindowStart = defaults.string(forKey: "progressWindow").flatMap(WindowStart.init(rawValue:)) ?? .normal
        showCompleteWindow = defaults.object(forKey: "showCompleteWindow") as? Bool ?? true
        duplicateAction = defaults.string(forKey: "duplicateAction").flatMap(DuplicateAction.init(rawValue:)) ?? .ask
        ignoreDateChanges = defaults.object(forKey: "ignoreDateChanges") as? Bool ?? false
        userAgent = defaults.string(forKey: "userAgent") ?? ""
        useServerFileDate = defaults.object(forKey: "serverFileDate") as? Bool ?? false
        browserExceptions = defaults.stringArray(forKey: CaptureExceptions.defaultsKey) ?? []
        sounds = defaults.dictionary(forKey: "sounds") as? [String: String] ?? [:]
        recentFolders = (defaults.stringArray(forKey: "recentFolders") ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
        let fields = Set((defaults.stringArray(forKey: "findFields") ?? []).compactMap(FindField.init(rawValue:)))
        findFields = fields.isEmpty ? Set(FindField.allCases) : fields
        findMatchCase = defaults.bool(forKey: "findMatchCase")
        findWholeText = defaults.bool(forKey: "findWholeText")
        recentAddresses = defaults.stringArray(forKey: "recentAddresses") ?? []
        grabberAddOnClose = defaults.bool(forKey: "grabberAddOnClose")
        askToLeaveToBrowser = defaults.object(forKey: "askToLeaveToBrowser") as? Bool ?? true
        askWhenPageArrives = defaults.object(forKey: "askWhenPageArrives") as? Bool ?? true
        quietQueueID = defaults.string(forKey: "quietQueue") ?? ""
        scanProgram = defaults.string(forKey: "scanProgram") ?? ""
        scanArguments = defaults.string(forKey: "scanArguments") ?? "%f"
        showDropTarget = defaults.object(forKey: "showDropTarget") as? Bool ?? false
        keepAwake = defaults.object(forKey: "keepAwake") as? Bool ?? true
        keepDownloadCookies = defaults.object(forKey: "keepDownloadCookies") as? Bool ?? true
        autoCheckUpdates = defaults.object(forKey: "autoCheckUpdates") as? Bool ?? true
        lastUpdateCheck = defaults.object(forKey: "lastUpdateCheck") as? Date
        listTextSize = defaults.string(forKey: "listTextSize").flatMap(ListTextSize.init(rawValue:)) ?? .standard
        serverRules = defaults.data(forKey: "serverRules").flatMap { try? JSONDecoder().decode([ServerConnectionRule].self, from: $0) } ?? []
        quotaEnabled = defaults.object(forKey: "quotaEnabled") as? Bool ?? false
        quotaMB = defaults.object(forKey: "quotaMB") as? Int ?? 2048
        quotaHours = defaults.object(forKey: "quotaHours") as? Int ?? 24
        quotaAsks = defaults.object(forKey: "quotaAsks") as? Bool ?? true
        proxy = defaults.data(forKey: "proxy").flatMap { try? JSONDecoder().decode(ProxySettings.self, from: $0) } ?? ProxySettings()
        confirmRemoval = defaults.object(forKey: "confirmRemoval") as? Bool ?? true
        lastQueueID = defaults.string(forKey: "lastQueue") ?? DownloadQueue.mainID
        doubleClickAction = defaults.string(forKey: "doubleClick").flatMap(DoubleClickAction.init(rawValue:)) ?? .openOrResume
        center.ignoresDateChanges = ignoreDateChanges
        DownloadTask.userAgent = userAgent.isEmpty ? nil : userAgent
        DownloadTask.usesServerFileDate = useServerFileDate
        center.mediaTools = videoTools.tools
        videoTools.startDailyChecks()

        center.defaultConnections = connectionsPerDownload
        center.serverRules = serverRules
        center.useCategoryFolders = useCategoryFolders
        applyUnfinishedFolder()
        center.setMaxSimultaneous(simultaneousDownloads)
        applyLimit()
        center.onFinished = { [weak self] item in self?.finished(item) }
        reloadGrabberProjects()
        center.onQueueFinished = { [weak self] queue in self?.queueFinished(queue) }
        center.onQuotaReached = { [weak self] state in self?.quotaReached(state) }
        center.onSynced = { [weak self] queue, summary in self?.queueSynced(queue, summary) }
        center.onQueueStarted = { [weak self] _ in self?.play(.queueStarted) }
        if showDropTarget { open(.dropTarget) }
        applyQuota()
        let keychain = logins.keychain
        if proxy.socksLogin != nil { proxy.socksPassword = keychain.proxyPassword() }
        center.network = NetworkOptions(login: { id, url in keychain.login(for: id, url: url) }, proxy: proxy)
        center.onRemoved = { ids in for id in ids { keychain.removeDownload(id) } }
        // Before anything starts: cookies kept from the last run go back to their downloads (or are all forgotten).
        center.keepCookies(with: keepDownloadCookies ? keychain : nil)
        center.onAddressLogin = { id, login in keychain.saveDownload(id, user: login.user.isEmpty ? "anonymous" : login.user, password: login.password) }
        clipboard.onURL = { [weak self] url in
            self?.arrived(StartRequest(link: IncomingLink(url: url), fromBrowser: false))
        }
        clipboard.isEnabled = watchClipboard
        center.pump()
        browsers.repairOutdated()
        spoolWatcher = SpoolWatcher { [weak self] requests in
            MainActor.assumeIsolated { self?.receive(requests) }
        }
        spoolWatcher?.start()
        startScheduler()
        // Quitting (any way: the menu, the Dock, a when-done action, --quit-when-done): running downloads stop and
        // the list is saved with what they have written, so they carry on from there at the next launch.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.center.stopForQuit() }
        }
        // For scripts/dev/preview-windows.sh: open one window by name once a link has arrived.
        if let window = ProcessInfo.processInfo.environment["APP_PREVIEW_WINDOW"] {
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self, window.hasPrefix("settings-") || !self.center.items.isEmpty else { return }
                    timer.invalidate()
                    self.openPreview(window)
                    if let size = ProcessInfo.processInfo.environment["APP_PREVIEW_SIZE"], !size.isEmpty { self.resizePreviewWindows(size) }
                }
            }
        }
    }

    // MARK: - Browser requests

    /// Requests the browser extension left in the spool folder (through the native host).
    func receive(_ requests: [BrowserRequest]) {
        for request in requests {
            if let command = request.command {
                // From the app's own command-line tool (the browser helper never passes these on).
                handleCommand(request, command)
                continue
            }
            if request.type == "grab" {
                // "Explore this site…" from the browser: a new grabber project from that page.
                if let page = request.pageURL.flatMap(URL.init(string:)), ["http", "https"].contains(page.scheme?.lowercased() ?? "") {
                    let id = newGrabberProject(address: page, browserCookies: request.items?.first?.cookies, browser: request.browser)
                    // Only for scripts/e2e-chrome.sh (its own test copy): explore at once, as if Explore were clicked.
                    if defaults.bool(forKey: "testExploreGrabsAtOnce"), let run = grabberRuns[id] {
                        run.project.rules.politeDelay = 0
                        run.explore(app: self)
                    }
                    NSApp.activate(ignoringOtherApps: true)
                }
                continue
            }
            guard let batch = IncomingBatch(request) else { continue }
            // A playlist or manifest sent as ordinary media (e.g. from the right-click menu) is a stream too.
            let streamLinks = batch.kind == "media" ? batch.links.filter { MediaResolver.source(for: $0.url) != .extractor } : []
            if batch.kind == "stream" || batch.kind == "page-video" || !streamLinks.isEmpty {
                for link in batch.kind == "media" ? streamLinks : batch.links {
                    let source: MediaPlan.Source = batch.kind == "page-video" ? .extractor : MediaResolver.source(for: link.url)
                    showMedia(MediaRequest(source: source, address: link.url, headers: Self.mediaHeaders(link, source: source),
                                           referrer: link.referrer, title: batch.pageTitle), fromBrowser: true, quality: batch.quality)
                }
                let rest = batch.kind == "media" ? batch.links.filter { !streamLinks.contains($0) } : []
                if !rest.isEmpty { add(rest, start: true) }
                continue
            }
            if batch.kind == "links" || askBeforeBrowserDownloads || (showStartWindow && batch.links.count > StartRequest.maxWindows) {
                waitingBatches.append(batch)
            } else {
                for link in batch.links {
                    var start = StartRequest(link: link, pageTitle: batch.pageTitle, fromBrowser: true)
                    start.captured = batch.kind == "capture"
                    start.browser = batch.browser
                    arrived(start)
                }
            }
        }
        showNextBatch()
    }

    /// Shows a list of links to pick from (pasted, imported).
    func showLinks(_ batch: IncomingBatch) {
        waitingBatches.append(batch)
        showNextBatch()
    }

    /// Every web address in the clipboard, to pick from.
    func addLinksFromClipboard() {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        if let batch = IncomingBatch(kind: "links", urls: LinkText.urls(in: text), title: String(localized: "Links from the clipboard")) {
            showLinks(batch)
        } else {
            let alert = NSAlert()
            alert.messageText = String(localized: "No web addresses in the clipboard")
            alert.informativeText = String(localized: "Copy text that contains links (http or https), then try again.")
            alert.runModal()
        }
    }

    func exportList(asText: Bool) {
        let panel = NSSavePanel()
        panel.title = asText ? String(localized: "Export Addresses") : String(localized: "Export Download List")
        panel.nameFieldStringValue = asText ? "\(AppInfo.name) addresses.txt" : "\(AppInfo.name) downloads.json"
        panel.allowedContentTypes = [asText ? .plainText : .json]
        // What to export: everything, the selection, or one queue.
        let all = center.items.filter { $0.awaitingStart != true }
        var scopes: [(String, [DownloadItem])] = [(String(localized: "All downloads (\(all.count))"), all)]
        if !selection.isEmpty { scopes.append((String(localized: "The selected downloads (\(selectedItems.count))"), selectedItems)) }
        for queue in center.queues {
            let inQueue = all.filter { $0.queueID == queue.id }
            scopes.append((String(localized: "Queue “\(queue.name)” (\(inQueue.count))"), inQueue))
        }
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: scopes.map(\.0))
        popup.selectItem(at: selection.isEmpty ? 0 : 1)
        let label = NSTextField(labelWithString: String(localized: "Export:"))
        let accessory = NSStackView(views: [label, popup])
        accessory.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        panel.accessoryView = accessory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let items = scopes[max(0, popup.indexOfSelectedItem)].1
        do {
            if asText {
                try ExportedList.text(items).write(to: url, atomically: true, encoding: .utf8)
            } else {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(ExportedList(items: items, queues: center.queues)).write(to: url, options: .atomic)
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// Finds unfinished-download files no download owns any more, and offers to move them to the Trash.
    func cleanUpLeftoverParts() {
        var folders = [center.defaultFolder] + center.categories.map { center.folder(for: $0) }
        folders += center.items.map(\.folder) + center.items.compactMap(\.unfinishedFolder) + [unfinishedFolder]
        let found = LeftoverParts.find(in: folders, keeping: center.items)
        let alert = NSAlert()
        guard !found.files.isEmpty else {
            alert.messageText = String(localized: "No leftover parts")
            alert.informativeText = String(localized: "Every unfinished-download file in your download folders belongs to a download in the list.")
            alert.runModal()
            return
        }
        let size = ByteCountFormatter.string(fromByteCount: found.bytes, countStyle: .file)
        let parts = String(localized: "\(found.files.count) leftover parts")
        alert.messageText = String(localized: "Move \(parts) (\(size)) to the Trash?")
        let shown = found.files.prefix(8).map { "• " + $0.deletingLastPathComponent().lastPathComponent + "/" + $0.lastPathComponent }
        alert.informativeText = String(localized: "These were left by downloads no longer in the list, so they can't be resumed:") + "\n"
            + shown.joined(separator: "\n") + (found.files.count > 8 ? "\n" + String(localized: "…and \(found.files.count - 8) more") : "")
        alert.addButton(withTitle: String(localized: "Move to Trash"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        NSWorkspace.shared.recycle(found.files) { _, error in
            if let error { Task { @MainActor in NSAlert(error: error).runModal() } }
        }
    }

    func importList() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import Downloads")
        panel.allowedContentTypes = [.json, .plainText, .text]
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let list = try? decoder.decode(ExportedList.self, from: data) {
            let added = center.importList(list)
            let alert = NSAlert()
            alert.messageText = added == 0 ? String(localized: "Nothing new to add") : String(localized: "Added \(Int(added)) downloads, paused")
            alert.informativeText = String(localized: "Finished downloads and links already in the list were skipped. Resume them, or start a queue.")
            alert.runModal()
        } else if let batch = IncomingBatch(kind: "links", urls: LinkText.urls(in: String(decoding: data, as: UTF8.self)),
                                            title: url.lastPathComponent) {
            showLinks(batch)
        } else {
            let alert = NSAlert()
            alert.messageText = String(localized: "No downloads found in “\(url.lastPathComponent)”")
            alert.runModal()
        }
    }

    /// Shows the next waiting link list, if no other is showing.
    func showNextBatch() {
        guard linkBatch == nil, !waitingBatches.isEmpty else { return }
        linkBatch = waitingBatches.removeFirst()
        open(.main)
    }

    /// Headers for reading a stream the way the page's player did: its cookies, user agent, referrer
    /// and origin (many video CDNs check them). Pages go to yt-dlp with the user agent and the site's
    /// cookies (when the extension sends them), so it sees the page as the signed-in user does.
    static func mediaHeaders(_ link: IncomingLink, source: MediaPlan.Source) -> [String: String] {
        if source == .extractor { return link.headers.filter { $0.key == "User-Agent" || $0.key == "Cookie" } }
        var headers = link.headers
        if let referrer = link.referrer, let page = URL(string: referrer), let scheme = page.scheme, let host = page.host {
            headers["Referer"] = referrer
            headers["Origin"] = "\(scheme)://\(host)" + (page.port.map { ":\($0)" } ?? "")
        }
        return headers
    }

    /// Opens the quality picker for a video, or (when set to take the best quality) adds it at once.
    func showMedia(_ request: MediaRequest, fromBrowser: Bool = false, quality: BrowserRequest.Quality? = nil) {
        // A playlist address always asks: the whole playlist, or just this video?
        if PlaylistLink.hasPlaylist(request.address), quality == nil || quality?.ask == true {
            waitingMedia.append(request)
            showNextMedia()
            return
        }
        // Picked in the browser's player menu: that quality (the nearest the source has), unless "Other qualities…".
        if let quality, quality.ask != true {
            let audio = quality.audioOnly == true
            let label = audio ? String(localized: "Audio only") : quality.height.map { "\($0)p" } ?? String(localized: "Best quality")
            var choice = MediaChoice(trackIDs: [], height: audio ? nil : quality.height, audioOnly: audio, label: label)
            if !audio, !subtitleList.isEmpty { choice.subtitleLanguages = subtitleList }
            center.addMedia(MediaPlan(source: request.source, address: request.address, choice: choice, title: request.title),
                            folder: request.folder, referrer: request.referrer, headers: request.headers)
            return
        }
        if fromBrowser, videoQuality == .best, quality?.ask != true {
            var choice = MediaChoice.best
            if !subtitleList.isEmpty { choice.subtitleLanguages = subtitleList }
            center.addMedia(MediaPlan(source: request.source, address: request.address, choice: choice, title: request.title),
                            folder: request.folder, referrer: request.referrer, headers: request.headers)
            return
        }
        waitingMedia.append(request)
        showNextMedia()
    }

    func showNextMedia() {
        guard mediaRequest == nil, !waitingMedia.isEmpty else { return }
        mediaRequest = waitingMedia.removeFirst()
        open(.main)
    }

    func add(_ links: [IncomingLink], folder: URL? = nil, start: Bool) {
        for link in links {
            center.add(url: link.url, fileName: link.fileName ?? "", folder: folder, referrer: link.referrer,
                       headers: link.headers, start: start)
        }
    }

    private func applyLimit() {
        center.setLimit(bytesPerSecond: limitEnabled ? Double(max(1, limitKBps)) * 1024 : nil)
    }

    // MARK: - Actions on the selection

    func matchesSearch(_ item: DownloadItem) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        let options: String.CompareOptions = findMatchCase ? [] : [.caseInsensitive, .diacriticInsensitive]
        return findFields.map { $0.value(of: item) }.contains { text in
            findWholeText ? text.compare(query, options: options) == .orderedSame : text.range(of: query, options: options) != nil
        }
    }

    /// The selected downloads; a selected playlist stands for all its videos.
    var selectedIDs: Set<UUID> { center.expand(selection) }
    var selectedItems: [DownloadItem] {
        let ids = selectedIDs
        return center.items.filter { ids.contains($0.id) }
    }

    /// What the main list shows: downloads that aren't in a playlist, and each playlist as one entry.
    var listEntries: [DownloadItem] {
        center.items.filter { $0.groupID == nil && $0.awaitingStart != true } + center.groups.map { playlistEntry($0) }
    }

    /// A playlist shown as a list row, with its totals.
    func playlistEntry(_ group: DownloadGroup) -> DownloadItem {
        let summary = center.summary(ofGroup: group.id)
        var item = DownloadItem(id: group.id, url: group.address, fileName: group.title, folder: group.folder,
                                categoryID: group.grabber == nil ? "video" : nil, queueID: "", dateAdded: group.dateAdded)
        item.status = summary.status   // (not in a queue: the playlist runs its videos itself)
        return item
    }

    func openFile(_ item: DownloadItem) {
        guard item.status == .completed else { return }
        NSWorkspace.shared.open(item.destination)
    }

    /// Properties for downloads; a playlist opens its own window instead.
    func showProperties(_ ids: Set<UUID>) {
        for id in ids.prefix(5) {
            open(center.group(id) != nil ? .playlist(id) : .properties(id))
        }
    }

    func reveal(_ items: [DownloadItem]) {
        let urls = items.map { item -> URL in
            item.status == .completed ? item.destination
                : (FileManager.default.fileExists(atPath: item.partialFile.path) ? item.partialFile : item.folder)
        }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func copyAddresses(_ items: [DownloadItem]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(items.map(\.url.absoluteString).joined(separator: "\n"), forType: .string)
        clipboard.ignoreCurrentContents()
    }

    /// Starts an Add sheet, pre-filled from the clipboard when it holds a web address.
    func beginAdd() {
        var request = AddRequest()
        if let s = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = URL(string: s), DownloadItem.schemes.contains(url.scheme?.lowercased() ?? "") {
            request.url = s
        }
        addRequest = request
    }

    /// scripts/dev/preview-windows.sh with PREVIEW_SIZE: once the windows are open, sizes each to its smallest
    /// ("min", as far as a person could drag it) or to "<width>x<height>", to see what stretches and what stays.
    private func resizePreviewWindows(_ size: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            let parts = size.split(separator: "x").compactMap { Double($0) }
            for window in NSApp.windows where window.isVisible && window.styleMask.contains(.titled) {
                var target = parts.count == 2 ? NSSize(width: parts[0], height: parts[1]) : window.contentMinSize
                target.width = max(target.width, window.contentMinSize.width)
                target.height = max(target.height, window.contentMinSize.height)
                if window.contentMaxSize.width > 0 { target.width = min(target.width, window.contentMaxSize.width) }
                if window.contentMaxSize.height > 0 { target.height = min(target.height, window.contentMaxSize.height) }
                if window.styleMask.contains(.resizable) { window.setContentSize(target) }
            }
        }
    }

    /// Raised by `openPreview` for scripts/dev/preview-windows.sh settings-<tab>; the main window then opens Settings.
    var previewSettingsRequests = 0

    private func openPreview(_ window: String) {
        if window.hasPrefix("settings-") {
            // The main window opens the Settings scene (it needs a view's openSettings action); no download needed.
            previewSettingsRequests += 1
            return
        }
        guard let newest = center.items.max(by: { $0.dateAdded < $1.dateAdded }) else { return }
        switch window {
        case "properties": open(.properties(newest.id))
        case "playlist":
            // scripts/dev/preview-windows.sh playlist: a paused 8-video playlist next to the sample download.
            let entries = (1...8).map { PlaylistEntry(url: URL(string: "https://example.com/watch?v=episode\($0)")!,
                                                      title: "Episode \($0): The Journey Continues", duration: Double(2400 + $0 * 60), index: $0) }
            let id = center.addPlaylist(title: "Sample Drama — Season 1", address: URL(string: "https://example.com/playlist")!,
                                        entries: entries, choice: .best, folder: center.defaultFolder.appendingPathComponent("Sample Drama"),
                                        maxSimultaneous: playlistSimultaneous, start: false)
            open(.main)
            open(.playlist(id))
        case "grabber", "grabber-results":
            // scripts/dev/preview-windows.sh grabber[-results]: a project on the preview's local server (its settings, or explored).
            newGrabberProject(address: URL(string: "http://127.0.0.1:8766/")!)
            if window == "grabber-results", let run = grabberRuns.values.first {
                run.project.rules.politeDelay = 0
                run.explore(app: self)
            }
        case "progress": showProgress(newest.id, always: true)
        case "queue", "queue-schedule", "queue-files":
            let id = center.addQueue(name: "Night")
            center.moveToQueue([newest.id], queueID: id)
            center.updateQueue(id) { $0.schedule = QueueSchedule(startAt: TimeOfDay(hour: 1, minute: 30), stopAt: TimeOfDay(hour: 7, minute: 0),
                                                                 days: [2, 3, 4, 5, 6]) }
            filter = .queue(id)
            open(.main)
            queueEditor = QueueEditRequest(queueID: id, tab: window == "queue" ? 0 : (window == "queue-schedule" ? 1 : 2))
        default: break
        }
    }

    // MARK: - Notifications

    /// A notification that isn't about one download (e.g. from the command line).
    func notify(title: String, body: String) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    func notify(_ item: DownloadItem) {
        guard notifyWhenDone else { return }
        // The app plays its own sound for this event: the notification stays quiet.
        let ownSound = sound(for: item.status == .completed ? .finished : .failed) != nil
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            if item.status == .completed {
                content.title = String(localized: "Download finished")
                content.body = item.fileName
            } else {
                content.title = String(localized: "Download failed")
                content.body = "\(item.displayName): \(item.errorMessage ?? String(localized: "Unknown error"))"
            }
            content.sound = ownSound ? nil : .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: item.id.uuidString, content: content, trigger: nil))
        }
    }
}

/// Watches the clipboard for web addresses that look like files (opt-in).
@MainActor
final class ClipboardWatcher {
    var onURL: ((URL) -> Void)?
    var isEnabled = false {
        didSet {
            timer?.invalidate()
            timer = nil
            guard isEnabled else { return }
            lastChange = NSPasteboard.general.changeCount // ignore what's there already
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.check() }
            }
        }
    }

    private var timer: Timer?
    private var lastChange = NSPasteboard.general.changeCount

    func ignoreCurrentContents() { lastChange = NSPasteboard.general.changeCount }

    private func check() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount
        guard let s = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.contains(where: \.isWhitespace), let url = URL(string: s),
              DownloadItem.schemes.contains(url.scheme?.lowercased() ?? "") else { return }
        // Only addresses that end in a file with a known extension, not ordinary web pages.
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty, !["html", "htm", "php", "asp", "aspx", "jsp"].contains(ext),
              Category.defaults.contains(where: { $0.extensions.contains(ext) }) else { return }
        onURL?(url)
    }
}

/// Byte, speed and time formatting.
enum Format {
    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    static func speed(_ bytesPerSecond: Double) -> String {
        bytesPerSecond < 1 ? "–" : String(localized: "\(bytes(Int64(bytesPerSecond)))/s")
    }

    /// A video's length: "4:05", "1:02:09".
    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func eta(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "–" }
        let s = Int(seconds.rounded())
        if s < 60 { return String(localized: "\(s) s") }
        if s < 3600 { return String(localized: "\(s / 60) min \(s % 60) s") }
        return String(localized: "\(s / 3600) h \((s % 3600) / 60) min")
    }

    static func size(_ item: DownloadItem) -> String {
        if let total = item.totalBytes {
            return item.status == .completed ? bytes(total) : String(localized: "\(bytes(item.receivedBytes)) of \(bytes(total))")
        }
        return item.receivedBytes > 0 ? bytes(item.receivedBytes) : "–"
    }
}
