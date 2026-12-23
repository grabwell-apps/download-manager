import AppKit
import DownloadEngine
import Foundation

/// What the browser helpers do with a message from the extension: answer pings, and pass download requests to the
/// app through the spool folder, starting the app in the background if needed. Shared by the native-messaging
/// helper (Chrome, Edge, Firefox…) and the Safari extension's handler. Never downloads anything itself.
public enum HelperService {
    /// Protocol version the extension can check.
    public static let protocolVersion = 1

    public static func appIsRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Branding.bundleID).isEmpty
    }

    /// Starts the app without bringing it in front of the browser.
    public static func launchApp() {
        // From Safari's sandbox the app's bundle can't be read, so ask Launch Services where the app is.
        guard !appIsRunning(),
              let app = Branding.appBundle?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: Branding.bundleID)
        else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        let done = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, _ in done.signal() }
        _ = done.wait(timeout: .now() + 10)
    }

    /// The reply to one message, as a JSON object.
    public static func handle(_ message: Data, spool: Spool = Spool(), launch: () -> Void = launchApp) -> [String: Any] {
        guard var request = try? JSONDecoder().decode(BrowserRequest.self, from: message) else {
            return ["ok": false, "error": "Unreadable message"]
        }
        switch request.type {
        case "ping":
            return ["ok": true, "app": Branding.appName, "version": Branding.version, "protocol": protocolVersion,
                    "running": appIsRunning()]
        case "download":
            guard let batch = IncomingBatch(request) else { return ["ok": false, "error": "No web links to download"] }
            // A site the user chose to leave to the browser: the browser carries on with the download.
            if BrowserPass.takes(request) {
                return ["ok": false, "keepInBrowser": true, "error": "\(Branding.appName) handed this download back to the browser."]
            }
            if CaptureExceptions.keepsInBrowser(request, sites: CaptureExceptions.load()) {
                return ["ok": false, "keepInBrowser": true,
                        "error": "Downloads from this site stay in the browser (\(Branding.appName) › Settings › Browsers)."]
            }
            // Folders, queues and "don't ask" are for the user's own command line, never for a browser.
            request.command = nil
            do {
                try spool.write(request)
                launch()
                return ["ok": true, "accepted": batch.links.count]
            } catch {
                return ["ok": false, "error": "Could not pass the request to \(Branding.appName): \(error.localizedDescription)"]
            }
        case "grab":
            // "Explore this site…": the page to start the site grabber from, with the site's cookies if the user
            // chose to send them (passed on like a download's; the app keeps them in memory only).
            guard let page = request.pageURL.flatMap(URL.init(string:)), ["http", "https"].contains(page.scheme?.lowercased() ?? ""),
                  page.host?.isEmpty == false else { return ["ok": false, "error": "Not a web page"] }
            request.command = nil
            request.items = request.items.map { Array($0.prefix(1)) }
            do {
                try spool.write(request)
                launch()
                return ["ok": true]
            } catch {
                return ["ok": false, "error": "Could not pass the request to \(Branding.appName): \(error.localizedDescription)"]
            }
        default:
            return ["ok": false, "error": "Unknown request \(request.type)"]
        }
    }
}
