import AppKit
import BrowserBridge
import DownloadEngine
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// Launch at login, sounds, the list's text size, the drop target and the command run on finished files.

/// Moments that can play a sound.
enum SoundEvent: String, CaseIterable, Identifiable {
    case finished, failed, queueStarted, queueFinished
    var id: String { rawValue }
    var title: String {
        switch self {
        case .finished: String(localized: "Download finished")
        case .failed: String(localized: "Download failed")
        case .queueStarted: String(localized: "Queue started")
        case .queueFinished: String(localized: "Queue finished")
        }
    }
}

/// The system's alert sounds (/System/Library/Sounds), by name.
enum SystemSounds {
    static let names: [String] = {
        let folder = URL(fileURLWithPath: "/System/Library/Sounds")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.map { $0.deletingPathExtension().lastPathComponent }.sorted()
    }()
}

enum ListTextSize: String, CaseIterable, Identifiable {
    case small, standard, large
    var id: String { rawValue }
    var title: String {
        switch self {
        case .small: String(localized: "Small")
        case .standard: String(localized: "Standard")
        case .large: String(localized: "Large")
        }
    }
    var font: Font {
        switch self {
        case .small: .callout
        case .standard: .body
        case .large: .title3
        }
    }
}

extension AppState {
    func sound(for event: SoundEvent) -> String? {
        sounds[event.rawValue].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A system sound's name, or the full path of a sound file the user chose.
    func play(_ event: SoundEvent) {
        guard let name = sound(for: event) else { return }
        if name.hasPrefix("/") {
            NSSound(contentsOf: URL(fileURLWithPath: name), byReference: true)?.play()
        } else {
            NSSound(named: NSSound.Name(name))?.play()
        }
    }

    /// Asks for a sound file (AIFF, WAV, MP3, M4A, CAF…) for one event.
    func chooseSoundFile(for event: SoundEvent) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.message = String(localized: "Choose a sound for “\(event.title)”")
        if let current = sound(for: event), current.hasPrefix("/") { panel.directoryURL = URL(fileURLWithPath: current).deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard NSSound(contentsOf: url, byReference: true) != nil else {
            let alert = NSAlert()
            alert.messageText = String(localized: "That file can't be played as a sound")
            alert.informativeText = url.lastPathComponent
            alert.runModal()
            return
        }
        sounds[event.rawValue] = url.path
        play(event)
    }

    /// Links dropped on the main window or the drop target: a start window each, or straight into the list when many.
    @discardableResult
    func acceptDropped(_ drops: [DroppedLinks]) -> Bool {
        var seen = Set<URL>()
        let links = drops.flatMap(\.urls).filter { seen.insert($0).inserted }
        if links.count > StartRequest.maxWindows {
            for url in links { center.add(url: url) }
        } else {
            for url in links { arrived(StartRequest(link: IncomingLink(url: url), fromBrowser: false)) }
        }
        return !links.isEmpty
    }

    /// Runs the chosen program (e.g. a virus scanner) on a finished file. Nothing goes through a shell.
    func runVirusCheck(_ item: DownloadItem) {
        let program = scanProgram.trimmingCharacters(in: .whitespaces)
        guard !program.isEmpty else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = ScanCommand.arguments(scanArguments, file: item.destination.path)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let name = item.fileName
        process.terminationHandler = { [weak self] done in
            let status = done.terminationStatus
            guard status != 0 else { return }
            Task { @MainActor in self?.scanFailed(name, status: status) }
        }
        do {
            try process.run()
        } catch {
            scanFailed(name, status: nil, error: error.localizedDescription)
        }
    }

    private func scanFailed(_ name: String, status: Int32?, error: String? = nil) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = status.map { String(localized: "The check reported a problem with “\(name)” (exit code \($0))") } ?? String(localized: "Couldn't run the check on “\(name)”")
        alert.informativeText = error ?? String(localized: "See your scanner for details. The file was left where it is.")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

/// Settings › General: launch at login, sounds, text size, drop target.
struct GeneralExtrasSettings: View {
    @Environment(AppState.self) private var app
    @Local private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Local private var loginProblem: String?

    var body: some View {
        @Bindable var app = app
        Toggle("Open \(AppInfo.name) when you log in", isOn: Binding(get: { launchAtLogin }, set: setLaunchAtLogin))
        if let loginProblem {
            Text(loginProblem).font(.caption).foregroundStyle(.red)
        }
        Toggle("Keep the Mac awake while downloading", isOn: $app.keepAwake)
            .help("The display can still sleep. Closing the lid or choosing Sleep still sleeps.")
        Toggle("Show the drop target (a small window you can drop links on)", isOn: $app.showDropTarget)
        Picker("Text size in the list", selection: $app.listTextSize) {
            ForEach(ListTextSize.allCases) { Text($0.title).tag($0) }
        }
        CommandLineSection()
        Section("Updates") {
            Toggle("Check for new versions every two weeks", isOn: $app.autoCheckUpdates)
                .disabled(Branding.updateFeed == nil)
            HStack {
                Text(Branding.updateFeed == nil ? String(localized: "This copy has no update address (UPDATE_FEED_URL in branding.env).")
                     : app.lastUpdateCheck.map { String(localized: "Last checked \($0.formatted(date: .abbreviated, time: .shortened))") } ?? String(localized: "Not checked yet"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Check Now") { app.checkForUpdates(userInitiated: true) }
                    .disabled(Branding.updateFeed == nil || app.checkingForUpdates)
            }
        }
        Section("Sounds") {
            ForEach(SoundEvent.allCases) { event in
                HStack {
                    let current = app.sounds[event.rawValue] ?? ""
                    Picker(event.title, selection: Binding(
                        get: { current },
                        set: { picked in
                            if picked == "\u{1}choose" {
                                DispatchQueue.main.async { app.chooseSoundFile(for: event) }
                            } else {
                                app.sounds[event.rawValue] = picked.isEmpty ? nil : picked
                                app.play(event)
                            }
                        })) {
                        Text("None").tag("")
                        ForEach(SystemSounds.names, id: \.self) { Text($0).tag($0) }
                        Divider()
                        if current.hasPrefix("/") {
                            Text(FileManager.default.fileExists(atPath: current) ? URL(fileURLWithPath: current).lastPathComponent
                                 : String(localized: "\(URL(fileURLWithPath: current).lastPathComponent) (missing)")).tag(current)
                        }
                        Text("Choose a Sound File…").tag("\u{1}choose")
                    }
                    Button { app.play(event) } label: { Image(systemName: "play.circle") }
                        .buttonStyle(.borderless)
                        .disabled(app.sound(for: event) == nil)
                        .help("Play it")
                }
            }
        }
        RemoveAppDataSection()
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginProblem = SMAppService.mainApp.status == .requiresApproval
                ? String(localized: "Allow it in System Settings › General › Login Items.") : nil
        } catch {
            loginProblem = error.localizedDescription
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval
    }
}

/// Settings › Downloads › After Each Download.
struct VirusCheckSettings: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        Section("After Each Download") {
            HStack {
                TextField("Run this program", text: $app.scanProgram, prompt: Text("None"))
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.unixExecutable, .application, .item]
                    panel.directoryURL = URL(fileURLWithPath: "/usr/local/bin")
                    if panel.runModal() == .OK, let url = panel.url {
                        // An app bundle: its main program.
                        app.scanProgram = Bundle(url: url)?.executableURL?.path ?? url.path
                    }
                }
            }
            TextField("With these arguments", text: $app.scanArguments, prompt: Text("%f"))
                .disabled(app.scanProgram.isEmpty)
            Text("For example a virus scanner's command-line tool. %f stands for the finished file; without it the file is added at the end. A non-zero exit code shows a warning. macOS also checks downloaded files with Gatekeeper and XProtect when you first open them.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// A small floating window that accepts links dropped from any app.
struct DropTargetView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Local private var targeted = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14)
                .fill(targeted ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12))
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(targeted ? Color.accentColor : Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
            VStack(spacing: 4) {
                Image(systemName: "tray.and.arrow.down").font(.system(size: 26))
                Text("Drop links").font(.caption)
            }
            .foregroundStyle(targeted ? Color.accentColor : .secondary)
        }
        .frame(width: 96, height: 96)
        .padding(6)
        .contentShape(Rectangle())
        .dropDestination(for: DroppedLinks.self) { drops, _ in app.acceptDropped(drops) } isTargeted: { targeted = $0 }
        .contextMenu {
            Button("Open \(AppInfo.name)") { app.open(.main) }
            Button("Hide Drop Target") { app.showDropTarget = false }
        }
        .help("Drop links here to download them. Right-click to hide.")
        .background(WindowAccessor { window in
            window.level = .floating
            window.isMovableByWindowBackground = true
            window.collectionBehavior.insert(.canJoinAllSpaces)
            // Hidden with its right-click menu or the setting, so the setting always says whether it's showing.
            window.standardWindowButton(.closeButton)?.isHidden = true
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.isRestorable = false
        })
        .onChange(of: app.showDropTarget) { if !app.showDropTarget { dismiss() } }
    }
}

/// Whatever was dropped on the main window or the drop target, as download links: a link, text with links in it,
/// or a .webloc/.url file.
struct DroppedLinks: Transferable {
    var urls: [URL]

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { (url: URL) in DroppedLinks(urls: DroppedLink.links(from: url)) })
        ProxyRepresentation(importing: { (text: String) in DroppedLinks(urls: LinkText.urls(in: text)) })
    }
}

/// Settings › General › Command Line: link the app's command-line tool into the PATH.
struct CommandLineSection: View {
    @Local private var state = CommandInstaller.state()
    @Local private var problem: String?

    var body: some View {
        Section("Command Line") {
            switch state {
            case .unavailable:
                Text("The command-line tool comes with the built app.").foregroundStyle(.secondary)
            case .notInstalled:
                LabeledContent("Use \(AppInfo.name) from Terminal") {
                    Button("Install “\(Branding.commandName)”…", action: install)
                }
            case .installed(let at):
                LabeledContent("Installed") {
                    HStack {
                        Text(at).foregroundStyle(.secondary).textSelection(.enabled)
                        Button("Remove", action: uninstall)
                    }
                }
            case .elsewhere(let at, let target):
                LabeledContent("“\(Branding.commandName)” in your PATH") {
                    HStack {
                        Text(at).foregroundStyle(.secondary)
                        if target.hasSuffix("/Contents/MacOS/\(Branding.commandName)") {
                            Button("Point It at This Copy", action: install)
                                .help("It belongs to another copy of the app (\(target)).")
                        }
                    }
                }
            }
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
            if state != .unavailable {
                VStack(alignment: .leading, spacing: 4) {
                    Text("For example:").font(.caption).foregroundStyle(.secondary)
                    Group {
                        Text("\(Branding.commandName) https://example.com/file.zip")
                        Text("\(Branding.commandName) --now --folder ~/Desktop <address>")
                        Text("\(Branding.commandName) --later --queue Night <address> …")
                        Text("\(Branding.commandName) --start-queue")
                    }
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    Text("“\(Branding.commandName) --help” lists everything it can do.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { state = CommandInstaller.state() }
    }

    private func install() {
        do {
            _ = try CommandInstaller.install()
            problem = nil
        } catch CocoaError.userCancelled {
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
        state = CommandInstaller.state()
    }

    private func uninstall() {
        do {
            try CommandInstaller.uninstall()
            problem = nil
        } catch CocoaError.userCancelled {
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
        state = CommandInstaller.state()
    }
}
