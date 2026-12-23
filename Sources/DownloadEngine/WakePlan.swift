import Foundation

/// Waking the Mac for scheduled queue starts. macOS lets only an administrator schedule wakes, so the app asks
/// `pmset` (with the user's password) to wake the Mac shortly before each start in the coming weeks, tagging every
/// wake with the app's own identifier so it only ever lists, replaces or cancels its own.
public enum WakePlan {
    /// How far ahead one password covers.
    public static let horizon: TimeInterval = 30 * 86_400
    /// Woken this long before a start, so the Mac is up (and the app has caught up) when the queue starts.
    public static let lead: TimeInterval = 2 * 60

    /// Wake times for these schedules' starts within the horizon, oldest first, once each.
    public static func wakeTimes(for schedules: [QueueSchedule], from now: Date, horizon: TimeInterval = horizon,
                                 calendar: Calendar = .current) -> [Date] {
        var times = Set<Date>()
        let end = now.addingTimeInterval(horizon)
        for schedule in schedules where schedule.wakeMac == true && schedule.startAt != nil {
            var after = now.addingTimeInterval(lead + 30)
            while let start = schedule.nextStart(after: after, calendar: calendar), start <= end {
                times.insert(start.addingTimeInterval(-lead))
                after = start
            }
        }
        return times.sorted()
    }

    /// `pmset` writes and reads dates like this, in local time.
    static func formatter(year: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "MM/dd/\(year) HH:mm:ss"
        return f
    }

    /// The wakes `owner` scheduled, from the output of `pmset -g sched`
    /// (lines like ` [3]  wake at 12/20/2026 01:58:00 by 'owner'`).
    public static func scheduled(in output: String, owner: String) -> [Date] {
        let f = formatter(year: "yyyy")
        let suffix = " by '\(owner)'"
        return output.split(whereSeparator: \.isNewline).compactMap { line -> Date? in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasSuffix(suffix), let at = line.range(of: "wake at ") else { return nil }
            // "wake at …" only (not "wakepoweron at …", which isn't ours anyway).
            guard line[..<at.lowerBound].hasSuffix("]  ") || line[..<at.lowerBound].hasSuffix("] ") else { return nil }
            let date = line[at.upperBound..<line.index(line.endIndex, offsetBy: -suffix.count)]
            return f.date(from: String(date))
        }.sorted()
    }

    /// The shell commands (run with an administrator's password) that turn `current` into `wanted`.
    /// Empty when nothing changes. Only dates and the owner go in, and the owner is quoted.
    public static func commands(wanted: [Date], current: [Date], owner: String) -> String {
        let f = formatter(year: "yy")
        let quotedOwner = "'" + owner.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let key = { (d: Date) in f.string(from: d) }
        let want = Set(wanted.map(key)), have = Set(current.map(key))
        let cancel = have.subtracting(want).sorted().map { "/usr/bin/pmset schedule cancel wake \"\($0)\" \(quotedOwner)" }
        let add = want.subtracting(have).sorted().map { "/usr/bin/pmset schedule wake \"\($0)\" \(quotedOwner)" }
        return (cancel + add).joined(separator: "; ")
    }
}
