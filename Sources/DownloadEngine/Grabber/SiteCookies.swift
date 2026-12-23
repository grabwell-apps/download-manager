import Foundation

/// A site's cookies (from a sign-in in the grabber, or sent by the browser) go only to that site, the start address's
/// main domain and its subdomains, never to other servers the site links to.
public enum SiteCookies {
    /// Whether `url` is on the site of `start` (same main domain).
    public static func isOnSite(_ url: URL, start: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty, let origin = start.host?.lowercased(), !origin.isEmpty else { return false }
        return SiteScope.mainDomain(of: host) == SiteScope.mainDomain(of: origin)
    }

    /// `headers` for a request to `url`: without the Cookie header when `url` is on another site.
    public static func headers(_ headers: [String: String], for url: URL, start: URL) -> [String: String] {
        guard headers.keys.contains(where: { $0.caseInsensitiveCompare("Cookie") == .orderedSame }),
              !isOnSite(url, start: start) else { return headers }
        return headers.filter { $0.key.caseInsensitiveCompare("Cookie") != .orderedSame }
    }
}
