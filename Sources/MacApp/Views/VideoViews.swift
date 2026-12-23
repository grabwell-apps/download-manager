import DownloadEngine
import SwiftUI

/// The quality picker: reads the source (with yt-dlp for pages) and lists what can be downloaded.
struct MediaSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let request: MediaRequest

    private enum Load {
        case loading
        case failed(String, needsTools: Bool)
        case ready(MediaCatalog)
    }

    @Local private var load: Load = .loading
    @Local private var selected: String?
    @Local private var fileName = ""
    @Local private var startNow = true
    @Local private var attempt = 0
    @Local private var subtitles: Set<String> = []
    /// Showing the whole playlist instead of one video.
    @Local private var playlistMode = false
    @Local private var modeChosen = false

    var body: some View {
        Group {
            if playlistMode {
                PlaylistPicker(request: request,
                               onBack: PlaylistLink.isPlaylistPage(request.address) ? nil : { playlistMode = false },
                               onDone: { dismiss() })
            } else {
                videoBody
            }
        }
        .onAppear {
            // A playlist's own page opens on the playlist; a video inside one opens on the video, with the choice.
            guard !modeChosen else { return }
            modeChosen = true
            if PlaylistLink.isPlaylistPage(request.address) { playlistMode = true }
        }
    }

    private var videoBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Download Video").font(.headline)
                Text(request.address.absoluteString).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            content
            Divider()
            HStack {
                if case .ready = load { Toggle("Start now", isOn: $startNow) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Download") { download() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen == nil)
            }
        }
        .padding(20)
        .frame(width: 560, height: 440)
        .task(id: attempt) { await read() }
    }

    @ViewBuilder private var content: some View {
        switch load {
        case .loading:
            VStack(spacing: 10) {
                Spacer()
                ProgressView()
                Text(request.source == .extractor ? String(localized: "Finding the video on the page…") : String(localized: "Reading the stream…"))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        case .failed(let message, let needsTools):
            VStack(alignment: .leading, spacing: 10) {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                if needsTools {
                    Text("""
                    Videos on YouTube and many other sites are found with yt-dlp, a free open-source tool, \
                    which uses the Deno JavaScript runtime. \(AppInfo.name) can install both from their \
                    official GitHub releases (about 120 MB), check them against their published checksums, \
                    and keep them up to date.
                    """)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(app.videoTools.busy ? String(localized: "Installing…") : String(localized: "Install yt-dlp and Deno")) {
                            app.videoTools.installOrUpdate { ok in if ok { attempt += 1 } }
                        }
                        .disabled(app.videoTools.busy)
                        if app.videoTools.busy { ProgressView().controlSize(.small) }
                    }
                    if let message = app.videoTools.message { Text(message).font(.caption).foregroundStyle(.secondary) }
                } else {
                    Button("Try Again") { attempt += 1 }
                }
                Spacer()
            }
        case .ready(let catalog):
            VStack(alignment: .leading, spacing: 8) {
                Text(catalog.title ?? request.title ?? String(localized: "Video")).font(.title3.bold()).lineLimit(2)
                if PlaylistLink.hasPlaylist(request.address) {
                    HStack {
                        Image(systemName: "list.and.film").foregroundStyle(.tint)
                        Text("This video is part of a playlist.")
                        Button("Download the Whole Playlist…") { playlistMode = true }
                    }
                    .font(.callout)
                }
                List(catalog.options, selection: $selected) { option in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.label)
                            Text(option.detail).font(.caption).foregroundStyle(option.isUsable ? .secondary : Color.orange)
                        }
                        Spacer()
                        if let size = option.estimatedBytes {
                            Text("about \(Format.bytes(size))").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    .opacity(option.isUsable ? 1 : 0.6)
                    .tag(option.id)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                TextField("File name", text: $fileName, prompt: Text(catalog.title ?? request.title ?? String(localized: "Use the video's title")))
                    .textFieldStyle(.roundedBorder)
                if !subtitleChoices(catalog).isEmpty {
                    HStack {
                        Text("Subtitles:")
                        Menu(subtitles.isEmpty ? String(localized: "None") : subtitles.sorted().joined(separator: ", ")) {
                            ForEach(subtitleChoices(catalog), id: \.self) { subtitle in
                                Toggle(subtitleTitle(subtitle), isOn: Binding(
                                    get: { subtitles.contains(subtitle.language) },
                                    set: { if $0 { subtitles.insert(subtitle.language) } else { subtitles.remove(subtitle.language) } }))
                            }
                        }
                        .fixedSize()
                        Text("saved next to the video").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// Written subtitles in every language, automatic captions only in the languages you use (sites offer a hundred).
    private func subtitleChoices(_ catalog: MediaCatalog) -> [MediaSubtitle] {
        let mine = Set((Locale.preferredLanguages + app.subtitleList).map { String($0.lowercased().prefix(2)) })
        let written = catalog.subtitles.filter { !$0.automatic }
        let automatic = catalog.subtitles.filter { sub in
            sub.automatic && mine.contains(String(sub.language.lowercased().prefix(2))) && !written.contains { $0.language == sub.language }
        }
        return written + automatic
    }

    private func subtitleTitle(_ subtitle: MediaSubtitle) -> String {
        let name = subtitle.name ?? Locale.current.localizedString(forIdentifier: subtitle.language) ?? subtitle.language
        return subtitle.automatic && !name.lowercased().contains("auto") ? String(localized: "\(name) (automatic)") : name
    }

    private var catalog: MediaCatalog? {
        if case .ready(let c) = load { return c }
        return nil
    }

    private var chosen: MediaOption? {
        guard let catalog, let selected else { return nil }
        return catalog.options.first { $0.id == selected && $0.isUsable }
    }

    private func read() async {
        guard !PlaylistLink.isPlaylistPage(request.address) else { return }
        load = .loading
        do {
            let catalog = try await MediaResolver(tools: app.center.mediaTools, session: app.center.network.session()).catalog(request.source, request.address, headers: request.headers)
            guard !catalog.options.isEmpty else { throw MediaError.noFormats }
            selected = (catalog.options.first(where: \.isUsable) ?? catalog.options.first)?.id
            subtitles = Set(catalog.subtitles(for: app.subtitleList).map(\.language))
            load = .ready(catalog)
        } catch MediaError.playlist {
            // The page turned out to list several videos (any site yt-dlp knows).
            playlistMode = true
        } catch {
            let needsTools = (error as? MediaError) == .toolsMissing
            load = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, needsTools: needsTools)
        }
    }

    private func download() {
        guard let option = chosen, let catalog else { return }
        var name = fileName.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty, (name as NSString).pathExtension.lowercased() != option.outputExtension {
            name += "." + option.outputExtension
        }
        var choice = option.choice
        if !subtitles.isEmpty, !option.audioOnly { choice.subtitleLanguages = subtitles.sorted() }
        let plan = MediaPlan(source: request.source, address: request.address, choice: choice,
                             title: catalog.title ?? request.title)
        app.center.addMedia(plan, fileName: name, folder: request.folder, referrer: request.referrer,
                            headers: request.headers, start: startNow)
        dismiss()
    }
}

/// Settings › Video.
struct VideoSettings: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        let tools = app.videoTools
        Form {
            Section {
                Picker("When a browser sends a video", selection: $app.videoQuality) {
                    ForEach(VideoQuality.allCases) { Text($0.title).tag($0) }
                }
                TextField("Save subtitles in", text: $app.subtitleLanguages, prompt: Text("No subtitles"))
                Text("Language codes, e.g. “en, de”. When a site has subtitles in these languages they are saved next to the video (Video.en.vtt), which players such as QuickTime and IINA pick up. Written subtitles are preferred to automatic captions.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Playlists") {
                Stepper(value: $app.playlistSimultaneous, in: DownloadGroup.simultaneousRange) {
                    Text("Download \(app.playlistSimultaneous) videos of a playlist at a time")
                }
                Text("A playlist (a series, a course, a channel's uploads) is one entry in the list; double-click it to see its videos. Each playlist can change this number in its own window. Playlists don't count towards the queues' limits.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("yt-dlp") {
                    Text(tools.ytDLPVersion.map { $0 + (tools.usesBundled ? String(localized: " (came with the app)") : String(localized: " (updated)")) } ?? String(localized: "not installed"))
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Deno") {
                    Text(tools.denoVersion ?? String(localized: "not installed")).foregroundStyle(.secondary)
                }
                LabeledContent("ffmpeg") {
                    Text(tools.ffmpegPath ?? String(localized: "not found")).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.head)
                }
                HStack {
                    Button(tools.isInstalled ? String(localized: "Check for Updates") : String(localized: "Install yt-dlp and Deno")) { tools.installOrUpdate() }
                        .disabled(tools.busy)
                    if tools.hasUpdates {
                        Button(tools.hasBundled ? String(localized: "Go Back to the App's Versions") : String(localized: "Remove")) { tools.remove() }.disabled(tools.busy)
                    }
                    if tools.busy { ProgressView().controlSize(.small) }
                    Spacer()
                    if let checked = tools.state.lastCheck {
                        Text("Checked \(checked, format: .relative(presentation: .named))").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let message = tools.message { Text(message).font(.caption).foregroundStyle(.secondary) }
                Toggle("Keep them up to date automatically", isOn: Binding(get: { tools.state.autoUpdate }, set: { tools.setAutoUpdate($0) }))
                Picker("Updates", selection: Binding(get: { tools.state.channel }, set: { tools.setChannel($0) })) {
                    Text("Stable releases").tag(MediaTools.Channel.stable)
                    Text("Nightly builds (fastest fixes)").tag(MediaTools.Channel.nightly)
                }
                .disabled(tools.busy)
            } header: {
                Text("Video sites")
            } footer: {
                Text("""
                Finding videos on YouTube and other sites uses yt-dlp (open source), with Deno to run the site's \
                player code. Sites change often; yt-dlp usually fixes them within days. Updates are checked daily \
                and as soon as a video can't be found. HLS and DASH streams need no tools. WebM/VP9 qualities and TS \
                streams are joined with the small ffmpeg built into the app (LGPL). Protected (DRM) and live \
                videos are not downloaded. Only download videos you have the right to.
                """)
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
