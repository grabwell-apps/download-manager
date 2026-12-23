import Foundation

/// Where a download stands.
public enum DownloadStatus: String, Codable, Sendable {
    /// Waiting for a free slot in its queue.
    case queued
    case downloading
    case paused
    case completed
    case failed

    public var isActive: Bool { self == .queued || self == .downloading }
}

/// One byte range of a download, fetched by one connection. `end` is inclusive.
public struct Segment: Codable, Hashable, Sendable {
    public var start: Int64
    public var end: Int64
    public var received: Int64

    public init(start: Int64, end: Int64, received: Int64 = 0) {
        self.start = start
        self.end = end
        self.received = received
    }

    public var length: Int64 { end - start + 1 }
    public var remaining: Int64 { max(0, length - received) }
    public var isComplete: Bool { remaining == 0 }
    /// The next byte this segment still needs.
    public var nextOffset: Int64 { start + received }
}

/// What the server told us about the file, used to resume safely.
public struct ServerInfo: Codable, Hashable, Sendable {
    public var totalBytes: Int64?
    public var acceptsRanges: Bool
    public var etag: String?
    public var lastModified: String?
    public var mimeType: String?

    public init(totalBytes: Int64? = nil, acceptsRanges: Bool = false, etag: String? = nil,
                lastModified: String? = nil, mimeType: String? = nil) {
        self.totalBytes = totalBytes
        self.acceptsRanges = acceptsRanges
        self.etag = etag
        self.lastModified = lastModified
        self.mimeType = mimeType
    }

    /// Validator for `If-Range`: a strong ETag, else Last-Modified.
    public var ifRangeValidator: String? {
        if let etag, !etag.hasPrefix("W/") { return etag }
        return lastModified
    }

    /// The validator to resume with. Ignoring date changes leaves out Last-Modified (some servers change it
    /// without changing the file); a strong ETag and the size are still checked.
    public func validator(ignoringDateChanges: Bool) -> String? {
        if let etag, !etag.hasPrefix("W/") { return etag }
        return ignoringDateChanges ? nil : lastModified
    }
}

/// What to do when one download finishes (set in its window, "When Done").
public enum CompletionAction: String, Codable, Sendable, CaseIterable {
    case nothing, openFile, showInFinder, sleep, shutDown, quitApp
}

/// One connection of a running download, for the connections table.
public struct ConnectionInfo: Hashable, Sendable, Identifiable {
    public var id: Int { number }
    /// 1, 2, 3… Numbers are reused when a connection ends and another starts.
    public var number: Int
    /// First byte this connection asked for, and the last (nil: to the end).
    public var start: Int64
    public var end: Int64?
    /// Bytes this connection has received so far.
    public var received: Int64
    /// What it's doing: "Connecting…", "Receiving data…", "Finished its part"…
    public var state: String
    public var isActive: Bool
}

/// A download in the list.
public struct DownloadItem: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var url: URL
    /// The page the link came from; sent as Referer.
    public var referrer: String?
    /// Final file name. Empty until the server's answer decides it, unless the user chose one.
    public var fileName: String
    public var fileNameChosenByUser: Bool
    /// Folder the finished file goes to.
    public var folder: URL
    public var categoryID: String?
    public var queueID: String
    public var note: String
    public var status: DownloadStatus
    public var errorMessage: String?
    public var server: ServerInfo?
    public var segments: [Segment]
    /// Bytes written when the size is unknown or the server can't do ranges (one sequential stream).
    public var streamedBytes: Int64
    public var maxConnections: Int
    public var dateAdded: Date
    public var dateCompleted: Date?
    /// Extra request headers from a browser (cookies, user agent). Credentials are held in memory only:
    /// see `withoutCredentials`.
    public var headers: [String: String]
    /// Largest byte range one request asks for. Some servers (video CDNs) slow down huge ranges, so the
    /// download asks for pieces of this size one after another. Nil: whole ranges.
    public var maxRequestBytes: Int64?
    /// Set for a video/audio download assembled from separate parts (streams, sites found with yt-dlp).
    public var media: MediaPlan?
    /// This download's own speed limit, bytes per second (on top of the global one).
    public var speedLimit: Double?
    /// Keep `speedLimit` when the download is paused and resumed (otherwise it ends with the pause).
    public var keepsSpeedLimit: Bool?
    /// What to do when it finishes, and whether to show the Download Complete window (nil: the app's setting).
    public var whenDone: CompletionAction?
    public var showsCompleteWindow: Bool?
    /// Replace a file with the same name in the folder when finished (the user chose to), instead of numbering.
    public var replacesExisting: Bool?
    /// The name the server or user wanted, before " (2)" was added because the name was taken.
    public var requestedName: String?
    /// When it last started (shown as "Last try"); `errorMessage` holds the result of that try.
    public var dateLastTry: Date?
    /// The server asked for a login that wasn't given (or was refused): set when it stops for that reason.
    public var needsLogin: Bool?
    /// The user name of this download's own login (its password is kept in the Keychain), for display.
    public var loginUser: String?
    /// How many times its queue has retried it after it failed (reset when the queue starts).
    public var queueRetries: Int?
    /// When it was last checked for a newer version on the server.
    public var lastChecked: Date?
    /// The playlist it belongs to (a `DownloadGroup`), which decides when it runs.
    public var groupID: UUID?
    /// Started early while its start window is open: it waits in a temporary folder, out of the list,
    /// until the user says Start or Later (`DownloadCenter.confirmStart`), and goes if they cancel.
    public var awaitingStart: Bool?
    /// Taken over from a browser that was downloading it as a file (not a page), so a web page coming back
    /// instead means the site wouldn't hand the file over a second time.
    public var fromBrowserCapture: Bool?
    /// The proxy of the browser it was taken over from, when that differs from the app's: one more try goes
    /// that way if the download can't connect (`triedBrowserProxy` then says so, and later tries keep using it).
    public var browserProxy: ProxySettings?
    public var triedBrowserProxy: Bool?
    /// Where the unfinished data waits, when the user keeps unfinished downloads in a folder of their own (nil:
    /// next to the finished file). Set when the download starts from nothing, so changing the setting later
    /// never strands data that is already there.
    public var unfinishedFolder: URL?

    public init(id: UUID = UUID(), url: URL, referrer: String? = nil, fileName: String = "", folder: URL,
                categoryID: String? = nil, queueID: String = DownloadQueue.mainID, note: String = "",
                maxConnections: Int = 8, headers: [String: String] = [:], dateAdded: Date = Date()) {
        self.id = id
        self.url = url
        self.referrer = referrer
        self.fileName = fileName
        fileNameChosenByUser = !fileName.isEmpty
        self.folder = folder
        self.categoryID = categoryID
        self.queueID = queueID
        self.note = note
        status = .paused
        server = nil
        segments = []
        streamedBytes = 0
        self.maxConnections = maxConnections
        self.dateAdded = dateAdded
        self.headers = headers
    }

    /// Header names never written to disk. After a relaunch such a download resumes without them.
    public static let credentialHeaders: Set<String> = ["cookie", "authorization", "proxy-authorization"]
    /// Address kinds the app downloads itself.
    public static let schemes: Set<String> = ["http", "https", "ftp"]

    /// The address without a password in it (ftp://user:password@host/…).
    public static func withoutPassword(_ url: URL) -> URL {
        guard url.password != nil, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.password = nil
        return parts.url ?? url
    }

    /// This item minus cookies and other credentials, for saving.
    public var withoutCredentials: DownloadItem {
        var copy = self
        copy.headers = headers.filter { !Self.credentialHeaders.contains($0.key.lowercased()) }
        copy.url = Self.withoutPassword(url)
        if let parts = media?.parts { copy.media?.parts = parts.mapValues(\.withoutCredentials) }
        return copy
    }

    public var totalBytes: Int64? { server?.totalBytes }

    public var receivedBytes: Int64 {
        segments.isEmpty ? streamedBytes : segments.reduce(0) { $0 + $1.received }
    }

    public var progress: Double? {
        guard let total = totalBytes, total > 0 else { return status == .completed ? 1 : nil }
        return min(1, Double(receivedBytes) / Double(total))
    }

    /// The finished file.
    public var destination: URL { folder.appendingPathComponent(fileName.isEmpty ? "download" : fileName) }

    /// Ending of the file that holds an unfinished download. Neutral, so a product rename never orphans parts.
    public static let partialSuffix = ".partial"

    /// Where bytes go while downloading; renamed to `destination` when done. In a folder of unfinished downloads
    /// the name also carries the download's short id, since downloads bound for different folders meet there.
    public var partialFile: URL {
        let name = fileName.isEmpty ? "download" : fileName
        guard let unfinishedFolder else { return folder.appendingPathComponent(name + DownloadItem.partialSuffix) }
        return unfinishedFolder.appendingPathComponent(name + "." + id.uuidString.prefix(8).lowercased() + DownloadItem.partialSuffix)
    }

    /// Hidden folder that holds a video's parts until they are combined.
    public var partsFolder: URL {
        (unfinishedFolder ?? folder).appendingPathComponent(".\(id.uuidString).parts", isDirectory: true)
    }

    /// Display name before the server has answered.
    public var displayName: String {
        fileName.isEmpty ? (FileNaming.name(fromURL: url) ?? url.host ?? url.absoluteString) : fileName
    }
}

/// A named list of downloads that run with their own limit of simultaneous downloads. A queue can be started
/// (all its unfinished downloads run, a few at a time) and stopped, by hand or on a schedule.
public struct DownloadQueue: Codable, Identifiable, Hashable, Sendable {
    public static let mainID = "main"
    /// Not in any queue: starting a queue never picks it up; it runs only when resumed, at once.
    public static let noneID = "none"
    public var id: String
    public var name: String
    public var maxSimultaneous: Int
    /// Started: it is working through its downloads. Stops by itself when none are left.
    public var isRunning: Bool?
    /// Times a failed download is tried again while the queue runs; nil: without end, like the original's default.
    public var retries: Int?
    /// What to do when the queue has worked through all its downloads.
    public var whenDone: CompletionAction?
    public var schedule: QueueSchedule?
    /// A synchronization queue: when it starts, it also checks its finished files and downloads newer versions.
    public var synchronizes: Bool?
    /// When it last checked its finished files.
    public var lastSync: Date?

    public init(id: String, name: String, maxSimultaneous: Int) {
        self.id = id
        self.name = name
        self.maxSimultaneous = maxSimultaneous
    }

    public static let main = DownloadQueue(id: mainID, name: String(localized: "Main"), maxSimultaneous: 3)
}

/// A time of day, in the user's time zone.
public struct TimeOfDay: Codable, Hashable, Sendable {
    public var hour: Int
    public var minute: Int
    public init(hour: Int, minute: Int) { self.hour = hour; self.minute = minute }
}

/// When a queue starts and stops by itself.
public struct QueueSchedule: Codable, Hashable, Sendable {
    /// Start at this time (nil: no scheduled start).
    public var startAt: TimeOfDay?
    /// Stop at this time (nil: it runs until done).
    public var stopAt: TimeOfDay?
    /// Weekdays to start on (1 = Sunday … 7 = Saturday). Empty: once, on `onceOn`.
    public var days: Set<Int>
    /// The day for a one-time start.
    public var onceOn: Date?
    /// Start whenever the app opens.
    public var startOnLaunch: Bool
    /// Wake the Mac shortly before each start (see `WakePlan`; needs an administrator's password to set up).
    public var wakeMac: Bool?
    /// After each scheduled start, start again every this many minutes until the stop time (or for a day
    /// without one): useful for synchronization queues. A queue still running is left alone.
    public var repeatMinutes: Int?
    public static let repeatRange = 5...(24 * 60)

    public init(startAt: TimeOfDay? = nil, stopAt: TimeOfDay? = nil, days: Set<Int> = [], onceOn: Date? = nil, startOnLaunch: Bool = false) {
        self.startAt = startAt
        self.stopAt = stopAt
        self.days = days
        self.onceOn = onceOn
        self.startOnLaunch = startOnLaunch
    }

    public enum Change: Equatable, Sendable { case start, stop }

    /// What should happen to the queue for the time that passed between two checks, if anything: the later of
    /// the last start time and the last stop time in (from, to] wins. Catches up after sleep (up to a week).
    public func change(from: Date, to: Date, calendar: Calendar = .current) -> Change? {
        guard to > from else { return nil }
        let start = lastStart(from: from, to: to, calendar: calendar)
        let stop = stopAt.flatMap { lastMoment($0, from: from, to: to, calendar: calendar, isStart: false) }
        switch (start, stop) {
        case let (a?, b?): return a >= b ? .start : .stop
        case (_?, nil): return .start
        case (nil, _?): return .stop
        default: return nil
        }
    }

    /// The next scheduled start after `date`, for showing in the app.
    public func nextStart(after date: Date, calendar: Calendar = .current) -> Date? {
        guard startAt != nil else { return nil }
        // From the day before: a run that repeats past midnight belongs to the day it began.
        var best: Date?
        for offset in -1...7 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: date)),
                  runs(on: day, calendar: calendar) else { continue }
            if let moment = startMoments(on: day, calendar: calendar).first(where: { $0 > date }) { best = min(best ?? moment, moment) }
            if best != nil, offset >= 1 { break }
        }
        return best
    }

    /// Every start of the run that begins on `day`: the start time, then each repeat before the stop time.
    func startMoments(on day: Date, calendar: Calendar) -> [Date] {
        guard let startAt, let first = calendar.date(bySettingHour: startAt.hour, minute: startAt.minute, second: 0, of: day) else { return [] }
        guard let every = repeatMinutes, Self.repeatRange.contains(every) else { return [first] }
        var end = first.addingTimeInterval(86_400)
        if let stopAt, var stop = calendar.date(bySettingHour: stopAt.hour, minute: stopAt.minute, second: 0, of: day) {
            if stop <= first { stop = calendar.date(byAdding: .day, value: 1, to: stop) ?? end }
            end = min(end, stop)
        }
        return Array(stride(from: first, to: end, by: TimeInterval(every * 60)))
    }

    private func lastStart(from: Date, to: Date, calendar: Calendar) -> Date? {
        guard startAt != nil else { return nil }
        let earliest = max(calendar.startOfDay(for: from), calendar.startOfDay(for: to.addingTimeInterval(-7 * 86_400)))
        var day = calendar.startOfDay(for: to)
        var best: Date?
        // One day further back than the window: yesterday's repeats can run past midnight.
        while let previous = calendar.date(byAdding: .day, value: -1, to: earliest), day >= previous {
            if runs(on: day, calendar: calendar),
               let moment = startMoments(on: day, calendar: calendar).last(where: { $0 > from && $0 <= to }) {
                best = max(best ?? moment, moment)
            }
            guard let next = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = next
        }
        return best
    }

    private func runs(on day: Date, calendar: Calendar) -> Bool {
        if days.isEmpty { return onceOn.map { calendar.isDate($0, inSameDayAs: day) } ?? false }
        return days.contains(calendar.component(.weekday, from: day))
    }

    private func lastMoment(_ time: TimeOfDay, from: Date, to: Date, calendar: Calendar, isStart: Bool) -> Date? {
        let first = max(calendar.startOfDay(for: from), calendar.startOfDay(for: to.addingTimeInterval(-7 * 86_400)))
        var day = calendar.startOfDay(for: to)
        while day >= first {
            // A stop belongs to the day it runs on; a stop earlier in the day than the start ends the previous day's run.
            let dayOfRun = (!isStart && startAt.map { (time.hour, time.minute) < ($0.hour, $0.minute) } == true)
                ? calendar.date(byAdding: .day, value: -1, to: day)! : day
            if runs(on: dayOfRun, calendar: calendar) || (!isStart && startAt == nil),
               let moment = calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: day),
               moment > from, moment <= to {
                return moment
            }
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return nil
    }
}
