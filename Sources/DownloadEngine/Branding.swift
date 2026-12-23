import Foundation

/// The product's name and identifiers, read from the app bundle's Info.plist.
///
/// `scripts/build-app.sh` writes them there from `branding.env`, so renaming the product never touches code.
/// Code run outside the bundle (tests, `swift run`) gets neutral fallbacks.
public enum Branding {
    /// Info.plist keys added for our own use.
    public enum Key {
        public static let nativeHostName = "DMNativeHostName"
        public static let nativeHostExecutable = "DMNativeHostExecutable"
        /// The command-line tool's file name in `Contents/MacOS`.
        public static let commandName = "DMCommandName"
        /// The app's own link scheme (`<scheme>://download?url=…`).
        public static let urlScheme = "DMURLScheme"
        /// Where to look for new versions of the app (empty: no update checks).
        public static let updateFeed = "DMUpdateFeed"
        public static let chromeExtensionID = "DMChromeExtensionID"
        public static let firefoxExtensionID = "DMFirefoxExtensionID"
        /// The app's name, identifier and version, copied into the Safari extension's own Info.plist: its sandbox
        /// can't read the app's Info.plist when the app lives in the home folder.
        public static let appName = "DMAppName"
        public static let appBundleID = "DMAppBundleID"
        public static let appVersion = "DMAppVersion"
    }

    /// The enclosing `.app`, found from the running executable. Works for the app and for helpers in
    /// `Contents/MacOS` (the native host), which `Bundle.main` does not always resolve to the app.
    public static let appBundle: Bundle? = {
        var url = Bundle.main.executableURL?.resolvingSymlinksInPath()
        while let current = url, current.path != "/" {
            if current.pathExtension == "app" { return Bundle(url: current) }
            url = current.deletingLastPathComponent()
        }
        return nil
    }()

    /// Where the translations are, for the user's language. The command-line tool runs from `Contents/Helpers`, where
    /// `Bundle.main` is just that folder with no translations, and macOS gives other bundles the main bundle's
    /// language (so the app's would always answer in English). So the language is chosen here from the user's
    /// preferred languages, and its `.lproj` folder is used as the bundle. Outside an app: `Bundle.main` (English).
    public static let textBundle: Bundle = {
        guard let app = appBundle, Bundle.main.bundleURL != app.bundleURL else { return .main }
        let language = Bundle.preferredLocalizations(from: app.localizations, forPreferences: Locale.preferredLanguages).first
        return language.flatMap { app.path(forResource: $0, ofType: "lproj") }.flatMap(Bundle.init(path:)) ?? app
    }()

    /// A key from the running bundle's own Info.plist first (the Safari extension carries copies), then the app's.
    private static func value(_ key: String) -> String? {
        let own = (Bundle.main.object(forInfoDictionaryKey: key) as? String).flatMap { $0.isEmpty ? nil : $0 }
        return own ?? (appBundle?.object(forInfoDictionaryKey: key) as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func appValue(_ key: String) -> String? {
        (appBundle?.object(forInfoDictionaryKey: key) as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    public static var appName: String {
        value(Key.appName) ?? appValue("CFBundleDisplayName") ?? appValue("CFBundleName") ?? "Download Manager"
    }
    public static var bundleID: String { value(Key.appBundleID) ?? appBundle?.bundleIdentifier ?? "local.download-manager" }
    public static var version: String { value(Key.appVersion) ?? appValue("CFBundleShortVersionString") ?? "dev" }
    public static var nativeHostName: String { value(Key.nativeHostName) ?? "local.download_manager.browser_host" }
    /// The browser helper inside the app bundle, if this is a built app.
    public static var nativeHostURL: URL? {
        guard let bundle = appBundle, let name = value(Key.nativeHostExecutable) else { return nil }
        let url = bundle.bundleURL.appendingPathComponent("Contents/MacOS/\(name)")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }
    /// The app's link scheme, e.g. for links in Shortcuts or scripts.
    public static var urlScheme: String { value(Key.urlScheme) ?? "download-manager" }
    /// The command-line tool's name, e.g. what to type in Terminal.
    public static var commandName: String { value(Key.commandName) ?? "download" }
    /// The command-line tool inside the app bundle, if this is a built app.
    public static var commandURL: URL? {
        guard let bundle = appBundle, let name = value(Key.commandName) else { return nil }
        let url = bundle.bundleURL.appendingPathComponent("Contents/Helpers/\(name)")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }
    /// The update feed (a JSON file or a GitHub latest-release address), if this build has one.
    public static var updateFeed: URL? {
        value(Key.updateFeed).flatMap(URL.init(string:)).flatMap { ["https", "http"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
    }
    public static var chromeExtensionID: String? { value(Key.chromeExtensionID) }
    public static var firefoxExtensionID: String? { value(Key.firefoxExtensionID) }

    /// `~/Library/Application Support/<name>`: the download list and the browser spool live here.
    /// The user's real folder even from a sandboxed process (the Safari extension), whose own
    /// Application Support would be inside its container.
    public static var supportFolder: URL {
        if let home = getpwuid(getuid())?.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: home), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
                .appendingPathComponent(appName, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(appName, isDirectory: true)
    }
}
