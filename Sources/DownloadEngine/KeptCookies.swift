import Foundation

/// The cookies of an unfinished download (and of a video's parts), kept between launches so a later resume or
/// redownload still works, e.g. for a web player's video that needs the site's sign-in. The download list itself never
/// holds them (`DownloadItem.withoutCredentials`): the app keeps them in the Keychain and forgets them when the
/// download finishes or is removed.
public struct KeptCookies: Codable, Equatable, Sendable {
    /// The download's own Cookie header.
    public var cookie: String?
    /// A video's parts (by track), each with its Cookie header.
    public var parts: [String: String]?

    /// What `item` has to keep; nil when it has no cookies.
    public init?(of item: DownloadItem) {
        cookie = Self.cookie(in: item.headers)
        let partCookies = (item.media?.parts ?? [:]).compactMapValues { Self.cookie(in: $0.headers) }
        parts = partCookies.isEmpty ? nil : partCookies
        if cookie == nil && parts == nil { return nil }
    }

    /// Puts the cookies back where they were (unless the download already has its own).
    public func apply(to item: inout DownloadItem) {
        if let cookie, Self.cookie(in: item.headers) == nil { item.headers["Cookie"] = cookie }
        for (key, cookie) in parts ?? [:] where item.media?.parts[key] != nil {
            if Self.cookie(in: item.media?.parts[key]?.headers ?? [:]) == nil { item.media?.parts[key]?.headers["Cookie"] = cookie }
        }
    }

    static func cookie(in headers: [String: String]) -> String? {
        headers.first { $0.key.caseInsensitiveCompare("Cookie") == .orderedSame && !$0.value.isEmpty }?.value
    }
}

/// Where the app keeps `KeptCookies`, one entry per download (the Keychain).
public protocol CookieKeeper: AnyObject {
    func keep(_ cookies: KeptCookies, for id: UUID)
    func cookies(for id: UUID) -> KeptCookies?
    func forget(_ id: UUID)
    /// Every download with cookies kept.
    func keptIDs() -> Set<UUID>
}
