import AppKit
import DownloadEngine
import SwiftUI
import UserNotifications

// The download allowance: "no more than N MB in any N hours".

extension AppState {
    func applyQuota() {
        center.asksBeforeQuotaStop = quotaAsks
        center.quota = quotaEnabled ? DownloadQuota(maxBytes: Int64(max(1, quotaMB)) * 1_048_576, hours: Double(max(1, quotaHours))) : nil
    }

    func quotaReached(_ state: QuotaState) {
        switch state {
        case .asking:
            // Not from inside the engine's progress update.
            DispatchQueue.main.async { [weak self] in self?.askAboutQuota() }
        case .holding(let until):
            guard notifyWhenDone else { return }
            let body = String(localized: "Downloads start again at \(until.formatted(date: .omitted, time: .shortened)).")
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                guard granted else { return }
                let content = UNMutableNotificationContent()
                content.title = String(localized: "Download allowance used up")
                content.body = body
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "quota", content: content, trigger: nil))
            }
        default:
            break
        }
    }

    private func askAboutQuota() {
        guard center.quotaState == .asking else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "You've used your download allowance")
        alert.informativeText = String(localized: "\(Format.bytes(center.quotaUsed)) downloaded in the last \(quotaHours) hours (allowance: \(quotaMB) MB).") + " "
            + String(localized: "Stop downloading until it frees up, or keep going for this period?")
        alert.addButton(withTitle: String(localized: "Stop Downloads"))
        alert.addButton(withTitle: String(localized: "Keep Downloading"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            center.stopForQuota()
        } else {
            center.keepDownloadingPastQuota()
        }
    }

}

/// Settings › Connections › Download Allowance.
struct QuotaSettings: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        Section("Download Allowance") {
            Toggle("Download no more than an amount in a period", isOn: $app.quotaEnabled)
            Group {
                Stepper("At most \(app.quotaMB) MB", value: $app.quotaMB, in: 1...10_000_000, step: 100)
                Stepper("In any \(app.quotaHours) hours", value: $app.quotaHours, in: 1...168)
                Toggle("Ask before stopping downloads", isOn: $app.quotaAsks)
            }
            .disabled(!app.quotaEnabled)
            if app.quotaEnabled {
                Text("Used in the last \(app.quotaHours) hours: \(Format.bytes(app.center.quotaUsed)).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("For metered or capped connections. When the amount is reached, running downloads pause and start again on their own once older downloading falls out of the period.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Shown above the list while the allowance holds downloads back.
struct QuotaBanner: View {
    @Environment(AppState.self) private var app

    var body: some View {
        switch app.center.quotaState {
        case .holding(let until):
            HStack(spacing: 10) {
                Image(systemName: "hourglass").foregroundStyle(.orange)
                Text("Download allowance used up. Downloads start again at \(until.formatted(date: .omitted, time: .shortened)).")
                    .lineLimit(2)
                Spacer()
                Button("Keep Downloading") { app.center.keepDownloadingPastQuota() }
                    .help("Download past the allowance until this period is over.")
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.bar)
        default:
            EmptyView()
        }
    }
}
