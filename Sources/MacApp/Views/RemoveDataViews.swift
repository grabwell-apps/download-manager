import DownloadEngine
import SwiftUI

/// Settings › General › Removing the app: the way to remove everything the app keeps (`AppDataRemoval`).
struct RemoveAppDataSection: View {
    @Local private var confirming = false

    var body: some View {
        Section("Removing \(AppInfo.name)") {
            Text("To remove \(AppInfo.name), quit it and drag it to the Trash. That leaves your download list, settings and logins on this Mac; Remove All App Data deletes them too.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Remove All App Data…") { confirming = true }
            }
        }
        .sheet(isPresented: $confirming) { RemoveAppDataSheet() }
    }
}

/// What will go, the original's warning, then the removal; the app quits when it is done.
struct RemoveAppDataSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Local private var summary: AppDataRemoval.Summary?
    @Local private var trashApp = false
    @Local private var removing = false
    @Local private var problems: [String]?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let problems {
                Text("Some things couldn't be removed").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(problems, id: \.self) { Text("• " + $0).fixedSize(horizontal: false, vertical: true) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
                Text("Everything else was removed. \(AppInfo.name) quits now.").foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Quit") { AppDataRemoval.quitWithoutSaving() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Text("Remove all of \(AppInfo.name)'s data?").font(.headline)
                Text("Don't use this if you'll use \(AppInfo.name) again: it would start with an empty list and its usual settings.")
                    .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                Text("This deletes:")
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(lines, id: \.self) { Text("• " + $0).fixedSize(horizontal: false, vertical: true) }
                }
                Text("Finished files stay where they are. Remove the extension from each browser yourself.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let summary, summary.commandLink != nil || summary.wakeTimes > 0 {
                    Text("Removing the command-line link or the wake times may ask for an administrator's password.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Toggle("Also move \(AppInfo.name) itself to the Trash", isOn: $trashApp)
                HStack {
                    if removing { ProgressView().controlSize(.small); Text("Removing…").foregroundStyle(.secondary) }
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(removing)
                    Button("Remove and Quit", role: .destructive) { remove() }.disabled(removing || summary == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { if summary == nil { summary = AppDataRemoval.summary(app) } }
    }

    /// The list of what goes, for this Mac.
    private var lines: [String] {
        guard let s = summary else { return [] }
        var out = [String(localized: "The download list, queues, categories and site grabber projects"),
                   String(localized: "Settings, and the tools it downloaded for videos")]
        if !s.unfinishedParts.files.isEmpty {
            let size = ByteCountFormatter.string(fromByteCount: s.unfinishedParts.bytes, countStyle: .file)
            out.append(String(localized: "The parts of unfinished downloads (\(size))"))
        }
        if s.keychainItems > 0 { out.append(String(localized: "Logins, passwords and download cookies saved in your Keychain")) }
        if !s.connectedBrowsers.isEmpty {
            out.append(String(localized: "The browser helper in \(s.connectedBrowsers.formatted(.list(type: .and)))"))
        }
        if let link = s.commandLink { out.append(String(localized: "The command-line link (\(link))")) }
        if s.wakeTimes > 0 { out.append(String(localized: "The wake times it set")) }
        if s.opensAtLogin { out.append(String(localized: "Opening at login")) }
        return out
    }

    private func remove() {
        removing = true
        Task {
            let found = await AppDataRemoval.run(app, moveAppToTrash: trashApp)
            if found.isEmpty { AppDataRemoval.quitWithoutSaving() }
            problems = found
            removing = false
        }
    }
}
