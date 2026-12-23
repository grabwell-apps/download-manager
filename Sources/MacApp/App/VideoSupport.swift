import DownloadEngine
import Foundation
import Observation

/// A video the user may download: a stream the browser saw, a page (yt-dlp finds the video), or an
/// address typed into the Add sheet. Shown as the quality picker.
struct MediaRequest: Identifiable {
    let id = UUID()
    var source: MediaPlan.Source
    var address: URL
    var headers: [String: String] = [:]
    var referrer: String?
    var title: String?
    var folder: URL?
}

/// What happens when a video comes from the browser.
enum VideoQuality: String, CaseIterable, Identifiable {
    /// Show the quality list.
    case ask
    /// Take the best quality that can be saved without extra tools.
    case best

    var id: String { rawValue }
    var title: String { self == .ask ? String(localized: "Ask every time") : String(localized: "Best quality, without asking") }
}

/// yt-dlp and Deno for the Settings › Video tab and the quality picker: what's installed, and
/// installing or updating them in the background.
@MainActor
@Observable
final class VideoTools {
    @ObservationIgnored let tools: MediaTools
    private(set) var state: MediaTools.State
    private(set) var isInstalled = false
    private(set) var ffmpegPath: String?
    private(set) var ytDLPVersion: String?
    private(set) var denoVersion: String?
    /// The app's own yt-dlp is in use (no newer one was installed).
    private(set) var usesBundled = false
    /// Updates were installed next to the app's own copies.
    private(set) var hasUpdates = false
    var hasBundled: Bool { tools.bundled != nil }
    private(set) var busy = false
    var message: String?
    @ObservationIgnored private var timer: Timer?

    init(tools: MediaTools = MediaTools()) {
        self.tools = tools
        state = tools.state
        refresh()
    }

    func refresh() {
        state = tools.state
        isInstalled = tools.isInstalled
        ffmpegPath = tools.ffmpegURL?.path
        ytDLPVersion = tools.ytDLPVersion
        denoVersion = tools.denoVersion
        usesBundled = tools.usesBundledYtDLP
        hasUpdates = tools.state.ytDLPVersion != nil || tools.state.denoVersion != nil
    }

    /// Installs yt-dlp and Deno, or updates them to the newest release of the chosen channel.
    func installOrUpdate(force: Bool = false, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard !busy else { return }
        busy = true
        message = isInstalled ? String(localized: "Checking for updates…") : String(localized: "Installing…")
        let tools = self.tools
        Task {
            var ok = false
            do {
                let changed = try await tools.installOrUpdate(force: force) { text in
                    Task { @MainActor in self.message = text }
                }
                ok = true
                message = changed ? String(localized: "Now using yt-dlp \(tools.ytDLPVersion ?? "") and Deno \(tools.denoVersion ?? "").") : String(localized: "Already up to date.")
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            busy = false
            refresh()
            completion?(ok)
        }
    }

    func setChannel(_ channel: MediaTools.Channel) {
        tools.update { $0.channel = channel }
        refresh()
        if isInstalled { installOrUpdate() }
    }

    func setAutoUpdate(_ on: Bool) {
        tools.update { $0.autoUpdate = on }
        refresh()
    }

    func remove() {
        tools.remove()
        message = tools.isInstalled ? String(localized: "Back to the versions that came with the app.") : String(localized: "Removed.")
        refresh()
    }

    /// Checks for new releases once a day (yt-dlp often fixes YouTube within days of a change).
    func startDailyChecks() {
        check()
        timer = Timer.scheduledTimer(withTimeInterval: 3 * 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    private func check() {
        guard !busy, tools.isInstalled, tools.state.autoUpdate else { return }
        let tools = self.tools
        Task {
            await tools.checkIfDue()
            refresh()
        }
    }
}
