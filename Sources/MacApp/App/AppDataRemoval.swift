import AppKit
import BrowserBridge
import DownloadEngine
import ServiceManagement

/// Settings › General › Remove All App Data…: the Mac form of the original uninstaller's "Full" removal.
///
/// A Mac app is removed by dragging it to the Trash, which leaves what it keeps behind. This deletes all of that:
/// the download list with the unfinished parts of its downloads, settings, queues, categories and site grabber
/// projects, the logins and proxy password in the Keychain, the browser helper registrations, the command-line link,
/// the wake times it set and opening at login. Then the app quits without saving, so nothing is written back.
/// Finished files stay where they are; the browser extensions are removed in each browser.
@MainActor
enum AppDataRemoval {
    /// What there is to remove, for the confirmation.
    struct Summary {
        var unfinishedParts: LeftoverParts
        var keychainItems: Int
        var connectedBrowsers: [String]
        var commandLink: String?
        var wakeTimes: Int
        var opensAtLogin: Bool
    }

    static func summary(_ app: AppState) -> Summary {
        let manifest = HostManifest(hostPath: "")
        let connected = browserProfiles().filter { FileManager.default.fileExists(atPath: manifest.file(in: $0).path) }
        var link: String?
        if case .installed(let at) = CommandInstaller.state() { link = at }
        let login = SMAppService.mainApp.status
        return Summary(unfinishedParts: unfinishedParts(app), keychainItems: app.logins.keychain.storedCount,
                       connectedBrowsers: connected.map(\.name), commandLink: link, wakeTimes: WakeScheduler.current().count,
                       opensAtLogin: login == .enabled || login == .requiresApproval)
    }

    /// Removes everything. Returns what couldn't be removed (empty when all of it went). The caller then quits
    /// with `quitWithoutSaving()`.
    static func run(_ app: AppState, moveAppToTrash: Bool) async -> [String] {
        var problems: [String] = []
        func attempt(_ what: String, _ work: () throws -> Void) {
            do { try work() } catch let error as CocoaError where error.code == .userCancelled {
                problems.append(String(localized: "\(what): cancelled"))
            } catch {
                problems.append("\(what): \(error.localizedDescription)")
            }
        }

        // 1. Stop everything that writes: site grabber runs, queues and downloads.
        for run in app.grabberRuns.values { run.stop() }
        for queue in app.center.queues where queue.isRunning == true { app.center.stopQueue(queue.id) }
        app.center.pauseAll()
        app.center.stopSaving()
        try? await Task.sleep(nanoseconds: 1_000_000_000)

        let fm = FileManager.default
        // 2. Unfinished parts (in the download folders, next to where the files would go).
        for url in unfinishedParts(app).files where fm.fileExists(atPath: url.path) {
            attempt(url.lastPathComponent) { try fm.removeItem(at: url) }
        }
        // 3. Browser helper registrations.
        let manifest = HostManifest(hostPath: "")
        for profile in browserProfiles() {
            attempt(profile.name) { try manifest.uninstall(from: profile) }
        }
        // 4. The command-line link (an administrator's password if it is in /usr/local/bin).
        attempt(String(localized: "Command-line link")) { try CommandInstaller.uninstall() }
        // 5. Wake times (an administrator's password, only if there are any).
        attempt(String(localized: "Wake times")) { try WakeScheduler.cancelAll() }
        // 6. Logins and passwords in the Keychain.
        app.logins.keychain.removeEverything()
        if app.logins.keychain.storedCount > 0 { problems.append(String(localized: "Some logins are still in the Keychain.")) }
        // 7. Opening at login.
        let login = SMAppService.mainApp.status
        if login == .enabled || login == .requiresApproval {
            attempt(String(localized: "Open at login")) { try SMAppService.mainApp.unregister() }
        }
        // 8. Its folder in Application Support: the list, settings files, grabber projects, tools, extension copies.
        if fm.fileExists(atPath: Branding.supportFolder.path) {
            attempt(Branding.supportFolder.path) { try fm.removeItem(at: Branding.supportFolder) }
        }
        // 9. Settings, caches, web storage and saved window state.
        UserDefaults.standard.removePersistentDomain(forName: Branding.bundleID)
        let library = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        for path in ["Caches/\(Branding.bundleID)", "HTTPStorages/\(Branding.bundleID)", "HTTPStorages/\(Branding.bundleID).binarycookies",
                     "WebKit/\(Branding.bundleID)", "Saved Application State/\(Branding.bundleID).savedState"] {
            let url = library.appendingPathComponent(path)
            if fm.fileExists(atPath: url.path) { attempt(url.path) { try fm.removeItem(at: url) } }
        }
        // 10. The app itself, if asked.
        if moveAppToTrash, let app = Branding.appBundle?.bundleURL {
            attempt(app.lastPathComponent) { try fm.trashItem(at: app, resultingItemURL: nil) }
        }
        return problems
    }

    /// Quits at once, without the usual saving of the list, settings and windows (which would write them back).
    static func quitWithoutSaving() -> Never {
        // Anything written back while the results were shown goes too.
        try? FileManager.default.removeItem(at: Branding.supportFolder)
        UserDefaults.standard.removePersistentDomain(forName: Branding.bundleID)
        CFPreferencesAppSynchronize(Branding.bundleID as CFString)
        exit(0)
    }

    private static func unfinishedParts(_ app: AppState) -> LeftoverParts {
        let center = app.center
        let folders = [center.defaultFolder] + center.categories.map { center.folder(for: $0) } + center.items.map(\.folder)
            + center.items.compactMap(\.unfinishedFolder) + [app.unfinishedFolder]
        return LeftoverParts.all(in: folders, items: center.items)
    }

    /// Every browser that could have our helper registered: the known ones and those added by hand.
    private static func browserProfiles() -> [BrowserProfile] {
        BrowserProfile.all() + BrowserConnections.customFolders().map { BrowserProfile.custom(folder: URL(fileURLWithPath: $0, isDirectory: true)) }
    }
}
