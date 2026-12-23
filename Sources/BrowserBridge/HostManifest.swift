import DownloadEngine
import Foundation

/// A browser whose native-messaging folder we can register the host in.
public struct BrowserProfile: Identifiable, Hashable, Sendable {
    public enum Family: String, Sendable { case chromium, firefox }

    public let id: String
    public let name: String
    public let family: Family
    /// The browser's folder in Application Support; it exists once the browser has been run.
    public let supportFolder: URL
    /// Added by the user (a browser that isn't in the built-in list).
    public let isCustom: Bool

    public init(id: String, name: String, family: Family, supportFolder: URL, isCustom: Bool = false) {
        self.id = id
        self.name = name
        self.family = family
        self.supportFolder = supportFolder
        self.isCustom = isCustom
    }

    /// A browser the user points at by its folder in Application Support. A Firefox-like browser keeps a
    /// profiles.ini there; a Chromium-like one keeps "Local State" there or in a "User Data" folder inside it
    /// (where its NativeMessagingHosts folder belongs).
    public static func custom(folder: URL, name: String? = nil) -> BrowserProfile {
        let fm = FileManager.default
        var folder = folder.standardizedFileURL
        let family: Family = fm.fileExists(atPath: folder.appendingPathComponent("profiles.ini").path) ? .firefox : .chromium
        let userData = folder.appendingPathComponent("User Data", isDirectory: true)
        if family == .chromium, !fm.fileExists(atPath: folder.appendingPathComponent("Local State").path),
           fm.fileExists(atPath: userData.appendingPathComponent("Local State").path) {
            folder = userData
        }
        let shown = name ?? (folder.lastPathComponent == "User Data" ? folder.deletingLastPathComponent() : folder).lastPathComponent
        return BrowserProfile(id: "custom:" + folder.path, name: shown, family: family, supportFolder: folder, isCustom: true)
    }

    public var hostsFolder: URL { supportFolder.appendingPathComponent("NativeMessagingHosts", isDirectory: true) }
    public var isPresent: Bool { FileManager.default.fileExists(atPath: supportFolder.path) }

    public static func all(applicationSupport base: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) -> [BrowserProfile] {
        func p(_ id: String, _ name: String, _ family: Family, _ path: String) -> BrowserProfile {
            BrowserProfile(id: id, name: name, family: family, supportFolder: base.appendingPathComponent(path, isDirectory: true))
        }
        return [
            p("chrome", "Google Chrome", .chromium, "Google/Chrome"),
            p("chrome-beta", "Google Chrome Beta", .chromium, "Google/Chrome Beta"),
            p("chrome-canary", "Google Chrome Canary", .chromium, "Google/Chrome Canary"),
            p("chromium", "Chromium", .chromium, "Chromium"),
            p("edge", "Microsoft Edge", .chromium, "Microsoft Edge"),
            p("brave", "Brave", .chromium, "BraveSoftware/Brave-Browser"),
            p("vivaldi", "Vivaldi", .chromium, "Vivaldi"),
            p("firefox", "Firefox", .firefox, "Mozilla"),
        ]
    }
}

/// Writes and checks the small JSON files that tell a browser where our native host is
/// and which extension may start it.
public struct HostManifest: Sendable {
    public var hostName: String
    public var description: String
    /// Absolute path of the NativeHost executable inside the app bundle.
    public var hostPath: String
    public var chromeExtensionIDs: [String]
    public var firefoxExtensionIDs: [String]

    public init(hostName: String = Branding.nativeHostName, description: String = "\(Branding.appName) browser helper",
                hostPath: String, chromeExtensionIDs: [String] = Branding.chromeExtensionID.map { [$0] } ?? [],
                firefoxExtensionIDs: [String] = Branding.firefoxExtensionID.map { [$0] } ?? []) {
        self.hostName = hostName
        self.description = description
        self.hostPath = hostPath
        self.chromeExtensionIDs = chromeExtensionIDs
        self.firefoxExtensionIDs = firefoxExtensionIDs
    }

    public func json(for family: BrowserProfile.Family) -> Data {
        var object: [String: Any] = ["name": hostName, "description": description, "path": hostPath, "type": "stdio"]
        switch family {
        case .chromium: object["allowed_origins"] = chromeExtensionIDs.map { "chrome-extension://\($0)/" }
        case .firefox: object["allowed_extensions"] = firefoxExtensionIDs
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    public func file(in browser: BrowserProfile) -> URL { browser.hostsFolder.appendingPathComponent(hostName + ".json") }

    public enum Status: Equatable, Sendable {
        case notInstalled
        case installed
        /// A manifest is there but points at another copy of the app or another extension.
        case outdated
    }

    public func status(in browser: BrowserProfile) -> Status {
        guard let data = try? Data(contentsOf: file(in: browser)) else { return .notInstalled }
        let current = try? JSONSerialization.jsonObject(with: data) as? NSDictionary
        let wanted = try? JSONSerialization.jsonObject(with: json(for: browser.family)) as? NSDictionary
        return current == wanted ? .installed : .outdated
    }

    public func install(in browser: BrowserProfile) throws {
        try FileManager.default.createDirectory(at: browser.hostsFolder, withIntermediateDirectories: true)
        try json(for: browser.family).write(to: file(in: browser), options: .atomic)
    }

    public func uninstall(from browser: BrowserProfile) throws {
        let url = file(in: browser)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}
