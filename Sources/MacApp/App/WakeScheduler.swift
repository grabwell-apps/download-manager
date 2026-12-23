import AppKit
import DownloadEngine
import Foundation

/// Asks macOS to wake the Mac before scheduled queue starts (`WakePlan`), and keeps it awake while downloading.
@MainActor
enum WakeScheduler {
    static var owner: String { Branding.bundleID }

    /// The wakes this app has scheduled, read from `pmset -g sched` (no password needed).
    static func current() -> [Date] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "sched"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return WakePlan.scheduled(in: String(decoding: data, as: UTF8.self), owner: owner)
    }

    static func wanted(_ center: DownloadCenter, now: Date = Date()) -> [Date] {
        WakePlan.wakeTimes(for: center.queues.compactMap(\.schedule), from: now)
    }

    enum Status: Equatable {
        /// No queue wants the Mac woken, and no wakes of ours are left.
        case off
        /// Every wanted wake is set, the last on this date.
        case covered(until: Date)
        /// Some are missing or out of date (a schedule changed, or the weeks covered have passed).
        case needsUpdate
        /// Wakes of ours that no queue wants any more.
        case leftover
    }

    static func status(_ center: DownloadCenter, now: Date = Date()) -> Status {
        let want = wanted(center, now: now)
        let have = current().filter { $0 > now }
        if want.isEmpty { return have.isEmpty ? .off : .leftover }
        guard let last = have.last else { return .needsUpdate }
        let missing = want.filter { $0 <= last && !have.contains($0) }
        let extra = have.filter { !want.contains($0) }
        if !missing.isEmpty || !extra.isEmpty { return .needsUpdate }
        // Less than a week covered while later starts are wanted: time to renew.
        if last.timeIntervalSince(now) < 7 * 86_400, want.contains(where: { $0 > last }) { return .needsUpdate }
        return .covered(until: last)
    }

    /// Brings the Mac's wake schedule in line with the queues. Asks for an administrator's password (macOS shows the
    /// prompt); does nothing when it already matches. Throws `CocoaError.userCancelled` when the user cancels.
    static func update(_ center: DownloadCenter) throws {
        try apply(WakePlan.commands(wanted: wanted(center), current: current(), owner: owner))
    }

    /// Cancels every wake this app has set (asks for an administrator's password if there are any).
    static func cancelAll() throws {
        try apply(WakePlan.commands(wanted: [], current: current(), owner: owner))
    }

    private static func apply(_ script: String) throws {
        guard !script.isEmpty else { return }
        let escaped = script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var error: NSDictionary?
        NSApp.activate(ignoringOtherApps: true)
        let prompt = String(localized: "\(AppInfo.name) wants to wake your Mac for its scheduled downloads.")
        let escapedPrompt = prompt.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges "
                      + "with prompt \"\(escapedPrompt)\"")?.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? Int) == -128 { throw CocoaError(.userCancelled) }
            throw CommandInstaller.InstallError(error[NSAppleScript.errorMessage] as? String ?? String(localized: "The wake times couldn't be set."))
        }
    }
}

/// Keeps the Mac from going to sleep on its own while downloads run, and from a scheduled wake until the queue
/// starts. The display can still sleep; closing the lid or choosing Sleep still sleeps.
@MainActor
final class SleepGuard {
    private var activity: NSObjectProtocol?
    private var timer: Timer?

    func start(_ shouldHold: @escaping () -> Bool) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.set(shouldHold()) }
        }
        set(shouldHold())
    }

    private func set(_ hold: Bool) {
        if hold, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                                                             reason: "Downloading")
        } else if !hold, let current = activity {
            ProcessInfo.processInfo.endActivity(current)
            activity = nil
        }
    }
}
