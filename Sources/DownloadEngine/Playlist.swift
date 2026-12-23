import Foundation

/// A playlist (a series, a course, a channel's uploads) downloaded as one entry in the list. Its videos are ordinary
/// downloads with `groupID` set; the group runs `maxSimultaneous` of them at a time, apart from the queues.
public struct DownloadGroup: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    /// The playlist's page.
    public var address: URL
    /// Where its videos are saved.
    public var folder: URL
    public var maxSimultaneous: Int
    public var dateAdded: Date
    /// The quality asked for, e.g. "1080p" or "Audio only".
    public var qualityLabel: String?
    /// Set when the entry holds a site grabber project's downloads rather than a playlist.
    public var grabber: GrabberGroupInfo?

    public init(id: UUID = UUID(), title: String, address: URL, folder: URL, maxSimultaneous: Int = DownloadGroup.defaultSimultaneous,
                dateAdded: Date = Date(), qualityLabel: String? = nil) {
        self.id = id
        self.title = title
        self.address = address
        self.folder = folder
        self.maxSimultaneous = max(1, maxSimultaneous)
        self.dateAdded = dateAdded
        self.qualityLabel = qualityLabel
    }

    public static let defaultSimultaneous = 4
    public static let simultaneousRange = 1...16
}

/// Totals for a playlist, from its videos.
public struct GroupSummary: Equatable, Sendable {
    public var total = 0
    public var completed = 0
    public var failed = 0
    public var downloading = 0
    public var queued = 0
    public var paused = 0
    public var receivedBytes: Int64 = 0
    /// Known only when every unfinished video's size is known.
    public var totalBytes: Int64?

    public init() {}

    /// The status the whole playlist shows: running if any video runs, else waiting, paused, failed, or finished.
    public var status: DownloadStatus {
        if downloading > 0 { return .downloading }
        if queued > 0 { return .queued }
        if paused > 0 { return .paused }
        if failed > 0 { return .failed }
        return .completed
    }

    /// Finished videos out of all of them.
    public var progress: Double { total == 0 ? 0 : Double(completed) / Double(total) }
    /// Nothing left to run: every video finished or failed.
    public var isDone: Bool { total > 0 && downloading == 0 && queued == 0 && paused == 0 }
}

/// One video of a playlist, as yt-dlp lists it (`--flat-playlist`: addresses and titles, no formats yet).
public struct PlaylistEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: String { url.absoluteString }
    public var url: URL
    public var title: String?
    public var duration: Double?
    /// 1-based position in the playlist.
    public var index: Int

    public init(url: URL, title: String?, duration: Double? = nil, index: Int) {
        self.url = url
        self.title = title
        self.duration = duration
        self.index = index
    }
}

public struct PlaylistListing: Hashable, Sendable {
    public var title: String?
    public var entries: [PlaylistEntry]
    /// Private, deleted or members-only videos the playlist lists but nobody can download.
    public var unavailable: Int

    public init(title: String?, entries: [PlaylistEntry], unavailable: Int = 0) {
        self.title = title
        self.entries = entries
        self.unavailable = unavailable
    }
}

/// Recognises playlist addresses, so the app can offer the whole playlist.
public enum PlaylistLink {
    static let youTubeHosts = ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be"]

    /// The address names a playlist: YouTube's `list=` (also on a video's page) or a /playlist page.
    public static func hasPlaylist(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), youTubeHosts.contains(host) else { return false }
        return listID(url) != nil
    }

    /// The address is only a playlist (no particular video in it), e.g. youtube.com/playlist?list=…
    public static func isPlaylistPage(_ url: URL) -> Bool {
        guard hasPlaylist(url) else { return false }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let hasVideo = components?.queryItems?.contains { $0.name == "v" && !($0.value ?? "").isEmpty } == true
            || url.host?.lowercased() == "youtu.be"
        return !hasVideo
    }

    /// The playlist's own page, for an address of a video inside it: youtube.com/playlist?list=<id>.
    public static func playlistPage(_ url: URL) -> URL? {
        guard hasPlaylist(url), let id = listID(url) else { return nil }
        var page = URLComponents(string: "https://www.youtube.com/playlist")!
        page.queryItems = [URLQueryItem(name: "list", value: id)]
        return page.url
    }

    static func listID(_ url: URL) -> String? {
        let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "list" }?.value
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// File names that keep the playlist's order in Finder: "01 - Title", "002 - Title" for 100 or more.
    public static func numberedName(_ title: String?, index: Int, count: Int) -> String {
        let width = max(2, String(count).count)
        let number = String(repeating: "0", count: max(0, width - String(index).count)) + String(index)
        guard let title = FileNaming.sanitize(title ?? ""), !title.isEmpty else { return number }
        return "\(number) - \(title)"
    }
}

extension ExtractorOutput {
    /// `yt-dlp --flat-playlist -J`: the playlist's title and each video's address and title.
    public static func playlist(_ data: Data) throws -> PlaylistListing {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaError.extractor(String(localized: "yt-dlp gave an answer that couldn't be read."))
        }
        guard let items = root["entries"] as? [Any] else {
            throw MediaError.notMedia(String(localized: "This page isn't a playlist."))
        }
        var entries: [PlaylistEntry] = []
        var unavailable = 0
        for case let entry as [String: Any] in items {
            // A playlist of playlists (a channel's tabs): those aren't videos.
            if let type = entry["_type"] as? String, type == "playlist" { continue }
            let title = entry["title"] as? String
            let availability = (entry["availability"] as? String)?.lowercased()
            if ["[private video]", "[deleted video]", "[unavailable video]"].contains(title?.lowercased() ?? "")
                || ["private", "needs_auth", "subscriber_only", "premium_only"].contains(availability ?? "") {
                unavailable += 1
                continue
            }
            guard let url = address(of: entry) else { continue }
            if entries.contains(where: { $0.url == url }) { continue }
            entries.append(PlaylistEntry(url: url, title: title, duration: (entry["duration"] as? NSNumber)?.doubleValue,
                                         index: entries.count + 1))
        }
        if entries.isEmpty {
            throw MediaError.notMedia(unavailable > 0 ? String(localized: "None of the playlist's videos can be downloaded (private or removed).")
                                                      : String(localized: "This playlist has no videos."))
        }
        return PlaylistListing(title: root["title"] as? String, entries: entries, unavailable: unavailable)
    }

    /// The video's page: its web address, or one made from YouTube's id.
    static func address(of entry: [String: Any]) -> URL? {
        for key in ["url", "webpage_url"] {
            if let text = entry[key] as? String, let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                return url
            }
        }
        if (entry["ie_key"] as? String)?.lowercased() == "youtube", let id = entry["id"] as? String,
           id.range(of: "^[A-Za-z0-9_-]{6,20}$", options: .regularExpression) != nil {
            return URL(string: "https://www.youtube.com/watch?v=\(id)")
        }
        return nil
    }
}

// MARK: - Playlists in the download list

extension DownloadCenter {
    /// Adds a playlist as one entry: each video becomes a download in `folder`, run `maxSimultaneous` at a time.
    /// With `numbered`, names start with the video's position ("01 - Title") so Finder keeps the order.
    @discardableResult
    public func addPlaylist(title: String, address: URL, entries: [PlaylistEntry], choice: MediaChoice, folder: URL,
                            maxSimultaneous: Int = DownloadGroup.defaultSimultaneous, numbered: Bool = true,
                            referrer: String? = nil, headers: [String: String] = [:], start: Bool = true) -> UUID {
        let group = DownloadGroup(title: title, address: address, folder: folder, maxSimultaneous: maxSimultaneous,
                                  qualityLabel: choice.label)
        groups.append(group)
        let count = entries.map(\.index).max() ?? entries.count
        for entry in entries {
            // The title becomes the file name once the format (and so the extension) is known.
            let title = numbered ? PlaylistLink.numberedName(entry.title, index: entry.index, count: count) : entry.title
            let plan = MediaPlan(source: .extractor, address: entry.url, choice: choice, title: title)
            addMedia(plan, folder: folder, referrer: referrer ?? address.absoluteString, headers: headers, groupID: group.id, start: start)
        }
        return group.id
    }

    public func group(_ id: UUID) -> DownloadGroup? { groups.first { $0.id == id } }

    /// A playlist's videos, in playlist order.
    public func items(inGroup id: UUID) -> [DownloadItem] { items.filter { $0.groupID == id } }

    public func summary(ofGroup id: UUID) -> GroupSummary {
        var s = GroupSummary()
        var total: Int64? = 0
        for item in items where item.groupID == id {
            s.total += 1
            switch item.status {
            case .completed: s.completed += 1
            case .failed: s.failed += 1
            case .downloading: s.downloading += 1
            case .queued: s.queued += 1
            case .paused: s.paused += 1
            }
            s.receivedBytes += item.receivedBytes
            if let known = item.totalBytes ?? (item.status == .completed ? item.receivedBytes : nil) {
                total = total.map { $0 + known }
            } else {
                total = nil
            }
        }
        s.totalBytes = s.total > 0 ? total : nil
        return s
    }

    /// How many videos of the playlist download at the same time.
    public func setMaxSimultaneous(_ value: Int, groupID: UUID) {
        guard let g = groups.firstIndex(where: { $0.id == groupID }) else { return }
        groups[g].maxSimultaneous = min(DownloadGroup.simultaneousRange.upperBound, max(1, value))
        pump()
    }

    /// Download ids for a selection that may include playlists (a playlist stands for all its videos).
    public func expand(_ ids: some Sequence<UUID>) -> Set<UUID> {
        var out = Set<UUID>()
        for id in ids {
            if groups.contains(where: { $0.id == id }) {
                out.formUnion(items.filter { $0.groupID == id }.map(\.id))
            } else {
                out.insert(id)
            }
        }
        return out
    }
}
