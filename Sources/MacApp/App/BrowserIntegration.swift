import AppKit
import BrowserBridge
import DownloadEngine
import Observation

/// Which browsers on this Mac know about our native host, and the extension folders to load.
@MainActor
@Observable
final class BrowserConnections {
    struct Entry: Identifiable {
        let profile: BrowserProfile
        var status: HostManifest.Status
        var id: String { profile.id }
    }

    private(set) var entries: [Entry] = []
    var lastError: String?
    /// Nil when the app runs outside its bundle (e.g. `swift run`), where there is no helper to point at.
    let manifest: HostManifest? = Branding.nativeHostURL.map { HostManifest(hostPath: $0.path) }

    init() { refresh() }

    func refresh() {
        let custom = Self.customFolders().map { BrowserProfile.custom(folder: URL(fileURLWithPath: $0, isDirectory: true)) }
        entries = (BrowserProfile.all().filter(\.isPresent) + custom).map {
            Entry(profile: $0, status: manifest?.status(in: $0) ?? .notInstalled)
        }
    }

    // MARK: - Browsers the user added

    private static let customKey = "customBrowsers"

    static func customFolders() -> [String] { UserDefaults.standard.stringArray(forKey: customKey) ?? [] }

    /// Asks for a browser's folder in Application Support, adds it to the list and connects it.
    func addCustomBrowser() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose the Browser's Folder")
        panel.message = String(localized: "Choose the browser's folder in Application Support (for example “Arc” or “com.operasoftware.Opera”). Its extension must be the one in the Chromium or Firefox folder below.")
        panel.prompt = String(localized: "Add Browser")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let profile = BrowserProfile.custom(folder: folder)
        if entries.contains(where: { $0.profile.hostsFolder == profile.hostsFolder }) {
            lastError = String(localized: "\(profile.name) is already in the list.")
            return
        }
        UserDefaults.standard.set(Self.customFolders() + [folder.standardizedFileURL.path], forKey: Self.customKey)
        refresh()
        if let added = entries.first(where: { $0.profile.id == profile.id }) { connect([added.profile]) }
    }

    func removeCustomBrowser(_ profile: BrowserProfile) {
        disconnect(profile)
        UserDefaults.standard.set(Self.customFolders().filter { BrowserProfile.custom(folder: URL(fileURLWithPath: $0, isDirectory: true)).id != profile.id },
                                  forKey: Self.customKey)
        refresh()
    }

    func connect(_ profiles: [BrowserProfile]) {
        guard let manifest else { return }
        lastError = nil
        for profile in profiles {
            do { try manifest.install(in: profile) } catch { lastError = "\(profile.name): \(error.localizedDescription)" }
        }
        refresh()
    }

    func disconnect(_ profile: BrowserProfile) {
        lastError = nil
        do { try manifest?.uninstall(from: profile) } catch { lastError = "\(profile.name): \(error.localizedDescription)" }
        refresh()
    }

    /// Points browsers we connected earlier at this copy of the app (after it was moved or rebuilt elsewhere).
    /// Browsers never connected are left alone.
    func repairOutdated() {
        let outdated = entries.filter { $0.status == .outdated }.map(\.profile)
        if !outdated.isEmpty { connect(outdated) }
        refreshExtensionCopies(onlyIfPresent: true)
    }

    // MARK: - Extension folders

    /// Unpacked extensions are loaded from a copy in Application Support, so the browser keeps finding
    /// them when the app is rebuilt or moved.
    static var extensionsFolder: URL { Branding.supportFolder.appendingPathComponent("Browser Extensions", isDirectory: true) }

    func extensionFolder(_ family: BrowserProfile.Family) -> URL {
        Self.extensionsFolder.appendingPathComponent(family == .firefox ? "firefox" : "chromium", isDirectory: true)
    }

    /// Copies the extensions out of the app bundle. Returns false when the bundle has none.
    @discardableResult
    func refreshExtensionCopies(onlyIfPresent: Bool = false) -> Bool {
        guard let source = Branding.appBundle?.resourceURL?.appendingPathComponent("Extensions", isDirectory: true),
              FileManager.default.fileExists(atPath: source.path) else { return false }
        let fm = FileManager.default
        for family in [BrowserProfile.Family.chromium, .firefox] {
            let from = source.appendingPathComponent(family == .firefox ? "firefox" : "chromium")
            let to = extensionFolder(family)
            if onlyIfPresent && !fm.fileExists(atPath: to.path) { continue }
            try? fm.createDirectory(at: Self.extensionsFolder, withIntermediateDirectories: true)
            try? fm.removeItem(at: to)
            try? fm.copyItem(at: from, to: to)
        }
        return true
    }

    func revealExtension(_ family: BrowserProfile.Family) {
        guard refreshExtensionCopies() else {
            lastError = String(localized: "This copy of \(AppInfo.name) has no browser extensions. Build it with scripts/build-app.sh.")
            return
        }
        let folder = extensionFolder(family)
        let target = family == .firefox ? folder.appendingPathComponent("manifest.json") : folder
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    func copyExtensionPath(_ family: BrowserProfile.Family) {
        refreshExtensionCopies()
        let folder = extensionFolder(family)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(family == .firefox ? folder.appendingPathComponent("manifest.json").path : folder.path,
                                       forType: .string)
    }
}
