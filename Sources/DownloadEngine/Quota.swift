import Foundation

/// "Download no more than `maxBytes` in any `hours` hours."
public struct DownloadQuota: Codable, Equatable, Sendable {
    public var maxBytes: Int64
    public var hours: Double

    public init(maxBytes: Int64, hours: Double) {
        self.maxBytes = maxBytes
        self.hours = hours
    }

    public var window: TimeInterval { hours * 3600 }
}

/// Counts downloaded bytes per minute, so the amount in any recent period can be added up.
public struct QuotaMeter: Codable, Equatable, Sendable {
    public struct Bucket: Codable, Equatable, Sendable {
        public var minute: Date
        public var bytes: Int64
    }

    public private(set) var buckets: [Bucket] = []

    public init(buckets: [Bucket] = []) { self.buckets = buckets }

    public mutating func add(_ bytes: Int64, at now: Date) {
        guard bytes > 0 else { return }
        let minute = Date(timeIntervalSinceReferenceDate: (now.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
        if let last = buckets.last, last.minute == minute {
            buckets[buckets.count - 1].bytes += bytes
        } else {
            buckets.append(Bucket(minute: minute, bytes: bytes))
        }
    }

    /// Bytes downloaded in the `window` seconds before `now`.
    public func used(within window: TimeInterval, at now: Date) -> Int64 {
        buckets.reduce(0) { $0 + (now.timeIntervalSince($1.minute) < window ? $1.bytes : 0) }
    }

    /// When the amount used falls below `quota.maxBytes` again, as older minutes leave the period.
    public func freesUp(_ quota: DownloadQuota, at now: Date) -> Date {
        var used = used(within: quota.window, at: now)
        for bucket in buckets where now.timeIntervalSince(bucket.minute) < quota.window {
            used -= bucket.bytes
            if used < quota.maxBytes { return bucket.minute.addingTimeInterval(quota.window + 60) }
        }
        return now
    }

    /// Drops minutes older than `keep` seconds.
    public mutating func prune(keeping keep: TimeInterval, at now: Date) {
        buckets.removeAll { now.timeIntervalSince($0.minute) >= keep }
    }
}

/// What the download allowance is doing, for the app to show.
public enum QuotaState: Equatable, Sendable {
    /// Under the limit (or no limit).
    case open
    /// The limit was reached and the app should ask whether to stop; running downloads go on, no new ones start.
    case asking
    /// Downloads wait until this time.
    case holding(until: Date)
    /// The user chose to keep downloading past the limit until this time.
    case overridden(until: Date)
}
