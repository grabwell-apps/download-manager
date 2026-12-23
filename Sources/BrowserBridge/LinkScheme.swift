import DownloadEngine
import Foundation

/// The app's own link scheme: `<scheme>://download?url=<address>[&url=…][&name=<file name>]` (also `<scheme>:download?…`).
/// Web pages can open it too, so it only ever names addresses (and a file name for one): the app asks about them in
/// its start window. Link files (.webloc, .url) opened with the app are read here as well.
public enum LinkScheme {
    /// Addresses in one of the app's scheme links or a link file. `scheme` is the app's own link scheme.
    public static func links(in url: URL, scheme: String, max maxLinks: Int = 1000) -> (urls: [URL], name: String?) {
        if url.scheme?.lowercased() == scheme.lowercased() {
            // <scheme>://download?url=…&url=…&name=…   (also <scheme>:download?url=…)
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let action = (components?.host ?? components?.path ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            guard action == "download" else { return ([], nil) }
            let items = components?.queryItems ?? []
            var seen = Set<URL>()
            let urls = items.filter { $0.name == "url" }.compactMap { $0.value.flatMap(URL.init(string:)) }
                .filter { DownloadItem.schemes.contains($0.scheme?.lowercased() ?? "") && !($0.host ?? "").isEmpty && seen.insert($0).inserted }
            let name = urls.count == 1 ? items.first { $0.name == "name" }?.value.flatMap(FileNaming.sanitize) : nil
            return (Array(urls.prefix(maxLinks)), name)
        }
        if url.isFileURL {
            return (Array(DroppedLink.links(from: url).prefix(maxLinks)), nil)
        }
        return ([], nil)
    }

}
