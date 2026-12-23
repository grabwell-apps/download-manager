import AppKit
import DownloadEngine
import Foundation

extension AppState {
    // MARK: - New versions of the app

    /// The automatic check: at most every two weeks, silent unless there's something new.
    func checkForUpdatesIfDue(now: Date = Date()) {
        guard autoCheckUpdates, Branding.updateFeed != nil, !checkingForUpdates,
              now.timeIntervalSince(lastUpdateCheck ?? .distantPast) >= UpdateCheck.interval else { return }
        checkForUpdates(userInitiated: false)
    }

    /// Asks the update feed for the newest version. Asked for by the user, it always answers (up to date, or
    /// what went wrong); the automatic check speaks only about a new version the user hasn't skipped.
    func checkForUpdates(userInitiated: Bool) {
        guard let feed = Branding.updateFeed else {
            if userInitiated {
                alert(String(localized: "Updates aren't set up for this copy"),
                      String(localized: "Its build has no update address. Set UPDATE_FEED_URL in branding.env (a small JSON file or a GitHub release) and build again."))
            }
            return
        }
        guard !checkingForUpdates else { return }
        checkingForUpdates = true
        Task {
            defer { checkingForUpdates = false }
            do {
                let update = try await UpdateCheck.fetch(feed, session: center.network.session())
                lastUpdateCheck = Date()
                let current = Branding.version
                guard UpdateCheck.isNewer(update.version, than: current) else {
                    if userInitiated { alert(String(localized: "You're up to date"), String(localized: "\(AppInfo.name) \(current) is the newest version.")) }
                    return
                }
                if !userInitiated, UserDefaults.standard.string(forKey: "skippedVersion") == update.version { return }
                offer(update, current: current)
            } catch {
                if userInitiated { alert(String(localized: "Couldn't check for updates"), error.localizedDescription) }
            }
        }
    }

    private func offer(_ update: AppUpdate, current: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        let newVersion = update.version.hasPrefix("v") ? String(update.version.dropFirst()) : update.version
        alert.messageText = String(localized: "\(AppInfo.name) \(newVersion) is available")
        let notes = update.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        alert.informativeText = String(localized: "You have \(current).") + (notes.isEmpty ? "" : "\n\n" + (notes.count > 700 ? notes.prefix(700) + "…" : notes))
            + (update.download != nil ? "\n\n" + String(localized: "It downloads like any other file; open it to install the new version.") : "")
        alert.addButton(withTitle: update.download != nil ? String(localized: "Download") : String(localized: "Open Release Page"))
        alert.addButton(withTitle: String(localized: "Later"))
        alert.addButton(withTitle: String(localized: "Skip This Version"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let file = update.download {
                let id = center.add(url: file, referrer: update.page?.absoluteString, note: "\(AppInfo.name) \(update.version)")
                showProgress(id, always: true)
            } else if let page = update.page {
                NSWorkspace.shared.open(page)
            }
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(update.version, forKey: "skippedVersion")
        default:
            break
        }
    }

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }
}
