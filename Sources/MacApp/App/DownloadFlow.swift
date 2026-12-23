import AppKit
import BrowserBridge
import DownloadEngine
import SwiftUI

/// How a download's own window first appears when it starts.
enum WindowStart: String, CaseIterable, Identifiable {
    case normal, minimized, hidden
    var id: String { rawValue }
    var title: String {
        switch self {
        case .normal: return String(localized: "Show it")
        case .minimized: return String(localized: "Show it minimized in the Dock")
        case .hidden: return String(localized: "Don't show it")
        }
    }
}

/// What to do when a link that is already in the list arrives again.
enum DuplicateAction: String, CaseIterable, Identifiable {
    case ask, addNumbered, replace, resumeOrShow
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ask: return String(localized: "Ask me")
        case .addNumbered: return String(localized: "Download it again under a numbered name")
        case .replace: return String(localized: "Download it again and replace the earlier file")
        case .resumeOrShow: return String(localized: "Resume the earlier download, or show it if it finished")
        }
    }
}

/// A window the app wants open. The menu-bar item opens them, because it always exists.
enum AppWindow: Equatable {
    case main
    case start(UUID)
    case progress(UUID, minimized: Bool)
    case complete(UUID)
    case power
    case properties(UUID)
    /// A playlist's window, with its videos.
    case playlist(UUID)
    /// A site grabber project's window.
    case grabber(UUID)
    case dropTarget
    case help
}

/// A link waiting in a start window ("Start Download / Download Later / Cancel").
struct StartRequest: Identifiable {
    /// More links than this at once go to the link list instead of one window each.
    static let maxWindows = 4

    let id = UUID()
    var link: IncomingLink
    var pageTitle: String?
    var fromBrowser: Bool
    /// A download the browser started and handed over (as opposed to a link sent on purpose).
    var captured = false
    /// Which browser sent it ("firefox", "chrome"…), for its proxy.
    var browser: String?
    /// The download, when it started while the window is open. It waits in a temporary folder, out of the
    /// list and unannounced, until the user says Start or Later (`DownloadItem.awaitingStart`).
    var downloadID: UUID?
    /// An earlier download of the same link that this one replaces once the user says Start
    /// (Settings › Downloads › "Download it again and replace the earlier file").
    var replaces: UUID?
    /// An earlier download of the same address, when the user is asked what to do about it.
    var duplicateOf: UUID?
    /// An unfinished download whose expired link this one probably replaces.
    var expiredMatch: UUID?
    /// From the command line: the folder and queue to suggest instead of the usual ones.
    var folder: URL?
    var queueID: String?
}

/// A download waiting for its new address: the next link from the browser.
struct RefreshTarget: Equatable {
    static let timeout: TimeInterval = 15 * 60
    var downloadID: UUID
    var fileName: String
    var started: Date
}

/// Downloads to remove, once the user confirms.
struct RemoveRequest: Identifiable {
    let id = UUID()
    var ids: Set<UUID>
}

/// Sleep, shut down or quit, counting down after a download finished.
struct PowerAction: Identifiable, Equatable {
    let id = UUID()
    var action: CompletionAction
    var fileName: String
    var deadline: Date

    static let delay: TimeInterval = 30

}

extension AppState {
    // MARK: - Windows

    /// Asks the menu-bar item to open a window.
    func open(_ window: AppWindow) {
        if case .start(let id) = window { openedThisRun.insert(id) }
        if case .progress(let id, let minimized) = window {
            openedThisRun.insert(id)
            if minimized { minimizeOnOpen.insert(id) }
        }
        if case .complete(let id) = window { openedThisRun.insert(id) }
        if case .properties(let id) = window { openedThisRun.insert(id) }
        pendingWindows.append(window)
        windowRequests += 1
    }

    /// Opens a download's own window the way Settings › Downloads says (or always, when asked for).
    func showProgress(_ id: UUID, always: Bool = false) {
        guard let item = center.item(id), item.status != .completed else { return }
        let start = always ? .normal : progressWindowStart
        guard start != .hidden else { return }
        open(.progress(id, minimized: start == .minimized))
    }

    /// Resumes downloads from the list and opens their windows as Settings › Downloads says. More than a few at once
    /// open none (Show Download Windows in the menu bar brings them all).
    func resume(_ ids: some Sequence<UUID>) {
        let ids = Array(ids)
        center.resume(ids)
        showProgressWindows(ids)
    }

    func resumeAll() {
        resume(center.items.filter { $0.status == .paused || $0.status == .failed }.map(\.id))
    }

    /// Downloads it again from the start, and opens its window.
    func restart(_ id: UUID) {
        center.restart(id)
        showProgressWindows([id])
    }

    private func showProgressWindows(_ ids: [UUID]) {
        let items = ids.compactMap { center.item($0) }
            .filter { $0.status.isActive && $0.groupID == nil && $0.awaitingStart != true }
        guard items.count <= StartRequest.maxWindows else { return }
        for item in items { showProgress(item.id) }
    }

    /// Opens the window of every download that is running or waiting.
    func showAllProgressWindows() {
        for item in center.items where item.status.isActive && item.awaitingStart != true { showProgress(item.id, always: true) }
    }

    // MARK: - A link arrives

    /// A link from a browser, the clipboard or a drop. Asks with a start window, or starts it at once.
    func arrived(_ incoming: StartRequest) {
        var request = incoming
        if let target = refreshTarget, Date().timeIntervalSince(target.started) < RefreshTarget.timeout {
            refreshTarget = nil
            refresh(target.downloadID, with: request.link)
            return
        }
        let earlier = center.existing(url: request.link.url)
        if earlier == nil, let expired = center.expiredMatch(url: request.link.url, fileName: request.link.fileName, size: request.link.size) {
            // Ask in the start window (even if it's turned off): resume the old one with this link?
            request.expiredMatch = expired.id
            startRequests[request.id] = request
            open(.start(request.id))
            return
        }
        if let earlier {
            switch duplicateAction {
            case .resumeOrShow:
                resumeOrShow(earlier.id)
                return
            case .ask:
                request.duplicateOf = earlier.id
            case .replace, .addNumbered:
                break
            }
        }
        let replaces = duplicateAction == .replace ? earlier?.id : nil
        // (A link already in the list is always asked about, in a window of its own, if the user wants that.)
        guard showStartWindow || request.duplicateOf != nil else {
            // Settings › Downloads can send these to a queue instead of starting them.
            let quiet = request.queueID == nil && !quietQueueID.isEmpty && center.queue(quietQueueID) != nil
            let id = addDownload(request.link, folder: request.folder,
                                 queueID: request.queueID ?? (quiet ? quietQueueID : DownloadQueue.mainID), start: !quiet)
            if let replaces { replaceEarlier(replaces, with: id) }
            if request.captured, !BrowserPass.looksLikePage(request.link) { center.edit(id) { $0.fromBrowserCapture = true } }
            noteBrowserProxy(id, request)
            if !quiet { showProgress(id) }
            return
        }
        // Start at once while the user reads the window, unless they first have to say what to do
        // about an earlier copy of the same link.
        if startsEarlyNow, request.duplicateOf == nil {
            request.downloadID = center.addAwaitingStart(url: request.link.url, fileName: request.link.fileName ?? "",
                                                         referrer: request.link.referrer, headers: request.link.headers)
        }
        request.replaces = replaces
        startRequests[request.id] = request
        open(.start(request.id))
    }

    /// The user answered the duplicate question with "download again" (as a numbered copy, or replacing the
    /// earlier one): the window becomes the usual start window, and the download may start while it is open.
    func resolveDuplicate(_ requestID: UUID, as action: DuplicateAction) {
        guard var request = startRequests[requestID], let earlier = request.duplicateOf else { return }
        request.duplicateOf = nil
        request.replaces = action == .replace ? earlier : nil
        if startsEarlyNow, request.downloadID == nil {
            request.downloadID = center.addAwaitingStart(url: request.link.url, fileName: request.link.fileName ?? "",
                                                         referrer: request.link.referrer, headers: request.link.headers)
        }
        startRequests[requestID] = request
    }

    /// The start window's "Download while I decide" switch, for this link only: starts (or resumes) the download
    /// behind the window, or pauses it, keeping what arrived. Start Download carries on either way.
    func setEarlyStart(_ requestID: UUID, _ on: Bool) {
        guard var request = startRequests[requestID], request.duplicateOf == nil else { return }
        if let id = request.downloadID, let item = center.item(id) {
            if on, !item.status.isActive, item.status != .completed { center.resume([id]) }
            if !on, item.status.isActive { center.pause([id]) }
        } else if on {
            request.downloadID = center.addAwaitingStart(url: request.link.url, fileName: request.link.fileName ?? "",
                                                         referrer: request.link.referrer, headers: request.link.headers)
            startRequests[requestID] = request
        }
    }

    // MARK: - Expired links

    /// Opens the page a download came from; the next link that arrives becomes its new address.
    func beginRefresh(_ item: DownloadItem) {
        refreshTarget = RefreshTarget(downloadID: item.id, fileName: item.displayName, started: Date())
        let page = item.referrer.flatMap(URL.init(string:)) ?? URL(string: "\(item.url.scheme ?? "https")://\(item.url.host ?? "")/")
        if let page { NSWorkspace.shared.open(page) }
    }

    /// Gives a download a new address (and the browser's fresh cookies) and resumes it.
    func refresh(_ id: UUID, with link: IncomingLink, start: Bool = true) {
        center.changeAddress(id, to: link.url, referrer: link.referrer ?? center.item(id)?.referrer,
                             headers: link.headers.isEmpty ? nil : link.headers)
        guard start else { return }
        center.resume([id])
        showProgress(id, always: true)
    }

    /// An earlier download of a link: resume it and show its window, or show its Download Complete window.
    func resumeOrShow(_ id: UUID) {
        guard let item = center.item(id) else { return }
        if item.status == .completed {
            commandDownloadEnded(item.url, finished: true, name: item.fileName)
            open(.complete(id))
        } else {
            center.resume([id])
            showProgress(id, always: true)
        }
    }

    @discardableResult
    func addDownload(_ link: IncomingLink, folder: URL? = nil, queueID: String = DownloadQueue.mainID, start: Bool) -> UUID {
        center.add(url: link.url, fileName: link.fileName ?? "", folder: folder, referrer: link.referrer,
                   headers: link.headers, queueID: queueID, start: start)
    }

    /// The new download takes the earlier one's file name and replaces its file when done.
    /// The earlier entry leaves the list (its unfinished part is deleted; a finished file stays until replaced).
    func replaceEarlier(_ earlierID: UUID, with id: UUID) {
        guard let earlier = center.item(earlierID), !earlier.fileName.isEmpty else { return }
        let target = earlier.fileName
        let folder = earlier.folder
        center.remove([earlierID], deleteFiles: false)
        try? center.relocate(id, fileName: target, folder: folder, replacing: true)
    }

    /// The user closed a start window: Start, Later or Cancel.
    enum StartChoice { case start, later, cancel }

    struct StartEdits {
        var fileName: String
        var folder: URL
        var categoryID: String?
        var note: String
        var replaceExisting: Bool
        var rememberFolder: Bool
        var queueID: String = DownloadQueue.mainID
    }

    /// `duplicate` is what the user chose in the window about an earlier copy of the same link;
    /// `resumeExpired`, whether this link should take over the unfinished download it matched.
    func finishStart(_ requestID: UUID, choice: StartChoice, edits: StartEdits?, duplicate: DuplicateAction? = nil,
                     resumeExpired: Bool = false) {
        guard let request = startRequests.removeValue(forKey: requestID) else { return }
        if choice != .cancel, resumeExpired, let old = request.expiredMatch {
            if let id = request.downloadID { center.discardAwaiting(id) }
            refresh(old, with: request.link, start: choice == .start)
            return
        }
        if choice == .cancel || duplicate == .resumeOrShow {
            if let id = request.downloadID { center.discardAwaiting(id) }
            if choice == .cancel { commandDownloadEnded(request.link.url, finished: false, name: request.link.displayName) }
            if choice == .cancel, request.captured { cancelledCapture(request.link) }
            if choice != .cancel, let earlier = request.duplicateOf { resumeOrShow(earlier) }
            return
        }
        guard let edits else { return }
        noteFolder(edits.folder)
        if let cat = edits.categoryID, let i = center.categories.firstIndex(where: { $0.id == cat }),
           edits.rememberFolder || center.categories[i].rememberLastFolder == true {
            center.categories[i].folder = edits.folder
        }
        let id: UUID
        if let existing = request.downloadID, center.item(existing) != nil {
            id = existing
        } else {
            id = center.add(url: request.link.url, fileName: edits.fileName, folder: edits.folder, categoryID: edits.categoryID,
                            referrer: request.link.referrer, headers: request.link.headers, note: edits.note, start: false)
        }
        center.edit(id) { item in
            item.note = edits.note
            item.categoryID = edits.categoryID
            if request.captured, !BrowserPass.looksLikePage(request.link) { item.fromBrowserCapture = true }
        }
        noteBrowserProxy(id, request)
        let early = center.item(id)?.awaitingStart == true
        let replacing = duplicate == .replace ? request.duplicateOf : request.replaces
        if let earlier = replacing, let old = center.item(earlier), !old.fileName.isEmpty {
            // The new file takes the earlier one's name and place, and the earlier entry leaves the list.
            let (name, folder) = (old.fileName, old.folder)
            center.remove([earlier], deleteFiles: false)
            accept(id, early: early) { try center.confirmOrRelocate(id, early: early, fileName: name, folder: folder, replacing: true) }
        } else if let item = center.item(id) {
            let name = FileNaming.sanitize(edits.fileName) ?? ""
            // (A download started early sits in a temporary folder, so its name never clashed there.)
            let wanted = early ? name : (item.requestedName ?? name)
            let target: String? = edits.replaceExisting ? wanted : (!name.isEmpty && name != item.fileName ? name : nil)
            let moved = edits.folder.standardizedFileURL != item.folder.standardizedFileURL
            if early || target != nil || moved || edits.replaceExisting != (item.replacesExisting ?? false) {
                accept(id, early: early) {
                    try center.confirmOrRelocate(id, early: early, fileName: target, folder: edits.folder, replacing: edits.replaceExisting)
                }
            }
        }
        center.moveToQueue([id], queueID: edits.queueID)
        lastQueueID = edits.queueID
        guard let item = center.item(id) else { return }
        if item.status == .completed {
            // It finished while the window was open: only now is it announced.
            if early {
                if choice == .start { finished(item) } else { runVirusCheck(item) }
            }
            return
        }
        switch choice {
        case .start:
            center.resume([id])
            showProgress(id)
        case .later:
            // Into a queue that is already running: it takes its turn there.
            if center.queue(edits.queueID)?.isRunning == true { center.resume([id]) } else { center.pause([id]) }
        case .cancel:
            break
        }
    }

    /// Moves an accepted download into place, noting on it what went wrong if it couldn't.
    private func accept(_ id: UUID, early: Bool, _ move: () throws -> Void) {
        do {
            try move()
        } catch {
            center.update(id) { $0.errorMessage = String(localized: "Couldn't move it: \(error.localizedDescription)") }
        }
    }

    // MARK: - A download finishes

    func finished(_ item: DownloadItem) {
        // Started early behind a start window: announced once the user says Start (`finishStart`).
        if item.awaitingStart == true { return }
        commandDownloadEnded(item.url, finished: item.status == .completed, name: item.fileName, failed: item.status != .completed)
        if let groupID = item.groupID {
            if let group = center.group(groupID), group.grabber != nil {
                grabberFileFinished(group)
            } else {
                playlistVideoFinished(item, groupID: groupID)
            }
            return
        }
        if item.status == .completed, item.fromBrowserCapture == true, FileKinds.isPage(mimeType: item.server?.mimeType) {
            offerBrowserDownload(item)
            return
        }
        play(item.status == .completed ? .finished : .failed)
        if item.status == .completed {
            runVirusCheck(item)
            offerPlaylistFiles(item)
        }
        guard item.status == .completed else {
            if item.needsLogin == true, loginRequest == nil, let host = item.url.host {
                loginRequest = LoginRequest(downloadID: item.id, host: host)
                open(.main)
            } else {
                notify(item)
            }
            return
        }
        let showsWindow = item.showsCompleteWindow ?? showCompleteWindow
        if showsWindow {
            open(.complete(item.id))
        }
        if !showsWindow || !NSApp.isActive { notify(item) }
        switch item.whenDone ?? .nothing {
        case .nothing: break
        case .openFile: NSWorkspace.shared.open(item.destination)
        case .showInFinder: NSWorkspace.shared.activateFileViewerSelecting([item.destination])
        case .sleep, .shutDown, .quitApp:
            powerAction = PowerAction(action: item.whenDone!, fileName: item.fileName, deadline: Date().addingTimeInterval(PowerAction.delay))
            open(.power)
        }
    }

    // MARK: - Command line

    /// A request from the app's command-line tool: download addresses (asking, at once, or later), or start a queue.
    func handleCommand(_ request: BrowserRequest, _ command: BrowserRequest.Command) {
        if request.type == "command", let action = command.action {
            switch action {
            case "pauseAll": center.pauseAll()
            case "resumeAll": center.resumeAll()
            default: break
            }
            return
        }
        let queueID: String
        if let name = command.queue ?? command.startQueue, !name.isEmpty {
            guard let queue = center.queues.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                notify(title: String(localized: "No queue named “\(name)”"), body: request.type == "command"
                       ? String(localized: "Nothing was started. The queues are in the Queues window.")
                       : String(localized: "The downloads went to the main queue instead."))
                if request.type == "command" { return }
                queueID = DownloadQueue.mainID
                return handle(request, command, queueID: queueID)
            }
            queueID = queue.id
        } else {
            queueID = DownloadQueue.mainID
        }
        if request.type == "command" {
            if command.startQueue != nil { center.startQueue(queueID) }
            return
        }
        handle(request, command, queueID: queueID)
    }

    private func handle(_ request: BrowserRequest, _ command: BrowserRequest.Command, queueID: String) {
        guard request.type == "download", let batch = IncomingBatch(request) else { return }
        let folder = command.folder.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
        if command.quitWhenDone == true {
            if quitWhenDone.isEmpty { quitWhenDoneOutcome = (0, 0) }
            quitWhenDone.formUnion(batch.links.map(\.url))
        }
        switch command.start {
        case "now":
            // No questions: a link already in the list follows Settings › Downloads ("ask" counts as a numbered copy).
            for link in batch.links {
                if let earlier = center.existing(url: link.url) {
                    switch duplicateAction {
                    case .resumeOrShow:
                        if earlier.status == .completed {
                            commandDownloadEnded(link.url, finished: true, name: earlier.fileName)
                        } else {
                            center.resume([earlier.id])
                        }
                        continue
                    case .replace:
                        let id = addDownload(link, folder: folder, queueID: queueID, start: true)
                        replaceEarlier(earlier.id, with: id)
                        continue
                    case .ask, .addNumbered:
                        break
                    }
                }
                addDownload(link, folder: folder, queueID: queueID, start: true)
            }
        case "later":
            let running = center.queue(queueID)?.isRunning == true
            for link in batch.links {
                let id = addDownload(link, folder: folder, queueID: queueID, start: false)
                // Into a queue that is already running: it takes its turn there.
                if running { center.resume([id]) }
            }
        default:
            // As if the browser had sent them: the start window (or the link list, for many).
            if batch.links.count > StartRequest.maxWindows {
                var listed = batch
                listed.kind = "links"
                showLinks(listed)
                return
            }
            for link in batch.links {
                var start = StartRequest(link: link, fromBrowser: false)
                start.folder = folder
                start.queueID = queueID
                arrived(start)
            }
        }
    }

    /// One of the command line's --quit-when-done downloads ended (finished, failed or was cancelled). When the last
    /// one has, and they all finished, the app quits after the usual countdown; if any failed, it stays open.
    func commandDownloadEnded(_ url: URL, finished: Bool, name: String, failed: Bool = false) {
        guard quitWhenDone.remove(url) != nil else { return }
        if finished { quitWhenDoneOutcome.finished += 1 }
        if failed { quitWhenDoneOutcome.failed += 1 }
        guard quitWhenDone.isEmpty else { return }
        let outcome = quitWhenDoneOutcome
        quitWhenDoneOutcome = (0, 0)
        guard outcome.failed == 0, outcome.finished > 0, powerAction == nil else { return }
        powerAction = PowerAction(action: .quitApp, fileName: name, deadline: Date().addingTimeInterval(PowerAction.delay))
        open(.power)
    }

    /// The second captured download cancelled from one site: offer to leave that site's downloads to the browser.
    func cancelledCapture(_ link: IncomingLink) {
        guard askToLeaveToBrowser else { return }
        let page = link.referrer.flatMap(URL.init(string:))?.host
        guard let site = CaptureExceptions.site(page ?? link.url.host ?? ""), !CaptureExceptions.covers(site, sites: browserExceptions) else { return }
        cancelledCaptures[site, default: 0] += 1
        guard cancelledCaptures[site] == 2 else { return }
        let address = CaptureExceptions.pattern(for: link.url)
        let alert = NSAlert()
        alert.messageText = String(localized: "Leave downloads from \(site) to the browser?")
        alert.informativeText = String(localized: "You cancelled two downloads from this site. The browser can download its files itself from now on: all of the site's, or only this address (\(address)). You can change this in Settings › Browsers.")
        alert.addButton(withTitle: String(localized: "Leave the Site to the Browser"))
        alert.addButton(withTitle: String(localized: "Leave Only This Address"))
        alert.addButton(withTitle: String(localized: "Keep Taking Them Over"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don't ask again")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: browserExceptions.append(site)
        case .alertSecondButtonReturn: if !browserExceptions.contains(address) { browserExceptions.append(address) }
        default: break
        }
        if alert.suppressionButton?.state == .on { askToLeaveToBrowser = false }
    }

    /// A download taken over from a browser that uses another proxy than the app: kept with it, for one more try
    /// that way if it can't connect.
    func noteBrowserProxy(_ id: UUID, _ request: StartRequest) {
        guard request.captured, let theirs = BrowserProxy.settings(for: request.browser), theirs != proxy,
              !(theirs.kind == .system && proxy.kind == .system) else { return }
        center.edit(id) { $0.browserProxy = theirs }
    }

    /// A download taken over from the browser came back as a web page (often an error or "link expired" page,
    /// when a site serves each file only once): say so, and offer to let the browser fetch it itself.
    func offerBrowserDownload(_ item: DownloadItem) {
        guard askWhenPageArrives else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "A web page came back instead of the file")
        alert.informativeText = String(localized: "The site answered “\(item.url.host ?? item.url.absoluteString)” with a web page, not the file the browser was downloading. Some sites hand a file over only once, or only to the browser that asked for it.")
            + "\n\n" + String(localized: "Let the Browser Download It opens the link in your browser and leaves that download to it.")
        alert.addButton(withTitle: String(localized: "Let the Browser Download It"))
        alert.addButton(withTitle: String(localized: "Show the Page"))
        alert.addButton(withTitle: String(localized: "Keep It"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don't ask again")
        NSApp.activate(ignoringOtherApps: true)
        let choice = alert.runModal()
        if alert.suppressionButton?.state == .on { askWhenPageArrives = false }
        switch choice {
        case .alertFirstButtonReturn:
            BrowserPass.allow(item.url)
            center.remove([item.id], deleteFiles: true)
            NSWorkspace.shared.open(item.url)
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(item.destination)
        default:
            break
        }
    }

    /// A downloaded .m3u/.pls that lists files: offer them in the link list.
    func offerPlaylistFiles(_ item: DownloadItem) {
        guard item.media == nil, PlaylistFile.extensions.contains(item.destination.pathExtension.lowercased()),
              let data = try? Data(contentsOf: item.destination, options: .mappedIfSafe), data.count < 4_000_000 else { return }
        let urls = PlaylistFile.links(in: String(decoding: data, as: UTF8.self), base: item.url)
        guard let batch = IncomingBatch(kind: "links", urls: urls, title: String(localized: "Files listed in “\(item.fileName)”")) else { return }
        showLinks(batch)
    }

    /// Runs the countdown's action now.
    func performPowerAction() {
        guard let action = powerAction else { return }
        powerAction = nil
        center.saveNow()
        switch action.action {
        case .sleep:
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            p.arguments = ["sleepnow"]
            try? p.run()
        case .shutDown:
            var error: NSDictionary?
            NSAppleScript(source: "tell application \"System Events\" to shut down")?.executeAndReturnError(&error)
        case .quitApp:
            NSApp.terminate(nil)
        default:
            break
        }
    }

    // MARK: - Removing

    /// Asks before removing, unless the user turned the question off.
    func confirmRemove(_ selected: Set<UUID>) {
        let ids = center.expand(selected)
        guard !ids.isEmpty else { return }
        if confirmRemoval { removeRequest = RemoveRequest(ids: ids) } else { center.remove(ids, deleteFiles: false) }
    }

    /// Remove Finished from List: asks first like any removal (finished files can go to the Trash too).
    func confirmRemoveFinished() {
        let ids = Set(center.items.filter { $0.status == .completed }.map(\.id))
        confirmRemove(ids)
    }

    /// A yes/no question with a destructive button; true when the user chose it.
    func confirm(_ title: String, _ detail: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: button).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    func deleteQueue(_ id: String) {
        guard let queue = center.queue(id), id != DownloadQueue.mainID else { return }
        let count = center.items(inQueue: id).count
        let moved = count > 0 ? String(localized: "Its \(count) downloads move to the Main queue. ") : ""
        guard confirm(String(localized: "Delete the queue “\(queue.name)”?"),
                      moved + String(localized: "Its schedule and settings are deleted."), button: String(localized: "Delete Queue")) else { return }
        if filter == .queue(id) { filter = .all }
        center.removeQueue(id)
    }
}

/// Holds a view's window without keeping it alive.
final class WindowRef {
    weak var window: NSWindow?
}

/// Gives a SwiftUI view its NSWindow, e.g. to minimize it or keep it out of window restoration.
struct WindowAccessor: NSViewRepresentable {
    var onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { onWindow(window) } }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
