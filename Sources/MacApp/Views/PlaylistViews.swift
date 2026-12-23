import AppKit
import DownloadEngine
import SwiftUI
import UserNotifications

// MARK: - Choosing a playlist's videos

/// The video sheet's playlist mode: lists the playlist's videos (yt-dlp), then adds them as one entry.
struct PlaylistPicker: View {
    @Environment(AppState.self) private var app
    let request: MediaRequest
    /// Back to the single video, when the sheet was opened on one.
    var onBack: (() -> Void)?
    let onDone: () -> Void

    private enum Load {
        case loading
        case failed(String)
        case ready(PlaylistListing)
    }

    /// Qualities that make sense for every video of a playlist (each video gets the nearest it has).
    private static let qualities: [MediaChoice] = [
        .best,
        MediaChoice(trackIDs: [], height: 2160, audioOnly: false, label: String(localized: "Up to 2160p (4K)")),
        MediaChoice(trackIDs: [], height: 1440, audioOnly: false, label: String(localized: "Up to 1440p")),
        MediaChoice(trackIDs: [], height: 1080, audioOnly: false, label: String(localized: "Up to 1080p")),
        MediaChoice(trackIDs: [], height: 720, audioOnly: false, label: String(localized: "Up to 720p")),
        MediaChoice(trackIDs: [], height: 480, audioOnly: false, label: String(localized: "Up to 480p")),
        MediaChoice(trackIDs: [], height: 360, audioOnly: false, label: String(localized: "Up to 360p")),
        MediaChoice(trackIDs: [], height: nil, audioOnly: true, label: String(localized: "Audio only")),
    ]

    @Local private var load: Load = .loading
    @Local private var attempt = 0
    @Local private var chosen: Set<String> = []
    @Local private var quality = 0
    @Local private var simultaneous = DownloadGroup.defaultSimultaneous
    @Local private var ownFolder = true
    @Local private var numbered = true
    @Local private var startNow = true
    @Local private var folder: URL?

    /// The address to list: a video's page inside a YouTube playlist lists the playlist itself.
    private var listAddress: URL {
        PlaylistLink.isPlaylistPage(request.address) ? request.address : (PlaylistLink.playlistPage(request.address) ?? request.address)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Download Playlist").font(.headline)
                Text(listAddress.absoluteString).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            content
            Divider()
            HStack {
                if let onBack { Button("Just This Video") { onBack() } }
                if case .ready = load { Toggle("Start now", isOn: $startNow) }
                Spacer()
                Button("Cancel", role: .cancel) { onDone() }.keyboardShortcut(.cancelAction)
                Button("Download \(chosen.count) Videos") { download() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 620)
        .frame(minHeight: 600)
        .onAppear { simultaneous = app.playlistSimultaneous }
        .task(id: attempt) { await read() }
    }

    @ViewBuilder private var content: some View {
        switch load {
        case .loading:
            VStack(spacing: 10) {
                Spacer()
                ProgressView()
                Text("Reading the playlist…").foregroundStyle(.secondary)
                Text("Long playlists can take a minute.").font(.caption).foregroundStyle(.tertiary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 10) {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                Button("Try Again") { attempt += 1 }
                Spacer()
            }
        case .ready(let listing):
            ready(listing)
        }
    }

    private func ready(_ listing: PlaylistListing) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title(listing)).font(.title3.bold()).lineLimit(2)
            HStack {
                Text(([String(localized: "\(listing.entries.count) videos")]
                      + (listing.unavailable > 0 ? [String(localized: "\(listing.unavailable) private or removed, left out")] : []))
                    .joined(separator: " · "))
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Select All") { chosen = Set(listing.entries.map(\.id)) }.buttonStyle(.link)
                Button("Select None") { chosen = [] }.buttonStyle(.link)
            }
            List(listing.entries) { entry in
                Toggle(isOn: Binding(get: { chosen.contains(entry.id) },
                                     set: { if $0 { chosen.insert(entry.id) } else { chosen.remove(entry.id) } })) {
                    HStack {
                        Text("\(entry.index)").monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 26, alignment: .trailing)
                        Text(entry.title ?? entry.url.absoluteString).lineLimit(1).truncationMode(.tail)
                        Spacer()
                        if let duration = entry.duration {
                            Text(Format.duration(duration)).monospacedDigit().font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(minHeight: 240)
            Form {
                Picker("Quality", selection: $quality) {
                    ForEach(Self.qualities.indices, id: \.self) { Text(Self.qualities[$0].label).tag($0) }
                }
                Stepper(value: $simultaneous, in: DownloadGroup.simultaneousRange) {
                    Text("Download \(simultaneous) at a time")
                }
                LabeledContent("Save in") {
                    HStack {
                        Text(destination(listing).path).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                        Button("Choose…") { chooseFolder() }
                    }
                }
                Toggle("In a folder named after the playlist", isOn: $ownFolder)
                Toggle("Number the files in playlist order (01 - …)", isOn: $numbered)
            }
            .formStyle(.columns)
        }
    }

    private func title(_ listing: PlaylistListing) -> String {
        listing.title ?? request.title ?? String(localized: "Playlist")
    }

    private func baseFolder() -> URL {
        folder ?? request.folder ?? app.center.folder(for: app.center.categories.first { $0.id == "video" })
    }

    private func destination(_ listing: PlaylistListing) -> URL {
        let base = baseFolder()
        guard ownFolder, let name = FileNaming.sanitize(title(listing)) else { return base }
        return base.appendingPathComponent(name, isDirectory: true)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = baseFolder()
        if panel.runModal() == .OK { folder = panel.url }
    }

    private func read() async {
        load = .loading
        do {
            let listing = try await MediaResolver(tools: app.center.mediaTools, session: app.center.network.session()).playlist(listAddress, headers: request.headers)
            chosen = Set(listing.entries.map(\.id))
            load = .ready(listing)
        } catch {
            load = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private func download() {
        guard case .ready(let listing) = load else { return }
        var choice = Self.qualities[quality]
        if !choice.audioOnly, !app.subtitleList.isEmpty { choice.subtitleLanguages = app.subtitleList }
        let entries = listing.entries.filter { chosen.contains($0.id) }
        app.playlistSimultaneous = simultaneous
        let id = app.center.addPlaylist(title: title(listing), address: listAddress, entries: entries, choice: choice,
                                        folder: destination(listing), maxSimultaneous: simultaneous, numbered: numbered,
                                        referrer: request.referrer, headers: request.headers, start: startNow)
        onDone()
        app.open(.playlist(id))
    }
}

// MARK: - A playlist's window

/// Opened by double-clicking a playlist in the list: every video with its status, and how many run at once.
struct PlaylistWindow: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let groupID: UUID?
    @Local private var selection: Set<UUID> = []

    var body: some View {
        Group {
            if let groupID, let group = app.center.group(groupID) {
                content(group)
            } else {
                Color.clear.frame(width: 1, height: 1).onAppear { dismiss() }
            }
        }
    }

    private func content(_ group: DownloadGroup) -> some View {
        let summary = app.center.summary(ofGroup: group.id)
        let videos = app.center.items(inGroup: group.id)
        let speed = videos.reduce(0.0) { $0 + (app.center.speeds[$1.id] ?? 0) }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "list.and.film").font(.system(size: 30)).foregroundStyle(.tint).frame(width: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.title).font(.headline).lineLimit(2)
                    Text(summaryLine(summary, speed: speed)).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    ProgressView(value: summary.progress).frame(maxWidth: 360)
                }
                Spacer()
            }
            HStack(spacing: 10) {
                Stepper(value: Binding(get: { group.maxSimultaneous }, set: { app.center.setMaxSimultaneous($0, groupID: group.id) }),
                        in: DownloadGroup.simultaneousRange) {
                    Text("Download \(group.maxSimultaneous) at a time")
                }
                .fixedSize()
                Spacer()
                if summary.paused + summary.failed > 0 {
                    Button("Resume All") { app.center.resume(videos.map(\.id)) }
                }
                if summary.downloading + summary.queued > 0 {
                    Button("Pause All") { app.center.pause(videos.map(\.id)) }
                }
                Button("Show in Finder") { NSWorkspace.shared.open(existingFolder(group)) }
            }
            Table(videos, selection: $selection) {
                TableColumn("Name") { item in
                    Text(item.displayName).lineLimit(1).truncationMode(.middle).help(item.displayName)
                }
                .width(min: 200, ideal: 330)
                TableColumn("Size") { item in Text(Format.size(item)).monospacedDigit().foregroundStyle(.secondary) }
                    .width(min: 70, ideal: 110)
                TableColumn("Progress") { item in ProgressCell(item: item) }
                    .width(min: 100, ideal: 130)
                TableColumn("Status") { item in StatusText(item: item) }
                    .width(min: 70, ideal: 140)
                TableColumn("Speed") { item in
                    Text(item.status == .downloading ? Format.speed(app.center.speeds[item.id] ?? 0) : "").monospacedDigit()
                }
                .width(min: 60, ideal: 80)
            }
            .contextMenu(forSelectionType: UUID.self) { ids in
                PlaylistVideoMenu(ids: ids)
            } primaryAction: { ids in
                for item in videos where ids.contains(item.id) {
                    if item.status == .completed { app.openFile(item) } else { app.center.resume([item.id]) }
                }
            }
            HStack {
                Text("\(group.qualityLabel ?? String(localized: "Best quality")) · saved in \(group.folder.path)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                Spacer()
                Button("Remove Playlist…") { app.confirmRemove([group.id]) }
            }
        }
        .padding(16)
        .frame(minWidth: 760, idealWidth: 860, minHeight: 420, idealHeight: 560)
        .navigationTitle(group.title)
    }

    private func summaryLine(_ s: GroupSummary, speed: Double) -> String {
        var parts = [String(localized: "\(s.completed) of \(s.total) finished")]
        if s.downloading > 0 { parts.append(String(localized: "\(s.downloading) downloading")) }
        if s.queued > 0 { parts.append(String(localized: "\(s.queued) waiting")) }
        if s.paused > 0 { parts.append(String(localized: "\(s.paused) paused")) }
        if s.failed > 0 { parts.append(String(localized: "\(s.failed) failed")) }
        if s.receivedBytes > 0 { parts.append(s.totalBytes.map { String(localized: "\(Format.bytes(s.receivedBytes)) of \(Format.bytes($0))") } ?? Format.bytes(s.receivedBytes)) }
        if speed > 0 { parts.append(Format.speed(speed)) }
        return parts.joined(separator: " · ")
    }

    /// The playlist's folder, or the nearest folder above it that exists yet.
    private func existingFolder(_ group: DownloadGroup) -> URL {
        var url = group.folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        return url
    }
}

/// Right-click on videos in a playlist's window.
private struct PlaylistVideoMenu: View {
    @Environment(AppState.self) private var app
    let ids: Set<UUID>

    var body: some View {
        let items = app.center.items.filter { ids.contains($0.id) }
        if items.count == 1, let item = items.first, item.status == .completed {
            Button("Open") { app.openFile(item) }
        }
        Button("Show in Finder") { app.reveal(items) }
        Button("Copy Address") { app.copyAddresses(items) }
        Divider()
        if items.contains(where: { $0.status == .paused || $0.status == .failed }) {
            Button("Resume") { app.center.resume(ids) }
        }
        if items.contains(where: { $0.status.isActive }) {
            Button("Pause") { app.center.pause(ids) }
        }
        if items.count == 1, let item = items.first, item.status != .downloading {
            Button("Download Again from the Start") { app.center.restart(item.id) }
        }
        Divider()
        Button("Remove…") { app.confirmRemove(ids) }
    }
}

/// Right-click on a playlist in the main list.
struct PlaylistRowMenu: View {
    @Environment(AppState.self) private var app
    let group: DownloadGroup

    var body: some View {
        let videos = app.center.items(inGroup: group.id)
        if let project = group.grabber?.projectID, app.grabberProjects.contains(where: { $0.id == project }) {
            Button("Open Grabber Project") { app.openGrabberProject(project) }
        }
        Button(group.grabber == nil ? String(localized: "Show Videos") : String(localized: "Show Files")) { app.open(.playlist(group.id)) }
        Button("Show in Finder") {
            if group.grabber != nil { NSWorkspace.shared.activateFileViewerSelecting([group.folder]) } else { app.reveal(videos.filter { $0.status == .completed }) }
        }
        .disabled(!videos.contains { $0.status == .completed })
        Button(group.grabber == nil ? String(localized: "Copy Playlist Address") : String(localized: "Copy Start Address")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(group.address.absoluteString, forType: .string)
        }
        Divider()
        if videos.contains(where: { $0.status == .paused || $0.status == .failed }) {
            Button("Resume") { app.center.resume(videos.map(\.id)) }
        }
        if videos.contains(where: { $0.status.isActive }) {
            Button("Pause") { app.center.pause(videos.map(\.id)) }
        }
        Divider()
        Button("Remove…") { app.confirmRemove([group.id]) }
    }
}

/// A playlist's progress in the main list: finished videos out of all, e.g. "3/12".
struct PlaylistProgressCell: View {
    let summary: GroupSummary

    var body: some View {
        HStack(spacing: 6) {
            ProgressView(value: summary.progress).progressViewStyle(.linear)
                .tint(summary.status == .failed ? .red : (summary.status == .paused ? .secondary : .accentColor))
            Text("\(summary.completed)/\(summary.total)").monospacedDigit().font(.caption)
                .frame(minWidth: 34, alignment: .trailing)
        }
    }
}

struct PlaylistStatusText: View {
    let summary: GroupSummary

    var body: some View {
        switch summary.status {
        case .downloading: Text("Downloading \(summary.downloading)").lineLimit(1)
        case .queued: Text("Waiting").foregroundStyle(.secondary)
        case .paused: Text("Paused").foregroundStyle(.secondary)
        case .failed: Text("\(summary.failed) failed").foregroundStyle(.red)
        case .completed: Text(summary.failed > 0 ? String(localized: "\(summary.failed) failed") : String(localized: "Finished"))
            .foregroundStyle(summary.failed > 0 ? .red : .secondary)
        }
    }
}

// MARK: - When a playlist finishes

extension AppState {
    /// A video of a playlist ended. The playlist tells once, when all its videos are done (not once per video).
    func playlistVideoFinished(_ item: DownloadItem, groupID: UUID) {
        if item.status == .completed { runVirusCheck(item) }
        let summary = center.summary(ofGroup: groupID)
        guard summary.isDone, let group = center.group(groupID) else { return }
        play(summary.failed > 0 ? .failed : .finished)
        guard notifyWhenDone else { return }
        let quiet = sound(for: summary.failed > 0 ? .failed : .finished) != nil
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = summary.failed > 0 ? String(localized: "Playlist finished with errors") : String(localized: "Playlist downloaded")
            content.body = String(localized: "\(group.title): \(summary.completed) of \(summary.total) videos")
                + (summary.failed > 0 ? String(localized: ", \(summary.failed) failed") : "")
            content.sound = quiet ? nil : .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: group.id.uuidString, content: content, trigger: nil))
        }
    }
}
