import AppKit
import BrowserBridge
import DownloadEngine
import Foundation

/// Links that come from outside the app other than from a browser: the app's own link scheme
/// (`<scheme>://download?url=…`), link files dropped on the Dock icon or opened with the app, and the Services menu
/// (also text dropped on the Dock icon). They always open the start window (or the link list, for many): a web page
/// can open the link scheme, so nothing from here may choose a folder or skip the question.
enum ExternalLinks {
    /// Most links taken from one selection or file.
    static let maxLinks = 1000

    /// Opens what the system handed the app (a scheme link, or files dropped on the Dock icon).
    static func open(_ urls: [URL], scheme: String = Branding.urlScheme) {
        var all: [URL] = []
        var name: String?
        for url in urls {
            let found = LinkScheme.links(in: url, scheme: scheme, max: maxLinks)
            all += found.urls
            if urls.count == 1 { name = found.name }
        }
        if !send(all, name: name, from: urls.contains { !$0.isFileURL } ? "link" : "Dock") { NSSound.beep() }
    }

    /// Asks the app about these links, as for a browser's (through the request folder, so it also works while the
    /// app is still starting). False if there were none.
    @discardableResult
    static func send(_ urls: [URL], name: String? = nil, from source: String) -> Bool {
        var seen = Set<URL>()
        let urls = urls.filter { seen.insert($0).inserted }
        guard !urls.isEmpty else { return false }
        var request = BrowserRequest(type: "download", kind: "cli",
                                     items: urls.map { .init(url: $0.absoluteString, fileName: urls.count == 1 ? name : nil) },
                                     browser: source)
        request.command = .init(start: "ask")
        return (try? Spool().write(request)) != nil
    }
}

/// The Services menu's "Download with …" (and text or links dropped on the Dock icon).
final class ServiceProvider: NSObject {
    @objc func downloadLinks(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        var urls: [URL] = []
        for url in (pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? [] {
            urls += url.isFileURL ? DroppedLink.links(from: url) : (DownloadItem.schemes.contains(url.scheme?.lowercased() ?? "") ? [url] : [])
        }
        if let text = pasteboard.string(forType: .string) { urls += LinkText.urls(in: String(text.prefix(2_000_000))) }
        if !ExternalLinks.send(Array(urls.prefix(ExternalLinks.maxLinks)), from: "Services") {
            error.pointee = String(localized: "There are no web addresses in what you selected.") as NSString
        }
    }
}
