import AppKit
import DownloadEngine
import Foundation
import Observation

/// One open (or scheduled) site grabber project: its settings, its exploration, and what the user checked.
@MainActor
@Observable
final class GrabberRun {
    enum Step: Int, CaseIterable {
        case start, saveTo, explore, files, results
        var title: String {
            switch self {
            case .start: return String(localized: "Start Page")
            case .saveTo: return String(localized: "Save To")
            case .explore: return String(localized: "Where to Look")
            case .files: return String(localized: "Which Files")
            case .results: return String(localized: "Results")
            }
        }
    }

    nonisolated var id: UUID { projectID }
    nonisolated let projectID: UUID
    var project: GrabberProject
    var step: Step = .start
    /// Typed in step 1; checked when moving on.
    var address: String
    var loginUser = ""
    /// Held only until it is saved to the Keychain.
    var loginPassword = ""
    /// Cookies from a manual sign-in, or sent by the browser ("Explore this site…"): memory only, never saved.
    @ObservationIgnored var cookieHeader: String?
    /// The page the cookies came from: they go only to that site, and not at all if the start page moves to another.
    @ObservationIgnored var cookieOrigin: URL?
    var signedIn = false
    /// The browser whose sign-in the run uses, by name.
    var signInBrowser: String?

    /// The Cookie header for requests made from `start`, if the cookies belong to its site.
    func cookieHeaders(start: URL) -> [String: String] {
        guard let cookieHeader, !cookieHeader.isEmpty else { return [:] }
        if let cookieOrigin, !SiteCookies.isOnSite(start, start: cookieOrigin) { return [:] }
        return ["Cookie": cookieHeader]
    }
    /// A new project's folder is named after it until the user picks one.
    var folderFollowsName = false

    var files: [GrabberFile] = []
    var pages: [GrabberPage] = []
    var stats = GrabberStats()
    var checked: Set<String> = []
    var exploring = false
    var stoppedEarly = false
    /// The last thing that went wrong, shown in the window.
    var problem: String?
    /// Saved at least once (listed in the sidebar).
    var isSaved: Bool
    var hasUnsavedChanges = false

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let inbox = EventInbox()

    init(project: GrabberProject, saved: Bool) {
        self.project = project
        self.projectID = project.id
        self.isSaved = saved
        address = project.rules.startURL.absoluteString
        files = project.files ?? []
        checked = Set(project.checked ?? files.filter(\.matches).map(\.id))
        stats = project.lastStats ?? GrabberStats()
        if saved, project.lastExplored != nil { step = .results }
    }

    var checkedFiles: [GrabberFile] { files.filter { checked.contains($0.id) } }

    // MARK: Exploring

    /// What to do when a run ends (a scheduled run's "afterwards"); done once its downloads end too.
    @ObservationIgnored var afterwards: CompletionAction?
    /// A scheduled run's stop time: exploring ends and its downloads pause then.
    @ObservationIgnored var deadline: Date?

    /// Explores the site again. With `download`, the matching files are downloaded afterwards; with `onlyChanged`
    /// too, only new and changed ones, replacing the saved copies ("Update").
    func explore(app: AppState, then download: Bool = false, onlyChanged: Bool = false) {
        guard !exploring else { return }
        let previous = files
        project.rules.startURL = HTMLLinks.normalized(project.rules.startURL)
        files = []; pages = []; stats = GrabberStats(); checked = []; problem = nil; stoppedEarly = false
        exploring = true
        step = .results
        hasUnsavedChanges = true
        let rules = project.rules
        let headers = cookieHeaders(start: rules.startURL)
        let keychain = app.logins.keychain
        let delegate = GrabberLoginAnswerer(start: rules.startURL) { url in keychain.login(for: UUID(), url: url) }
        let session = URLSession(configuration: app.center.network.configuration(), delegate: delegate, delegateQueue: nil)
        let explorer = SiteExplorer(rules: rules, session: session, headers: headers)
        let inbox = inbox
        task = Task { [weak self] in
            let flusher = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    self?.take(inbox.drain())
                }
            }
            let result = await explorer.run { inbox.put($0) }
            flusher.cancel()
            session.finishTasksAndInvalidate()
            guard let self else { return }
            take(inbox.drain())
            files = result.files.map { f in var f = f; if let name = self.project.renames?[f.id] { f.fileName = name }; return f }
            pages = result.pages; stats = result.stats
            checked = Set(files.filter(\.matches).map(\.id))
            stoppedEarly = result.stopped
            exploring = false
            project.lastExplored = Date()
            project.lastStats = stats
            if isSaved { save(app: app) }
            guard download, !result.stopped else { finishRun(app: app); return }
            if onlyChanged {
                let changed = Set(GrabberSync.changed(checkedFiles, since: previous) { self.savedCopy(of: $0, app: app) }.map(\.id))
                downloadChecked(app: app, only: changed, replacing: true)
            } else {
                downloadChecked(app: app)
            }
        }
    }

    /// The folder the files go to (for Show in Finder): the chosen category's, else the project's.
    func saveFolder(app: AppState) -> URL {
        if project.saving.layout == .oneCategory, let category = app.center.categories.first(where: { $0.id == project.saving.categoryID }) {
            return app.center.folder(for: category)
        }
        return project.saving.folder
    }

    /// Where a file found earlier was saved: its download in the list, else where the project's layout puts it.
    func savedCopy(of file: GrabberFile, app: AppState) -> URL? {
        if let item = app.center.items.last(where: { $0.url == file.url && $0.status == .completed }) { return item.destination }
        switch project.saving.layout {
        case .mirror:
            return GrabberPaths.mirror(file, scope: SiteScope(rules: project.rules))
                .reduce(project.saving.folder) { $0.appendingPathComponent($1) }
        case .oneFolder: return project.saving.folder.appendingPathComponent(file.fileName)
        case .byCategory: return nil
        case .oneCategory:
            guard let category = app.center.categories.first(where: { $0.id == project.saving.categoryID }) else { return nil }
            return app.center.folder(for: category).appendingPathComponent(file.fileName)
        }
    }

    /// A run with nothing (more) to download is over: do what the schedule says to do afterwards.
    func finishRun(app: AppState) {
        guard let action = afterwards else { return }
        afterwards = nil
        app.grabberRunEnded(self, action: action)
    }

    private func take(_ events: [SiteExplorer.Event]) {
        for event in events {
            switch event {
            case .page(let page): pages.append(page)
            case .file(var file):
                if let name = project.renames?[file.id] { file.fileName = name }
                files.append(file)
                if file.matches { checked.insert(file.id) }
            case .stats(let s): stats = s
            }
        }
    }

    func stop() {
        task?.cancel()
    }

    /// The files it is downloading (its entry in the list).
    func activeDownloads(in center: DownloadCenter) -> [DownloadItem] {
        guard let group = project.groupID else { return [] }
        return center.items(inGroup: group).filter { $0.status.isActive }
    }

    /// Pauses the files it is downloading (they stay in the list, to resume later).
    func stopDownloads(app: AppState) {
        app.center.pause(activeDownloads(in: app.center).map(\.id))
    }

    /// Gives a file its own save name (kept across explorations); an empty name goes back to the site's.
    func rename(_ id: String, to name: String) {
        guard let i = files.firstIndex(where: { $0.id == id }) else { return }
        let clean = FileNaming.sanitize(name.trimmingCharacters(in: .whitespaces))
        var renames = project.renames ?? [:]
        if let clean {
            files[i].fileName = clean
            renames[id] = clean
        } else {
            renames[id] = nil
            files[i].fileName = FileNaming.choose(suggested: nil, url: files[i].url, mimeType: files[i].mimeType)
        }
        project.renames = renames.isEmpty ? nil : renames
        hasUnsavedChanges = true
    }

    // MARK: Downloading

    /// The checked files as one entry in the download list, saved the project's way.
    func downloadChecked(app: AppState, only: Set<String>? = nil, replacing: Bool = false) {
        let chosen = checkedFiles.filter { only?.contains($0.id) ?? true }
        guard !chosen.isEmpty else { finishRun(app: app); return }
        let headers = cookieHeaders(start: project.rules.startURL)
        if let old = project.groupID, app.center.group(old) != nil, app.center.summary(ofGroup: old).isDone {
            // A finished earlier download of this project makes room for the new one.
            app.center.remove(Set(app.center.items(inGroup: old).map(\.id)), deleteFiles: false)
        }
        var saving = project.saving
        if replacing { saving.overwrite = true }
        project.groupID = app.center.addGrab(title: project.name, address: project.rules.startURL, files: chosen,
                                             rules: project.rules, saving: saving, projectID: project.id, headers: headers)
        hasUnsavedChanges = true
        if isSaved { save(app: app) }
    }

    /// The checked files as ordinary downloads in a queue (each its own entry), paused or started.
    /// `onlyNew` leaves out files already in the list (as downloads of their own or in the project's entry).
    @discardableResult
    func addCheckedToList(app: AppState, queueID: String, start: Bool, onlyNew: Bool = false) -> Int {
        let headers = cookieHeaders(start: project.rules.startURL)
        let listed = onlyNew ? Set(app.center.items.map(\.url)) : []
        let files = checkedFiles.filter { !listed.contains($0.url) }
        for file in files {
            app.center.add(url: file.url, fileName: file.fileName, referrer: file.foundOn.absoluteString,
                           headers: SiteCookies.headers(headers, for: file.url, start: project.rules.startURL),
                           note: file.text, queueID: queueID, start: start)
        }
        return files.count
    }

    /// The download of a file in this project's latest list entry, if it has one.
    func download(of file: GrabberFile, in center: DownloadCenter) -> DownloadItem? {
        guard let group = project.groupID else { return nil }
        return center.items.first { $0.groupID == group && $0.url == file.url }
    }

    // MARK: Saving

    func save(app: AppState) {
        project.files = files
        project.checked = Array(checked)
        do {
            try app.grabberStore.save(project)
            isSaved = true
            hasUnsavedChanges = false
            app.reloadGrabberProjects()
        } catch {
            problem = String(localized: "Couldn't save the project: \(error.localizedDescription)")
        }
    }

    /// Saves the typed login to the Keychain as a site login, so explorer and downloads both use it.
    func storeLogin(app: AppState) {
        guard !loginUser.isEmpty, !loginPassword.isEmpty, let host = project.rules.startURL.host else { return }
        app.logins.save(SiteLogin(site: host, user: loginUser), password: loginPassword)
        loginPassword = ""
    }
}

/// Explorer events from its own threads, collected for the window to show a few times a second.
private final class EventInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [SiteExplorer.Event] = []
    func put(_ event: SiteExplorer.Event) { lock.lock(); events.append(event); lock.unlock() }
    func drain() -> [SiteExplorer.Event] { lock.lock(); defer { events = []; lock.unlock() }; return events }
}

extension AppState {
    // MARK: - Site grabber projects

    /// A new project, starting from `address` if given (e.g. the page in the front browser window). With
    /// `browserCookies` (from the browser's "Explore this site…"), the run uses the browser's sign-in on that site.
    @discardableResult
    func newGrabberProject(address: URL? = nil, browserCookies: String? = nil, browser: String? = nil) -> UUID {
        let start = address ?? URL(string: "http://example.com/")!
        let name = address.map(GrabberProject.suggestedName) ?? String(localized: "New Project")
        let saving = GrabberSaving(folder: grabberFolder(named: name))
        let project = GrabberProject(name: name, rules: GrabberRules(startURL: start), saving: saving)
        let run = GrabberRun(project: project, saved: false)
        run.folderFollowsName = true
        if address == nil { run.address = "" }
        if let address, let cookies = browserCookies, !cookies.isEmpty {
            run.cookieHeader = cookies
            run.cookieOrigin = address
            run.signInBrowser = browserDisplayName(browser)
        }
        grabberRuns[project.id] = run
        open(.grabber(project.id))
        return project.id
    }

    /// Where a new project saves: a folder named after it in the download folder's "Sites" folder.
    func grabberFolder(named name: String) -> URL {
        downloadFolder.appendingPathComponent("Sites", isDirectory: true)
            .appendingPathComponent(FileNaming.sanitize(name) ?? "Site", isDirectory: true)
    }

    func openGrabberProject(_ id: UUID) {
        if grabberRuns[id] == nil, let project = grabberStore.project(id) {
            grabberRuns[id] = GrabberRun(project: project, saved: true)
        }
        if grabberRuns[id] != nil { open(.grabber(id)) }
    }

    /// Runs a saved project without opening its window (the scheduler, or the sidebar's "Explore and Download").
    /// `update` downloads only new and changed files, replacing the saved copies.
    func runGrabberProject(_ id: UUID, action: GrabberSchedule.Action, update: Bool = false, afterwards: CompletionAction? = nil,
                           deadline: Date? = nil) -> Bool {
        if grabberRuns[id] == nil, let project = grabberStore.project(id) {
            grabberRuns[id] = GrabberRun(project: project, saved: true)
        }
        guard let run = grabberRuns[id] else { return false }
        // A project being edited, or already exploring, is left alone.
        guard !run.exploring, run.step == .results || !grabberWindowsOpen.contains(id) else { return false }
        run.afterwards = afterwards == .nothing ? nil : afterwards
        run.deadline = deadline
        switch action {
        case .explore: run.explore(app: self)
        case .exploreAndDownload: run.explore(app: self, then: true, onlyChanged: update)
        case .downloadChecked: run.downloadChecked(app: self)
        }
        return true
    }

    /// Scheduled projects that are due: run them (or say why one was skipped).
    func checkGrabberSchedules(now: Date = Date()) {
        // Runs past their stop time: stop exploring, pause their downloads, then do what comes afterwards.
        for run in grabberRuns.values {
            guard let deadline = run.deadline, deadline <= now else { continue }
            run.deadline = nil
            let busy = run.exploring || !run.activeDownloads(in: center).isEmpty
            run.stop()
            run.stopDownloads(app: self)
            if busy {
                notify(title: String(localized: "Scheduled grab stopped"), body: String(localized: "“\(run.project.name)” reached its stop time. Its unfinished files are paused in the list."))
            }
            run.finishRun(app: self)
        }
        for project in grabberProjects {
            guard var schedule = project.schedule, schedule.isDue(at: now) else { continue }
            schedule.lastRun = now
            if schedule.kind == .once { schedule.enabled = false }
            // Record the run first, so a skipped one isn't retried every tick.
            if let run = grabberRuns[project.id] { run.project.schedule = schedule; run.save(app: self) }
            else { var p = project; p.schedule = schedule; try? grabberStore.save(p); reloadGrabberProjects() }
            let periodic = schedule.kind == .periodic
            // Repeated runs (periodic, daily) fetch only new and changed files.
            if !runGrabberProject(project.id, action: periodic ? .exploreAndDownload : schedule.action, update: schedule.kind != .once,
                                  afterwards: schedule.afterwards, deadline: schedule.deadline(forRunAt: now)) {
                notify(title: String(localized: "Scheduled grab skipped"), body: String(localized: "“\(project.name)” is open for editing or still running, so its scheduled run was skipped."))
            }
        }
    }

    /// A scheduled run ended (its downloads too): open its folder, or sleep, shut down or quit after a countdown.
    func grabberRunEnded(_ run: GrabberRun, action: CompletionAction) {
        switch action {
        case .nothing, .openFile: break
        case .showInFinder: NSWorkspace.shared.open(run.saveFolder(app: self))
        case .sleep, .shutDown, .quitApp:
            powerAction = PowerAction(action: action, fileName: run.project.name, deadline: Date().addingTimeInterval(PowerAction.delay))
            open(.power)
        }
    }

    func deleteGrabberProject(_ id: UUID) {
        grabberRuns[id]?.stop()
        grabberRuns[id] = nil
        grabberStore.delete(id)
        reloadGrabberProjects()
    }

    func reloadGrabberProjects() {
        grabberProjects = grabberStore.load()
        if grabberFilters.isEmpty { grabberFilters = grabberStore.filters() }
    }

    /// A grabber entry's file ended; when all have, its pages' links are pointed at the saved copies.
    func grabberFileFinished(_ group: DownloadGroup) {
        let summary = center.summary(ofGroup: group.id)
        guard summary.isDone else { return }
        if group.grabber?.convertLinks == true { center.convertGrabbedLinks(groupID: group.id) }
        if let project = group.grabber?.projectID, let run = grabberRuns[project], run.project.groupID == group.id { run.finishRun(app: self) }
        play(summary.failed > 0 ? .failed : .finished)
        guard notifyWhenDone else { return }
        let counts = String(localized: "\(Int(summary.completed)) of \(Int(summary.total)) files")
        notify(title: summary.failed > 0 ? String(localized: "Site grabbed with errors") : String(localized: "Site grabbed"),
               body: String(localized: "\(group.title): \(counts)") + (summary.failed > 0 ? String(localized: ", \(Int(summary.failed)) failed") : ""))
    }
}
