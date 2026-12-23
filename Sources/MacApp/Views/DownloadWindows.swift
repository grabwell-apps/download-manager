import AppKit
import BrowserBridge
import DownloadEngine
import SwiftUI
import UniformTypeIdentifiers

/// Closes a window that macOS restored from an earlier run (its download or request is gone).
private struct CloseIfStale: ViewModifier {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let id: UUID?
    let isValid: Bool

    func body(content: Content) -> some View {
        content.onAppear {
            if let id, !app.openedThisRun.contains(id) || !isValid { dismiss() }
            if id == nil { dismiss() }
        }
    }
}

private func fileIcon(_ name: String, size: CGFloat) -> some View {
    let type = UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
    return Image(nsImage: NSWorkspace.shared.icon(for: type)).resizable().frame(width: size, height: size)
}

// MARK: - Start window

/// What a zip holds, read from the server before downloading (two small range requests).
struct ZipContentsView: View {
    let link: IncomingLink
    /// The app's network session, so the proxy set in Settings is used.
    let session: URLSession
    @Local private var entries: [ZipPreview.Entry]?
    @Local private var failure: String?

    var body: some View {
        Group {
            if let entries {
                let files = entries.filter { !$0.isFolder }
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(files.count) files, \(Format.bytes(files.reduce(0) { $0 + $1.size })) unpacked")
                        .font(.callout).foregroundStyle(.secondary)
                    List(files, id: \.name) { entry in
                        HStack {
                            fileIcon(entry.name, size: 16)
                            Text(entry.name).lineLimit(1).truncationMode(.middle).help(entry.name)
                            Spacer()
                            Text(Format.bytes(entry.size)).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                }
            } else if let failure {
                Text(failure).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ProgressView("Reading the archive’s list of files…")
            }
        }
        .padding(12)
        .frame(width: 420, height: entries == nil ? 90 : 340)
        .task {
            var headers = link.headers
            if let referrer = link.referrer { headers["Referer"] = referrer }
            do { entries = try await ZipPreview.entries(of: link.url, headers: headers, session: session) }
            catch { failure = error.localizedDescription }
        }
    }
}

/// Shown when a link arrives: where to save it, then Start Download, Download Later or Cancel.
/// With "start while asking" on, the download is already running behind it.
struct StartWindow: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let requestID: UUID?

    @Local private var fileName = ""
    @Local private var nameEdited = false
    @Local private var folder: URL?
    @Local private var categoryID = ""
    @Local private var note = ""
    @Local private var rememberFolder = false
    @Local private var queueID = DownloadQueue.mainID
    @Local private var replaceExisting = false
    @Local private var rememberDuplicateChoice = false
    @Local private var resumeExpired = true
    @Local private var probe: LinkInfo?
    @Local private var probeError: String?
    @Local private var loaded = false
    @Local private var closing = false
    @Local private var showContents = false
    @Local private var startQueueNow = false

    private var request: StartRequest? { requestID.flatMap { app.startRequests[$0] } }
    private var item: DownloadItem? { request?.downloadID.flatMap { app.center.item($0) } }
    private var earlier: DownloadItem? { request?.duplicateOf.flatMap { app.center.item($0) } }
    /// The earlier download this one replaces (chosen in the duplicate question, or in Settings).
    private var replaced: DownloadItem? { request?.replaces.flatMap { app.center.item($0) } }
    private var expired: DownloadItem? { request?.expiredMatch.flatMap { app.center.item($0) } }
    private var category: DownloadEngine.Category? { app.center.categories.first { $0.id == categoryID } }

    var body: some View {
        Group {
            if let request, let earlier {
                // A link already in the list: first a question of its own, which can't be missed.
                duplicateQuestion(request, earlier)
            } else if let request {
                content(request)
            } else {
                Color.clear.frame(width: 1, height: 1)
            }
        }
        .modifier(CloseIfStale(id: requestID, isValid: request != nil))
        .onDisappear {
            // Closing the window any other way is Cancel.
            if let requestID, !closing { app.finishStart(requestID, choice: .cancel, edits: nil) }
        }
    }

    private func content(_ request: StartRequest) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                fileIcon(fileName.isEmpty ? request.link.displayName : fileName, size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(fileName.isEmpty ? request.link.displayName : fileName).font(.headline).lineLimit(2)
                    Text(sizeLine).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    if isZip(request) {
                        Button("Show Contents…") { showContents = true }
                            .buttonStyle(.link).font(.callout)
                            .help("List the files in the archive before downloading it.")
                            .popover(isPresented: $showContents, arrowEdge: .bottom) { ZipContentsView(link: request.link, session: app.center.network.session()) }
                    }
                    if let item, item.status == .completed {
                        Label("Already downloaded. Start Download saves it.", systemImage: "checkmark.circle.fill")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if let item, item.status == .downloading || item.receivedBytes > 0 {
                        ProgressCell(item: item).frame(maxWidth: 260)
                    }
                    if item?.status != .completed {
                        Toggle("Download while I decide", isOn: Binding(
                            get: { item.map { $0.status.isActive } ?? false },
                            set: { app.setEarlyStart(request.id, $0) }))
                            .toggleStyle(.checkbox).font(.callout)
                            .help("Starts downloading now, so less is left to do when you press Start Download. Off: nothing is downloaded until then (what arrived so far is kept).")
                        if item == nil, app.startWhileAsking, app.earlyStartSkipsMetered, app.connectionCost.isMetered {
                            Text("Not started yet: this connection is metered (a phone's hotspot, or Low Data Mode).")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
            }

            if let expired { expiredBox(expired) }

            Form {
                LabeledContent("Address") {
                    Text(request.link.url.absoluteString).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
                Picker("Category", selection: $categoryID) {
                    Text("None").tag("")
                    ForEach(app.center.categories) { Text($0.name).tag($0.id) }
                }
                TextField("Save as", text: Binding(get: { fileName }, set: { if $0 != fileName { fileName = $0; nameEdited = true } }))
                    .disabled(replaced != nil)
                LabeledContent("In folder") {
                    HStack {
                        Text(currentFolder.path).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                        Button("Choose…", action: chooseFolder).disabled(replaced != nil)
                        RecentFoldersMenu { folder = $0 }.disabled(replaced != nil)
                    }
                }
                if let replaced {
                    Label(replaced.status == .completed
                          ? String(localized: "Replaces “\(replaced.fileName)”. The old file goes to the Trash when this one finishes.")
                          : String(localized: "Replaces the earlier download of “\(replaced.displayName)”, which leaves the list."),
                          systemImage: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.secondary)
                }
                if let category {
                    Toggle("Always save \(category.name) files to this folder", isOn: $rememberFolder)
                }
                if let clash = nameTakenInFolder {
                    Toggle("A file named “\(clash)” is already in this folder. Replace it", isOn: $replaceExisting)
                        .help("Otherwise this one is saved under a numbered name.")
                } else if let item, item.awaitingStart != true, let wanted = item.requestedName, wanted != item.fileName, !item.fileName.isEmpty {
                    Toggle("A file named “\(wanted)” is already there. Replace it", isOn: $replaceExisting)
                        .onChange(of: replaceExisting) { fileName = replaceExisting ? wanted : item.fileName; nameEdited = false }
                }
                TextField("Description", text: $note, prompt: Text("Optional"))
                QueuePicker(queueID: $queueID, startQueue: $startQueueNow)
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Cancel", role: .cancel) { close(.cancel) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Download Later") { close(.later) }
                    .help(item?.status == .completed ? String(localized: "Keep it in the list without opening anything.")
                          : String(localized: "Keep it in the list, paused. What arrived so far is kept."))
                Button("Start Download") { close(.start) }.keyboardShortcut(.defaultAction)
                    .disabled(fileNameInvalid)
            }
        }
        .padding(20)
        .frame(width: 560)
        .navigationTitle("Download File")
        .onAppear {
            load(request)
            // scripts/dev/preview-windows.sh zip-contents
            if ProcessInfo.processInfo.environment["APP_PREVIEW_WINDOW"] == "zip-contents" { showContents = true }
        }
        .onChange(of: item?.fileName) { if !nameEdited, let name = item?.fileName, !name.isEmpty { fileName = name } }
        .task(id: requestID) { await runProbe(request) }
    }

    private func expiredBox(_ old: DownloadItem) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text(expiredText(old))
                    .fixedSize(horizontal: false, vertical: true)
                Picker("", selection: $resumeExpired) {
                    Text("Resume it with this link (keeps what was downloaded)").tag(true)
                    Text("Download this as a separate file").tag(false)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Expired link?", systemImage: "arrow.triangle.2.circlepath")
        }
    }

    private func expiredText(_ old: DownloadItem) -> String {
        let stopped = old.progress.map { "\(Int($0 * 100))%" } ?? Format.size(old)
        if let error = old.errorMessage {
            return String(localized: "“\(old.displayName)” stopped at \(stopped) (\(error)). This looks like the same file from a fresh link.")
        }
        return String(localized: "“\(old.displayName)” stopped at \(stopped). This looks like the same file from a fresh link.")
    }

    // MARK: Duplicate question

    /// Asked before anything else when the link is already in the list: one big button per answer.
    private func duplicateQuestion(_ request: StartRequest, _ earlier: DownloadItem) -> some View {
        let done = earlier.status == .completed
        let fileThere = done && FileManager.default.fileExists(atPath: earlier.destination.path)
        let choices = duplicateChoices(earlier)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                ZStack(alignment: .bottomTrailing) {
                    fileIcon(earlier.displayName, size: 52)
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor).font(.title2)
                        .offset(x: 6, y: 4)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(duplicateHeadline(earlier)).font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(duplicateDetails(earlier)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if fileThere {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([earlier.destination]) }
                            .buttonStyle(.link)
                    }
                }
                Spacer(minLength: 0)
            }
            Text("What would you like to do?").font(.headline)
            VStack(spacing: 8) {
                ForEach(Array(choices.enumerated()), id: \.element) { index, action in
                    duplicateButton(action, earlier: earlier, isDefault: index == 0)
                }
            }
            HStack {
                Toggle("Remember my choice", isOn: $rememberDuplicateChoice)
                    .help("Do the same next time without asking. You can change it in Settings › Downloads.")
                Spacer()
                Button("Cancel", role: .cancel) { close(.cancel) }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .navigationTitle("Duplicate Download Link")
        .onAppear { NSApp.activate(ignoringOtherApps: true) }
    }

    /// The answers, the one most likely wanted first (it is also the Return key).
    private func duplicateChoices(_ earlier: DownloadItem) -> [DuplicateAction] {
        earlier.status == .completed ? [.addNumbered, .replace, .resumeOrShow] : [.resumeOrShow, .addNumbered, .replace]
    }

    private func duplicateHeadline(_ earlier: DownloadItem) -> String {
        let name = earlier.displayName
        if earlier.status == .completed { return String(localized: "You’ve downloaded “\(name)” before") }
        if earlier.status.isActive { return String(localized: "“\(name)” is downloading now") }
        return String(localized: "“\(name)” is already in your list")
    }

    private func duplicateDetails(_ earlier: DownloadItem) -> String {
        switch earlier.status {
        case .completed:
            let folder = (earlier.folder.path as NSString).abbreviatingWithTildeInPath
            if let date = earlier.dateCompleted {
                return String(localized: "\(Format.size(earlier)), saved in \(folder) on \(date.formatted(date: .abbreviated, time: .shortened)).")
            }
            return String(localized: "\(Format.size(earlier)), saved in \(folder).")
        case .failed:
            if let error = earlier.errorMessage { return String(localized: "It stopped with an error at \(Format.size(earlier)): \(error)") }
            return String(localized: "It stopped with an error at \(Format.size(earlier)).")
        default:
            return earlier.status.isActive ? String(localized: "\(Format.size(earlier)) so far.") : String(localized: "Paused at \(Format.size(earlier)).")
        }
    }

    private func duplicateButton(_ action: DuplicateAction, earlier: DownloadItem, isDefault: Bool) -> some View {
        let done = earlier.status == .completed
        let (title, detail, symbol): (String, String, String) = switch action {
        case .addNumbered:
            (String(localized: "Download Again as a New Copy"), String(localized: "Saved next to it under a numbered name, like “\(numberedExample(earlier.displayName))”."),
             "plus.square.on.square")
        case .replace:
            (String(localized: "Download Again and Replace It"),
             done ? String(localized: "The old file goes to the Trash when the new one finishes.") : String(localized: "The earlier download leaves the list."),
             "arrow.triangle.2.circlepath")
        default:
            done ? (String(localized: "Show the Downloaded File"), String(localized: "Nothing new is downloaded."), "doc.text.magnifyingglass")
                : earlier.status.isActive ? (String(localized: "Show Its Progress"), String(localized: "Nothing new is added."), "arrow.down.circle")
                : (String(localized: "Resume It"), String(localized: "Carries on from where it stopped."), "play.circle")
        }
        let button = Button {
            chooseDuplicate(action)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.title2).frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.semibold))
                    Text(detail).font(.callout).opacity(0.8).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .controlSize(.large)
        return Group {
            if isDefault {
                button.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            } else {
                button.buttonStyle(.bordered)
            }
        }
    }

    /// “Report.pdf” → “Report (2).pdf”.
    private func numberedExample(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        return ext.isEmpty ? "\(base) (2)" : "\(base) (2).\(ext)"
    }

    private func chooseDuplicate(_ action: DuplicateAction) {
        guard let requestID else { return }
        if rememberDuplicateChoice { app.duplicateAction = action }
        if action == .resumeOrShow {
            closing = true
            app.finishStart(requestID, choice: .start, edits: nil, duplicate: .resumeOrShow)
            dismiss()
        } else {
            // The window turns into the usual one (name, folder, Start Download).
            app.resolveDuplicate(requestID, as: action)
        }
    }

    /// The folder the user chose, else the download's (unless they picked another category, or it is still in its
    /// temporary folder), else the category's.
    private var currentFolder: URL {
        if let folder { return folder }
        if let item, item.awaitingStart != true, (item.categoryID ?? "") == categoryID { return item.folder }
        return app.center.folder(for: category)
    }

    /// For a download started early (in its temporary folder): the name, when a file by it already waits in the
    /// folder it will go to.
    private var nameTakenInFolder: String? {
        guard item?.awaitingStart == true, replaced == nil, let name = FileNaming.sanitize(fileName) else { return nil }
        return FileManager.default.fileExists(atPath: currentFolder.appendingPathComponent(name).path) ? name : nil
    }
    private var fileNameInvalid: Bool { !fileName.isEmpty && FileNaming.sanitize(fileName) == nil }

    private var sizeLine: String {
        if let total = item?.totalBytes ?? probe?.size {
            let resumable = (item?.server?.acceptsRanges ?? probe?.resumable) ?? false
            return resumable ? String(localized: "\(Format.bytes(total)) · can be paused and resumed")
                : String(localized: "\(Format.bytes(total)) · can't be resumed if it stops")
        }
        if let probeError { return probeError }
        return probe == nil ? String(localized: "Asking the server for the size…") : String(localized: "Size unknown")
    }

    private func load(_ request: StartRequest) {
        guard !loaded else { return }
        loaded = true
        NSApp.activate(ignoringOtherApps: true)
        let name = item?.fileName.isEmpty == false ? item!.fileName : (request.link.fileName ?? "")
        fileName = name
        categoryID = item?.categoryID
            ?? Category.match(fileName: name.isEmpty ? request.link.displayName : name, url: request.link.url, in: app.center.categories)?.id ?? ""
        note = item?.note ?? ""
        queueID = request.queueID ?? (app.center.queue(app.lastQueueID) != nil ? app.lastQueueID : DownloadQueue.mainID)
        if let suggested = request.folder { folder = suggested }
        if let replaced {
            // It takes the earlier file's name and place.
            fileName = replaced.fileName
            folder = replaced.folder
        }
    }

    private func isZip(_ request: StartRequest) -> Bool {
        let name = fileName.isEmpty ? request.link.displayName : fileName
        guard request.link.url.scheme?.hasPrefix("http") == true, probe?.resumable != false else { return false }
        return (name as NSString).pathExtension.lowercased() == "zip" || probe?.mimeType == "application/zip"
    }

    private func runProbe(_ request: StartRequest) async {
        // The running download answers this itself; only ask when it isn't running.
        guard request.downloadID == nil else { return }
        do {
            let info = try await LinkProbe.probe(request.link.url, headers: request.link.headers, referrer: request.link.referrer,
                                                  session: app.center.network.session())
            probe = info
            if !nameEdited, fileName.isEmpty || fileName == request.link.displayName { fileName = info.fileName }
            if categoryID.isEmpty, let match = Category.match(fileName: info.fileName, url: request.link.url, in: app.center.categories) { categoryID = match.id }
        } catch {
            probeError = String(localized: "Couldn't ask the server: \(error.localizedDescription)")
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = currentFolder
        if panel.runModal() == .OK { folder = panel.url }
    }

    private func close(_ choice: AppState.StartChoice) {
        guard let requestID else { return }
        closing = true
        let edits = AppState.StartEdits(fileName: fileName, folder: currentFolder, categoryID: categoryID.isEmpty ? nil : categoryID,
                                        note: note, replaceExisting: replaceExisting, rememberFolder: rememberFolder,
                                        queueID: queueID)
        app.finishStart(requestID, choice: choice, edits: edits, duplicate: nil,
                        resumeExpired: expired != nil && resumeExpired)
        if choice == .later, startQueueNow, queueID != DownloadQueue.mainID { app.center.startQueue(queueID) }
        dismiss()
    }
}

// MARK: - Progress window

/// One download's own window: its numbers, its connections, its speed limit and what to do when done.
struct ProgressWindow: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let downloadID: UUID?

    @Local private var showDetails = true
    @Local private var tab = 0
    @Local private var limitKBps = 512
    @Local private var minimizedOnce = false
    @Local private var host = WindowRef()

    private var item: DownloadItem? { downloadID.flatMap { app.center.item($0) } }

    var body: some View {
        Group {
            if let item { content(item) } else { Color.clear.frame(width: 1, height: 1) }
        }
        .modifier(CloseIfStale(id: downloadID, isValid: item.map { $0.status != .completed } ?? false))
        .onChange(of: item?.status) {
            // Finished: this window gives way to the Download Complete window.
            if item == nil || item?.status == .completed { dismiss() }
        }
        .background(WindowAccessor { window in
            window.isRestorable = false
            host.window = window
            guard !minimizedOnce, let id = downloadID, app.minimizeOnOpen.remove(id) != nil else { return }
            minimizedOnce = true
            window.miniaturize(nil)
        })
    }

    private func content(_ item: DownloadItem) -> some View {
        let speed = app.center.speeds[item.id] ?? 0
        let connections = app.center.connectionDetails[item.id] ?? []
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                fileIcon(item.displayName, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.displayName).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(item.url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                row("Status", statusLine(item))
                row("File size", item.totalBytes.map(Format.bytes) ?? String(localized: "Unknown"))
                row("Downloaded", downloadedLine(item))
                row("Speed", item.status == .downloading ? Format.speed(speed) : "–")
                row("Time left", timeLeft(item, speed))
                row("Resumable", item.server.map { $0.acceptsRanges ? String(localized: "Yes") : String(localized: "No — if it stops, it starts again from the beginning") } ?? String(localized: "Not known yet"))
                GridRow {
                    Text("Save to").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                    HStack(spacing: 6) {
                        Text((item.folder.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.head).textSelection(.enabled)
                        Button { NSWorkspace.shared.open(item.folder) } label: { Image(systemName: "folder") }
                            .buttonStyle(.borderless).help("Open the folder")
                    }
                }
            }
            .font(.callout)
            if let error = item.errorMessage {
                Text(error).font(.caption).foregroundStyle(item.status == .failed ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ConnectionBar(item: item, connections: connections).frame(height: 16)
            if app.showLimitInWindow {
                Toggle("Limit this download to \(item.speedLimit.map { Int($0 / 1024) } ?? limitKBps) KB/s", isOn: Binding(
                    get: { item.speedLimit != nil },
                    set: { on in app.center.setSpeedLimit(item.id, bytesPerSecond: on ? Double(limitKBps) * 1024 : nil,
                                                          keep: item.keepsSpeedLimit ?? false) }))
                    .font(.callout)
                    .help("Change the amount in the Speed Limit tab below.")
            }

            HStack {
                Button(showDetails ? String(localized: "Hide Details") : String(localized: "Show Details")) { toggleDetails() }
                Spacer()
                if item.status == .paused || item.status == .failed {
                    Button(item.status == .failed ? String(localized: "Try Again") : String(localized: "Resume")) { app.center.resume([item.id]) }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Pause") { app.center.pause([item.id]) }
                }
                Button("Stop") { app.center.pause([item.id]); dismiss() }
                    .help("Stop the download and close this window. It stays in the list to resume later.")
                Button("Hide") { dismiss() }.keyboardShortcut(.cancelAction)
                    .help("Close this window; the download goes on.")
            }

            if showDetails {
                Picker("", selection: $tab) {
                    Text("Connections").tag(0)
                    Text("Speed Limit").tag(1)
                    Text("When Done").tag(2)
                }
                .pickerStyle(.segmented).labelsHidden()
                Group {
                    switch tab {
                    case 0: connectionsTab(item, connections)
                    case 1: speedTab(item)
                    default: whenDoneTab(item)
                    }
                }
                // Like the original, the window can be made bigger; the connection list takes the room.
                .frame(minHeight: 210, idealHeight: 210, maxHeight: .infinity, alignment: .top)
            }
        }
        .padding(16)
        .frame(minWidth: 560, idealWidth: 560, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(windowTitle(item))
        .onAppear { limitKBps = item.speedLimit.map { max(1, Int($0 / 1024)) } ?? max(1, app.perDownloadLimitKBps) }
    }

    /// Hiding the details also gives back the room they took (a window that fits its content never shrinks by itself).
    private func toggleDetails() {
        withAnimation { showDetails.toggle() }
        guard !showDetails, let window = host.window else { return }
        DispatchQueue.main.async {
            guard let view = window.contentView else { return }
            window.setContentSize(NSSize(width: view.frame.width, height: view.fittingSize.height))
        }
    }

    private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).monospacedDigit().lineLimit(2)
        }
    }

    private func windowTitle(_ item: DownloadItem) -> String {
        guard let p = item.progress else { return item.displayName }
        return "\(Int(p * 100))% \(item.displayName)"
    }

    private func statusLine(_ item: DownloadItem) -> String {
        switch item.status {
        case .downloading: return item.media?.phase ?? (item.server == nil ? String(localized: "Connecting…") : String(localized: "Receiving data…"))
        case .queued: return String(localized: "Waiting for a free slot")
        case .paused: return String(localized: "Paused")
        case .failed: return String(localized: "Stopped by an error")
        case .completed: return String(localized: "Finished")
        }
    }

    private func downloadedLine(_ item: DownloadItem) -> String {
        let got = Format.bytes(item.receivedBytes)
        guard let p = item.progress else { return got }
        return "\(got) (\(Int(p * 100))%)"
    }

    private func timeLeft(_ item: DownloadItem, _ speed: Double) -> String {
        guard item.status == .downloading, let total = item.totalBytes, speed > 0 else { return "–" }
        return Format.eta(Double(total - item.receivedBytes) / speed)
    }

    @ViewBuilder
    private func connectionsTab(_ item: DownloadItem, _ connections: [ConnectionInfo]) -> some View {
        if item.media != nil {
            ContentUnavailableView("Video download", systemImage: "film",
                                   description: Text("Videos arrive in many small parts, several at a time. \(item.media?.phase ?? "")"))
        } else if connections.isEmpty {
            ContentUnavailableView(item.status == .downloading ? String(localized: "Connecting…") : String(localized: "No connections open"),
                                   systemImage: "point.3.connected.trianglepath.dotted",
                                   description: Text("Up to \(item.maxConnections) connections fetch different parts of the file at once."))
        } else {
            Table(connections) {
                TableColumn("No.") { c in Text("\(c.number)").monospacedDigit() }.width(34)
                TableColumn("From byte") { c in
                    Text(c.start == 0 ? String(localized: "Start", comment: "the start of the file") : Format.bytes(c.start)).monospacedDigit().help("Byte \(c.start.formatted())")
                }
                .width(min: 70, ideal: 90)
                TableColumn("Part") { c in Text(partSize(item, c)).monospacedDigit() }
                    .width(min: 60, ideal: 80)
                TableColumn("Downloaded") { c in Text(Format.bytes(c.received)).monospacedDigit() }.width(min: 70, ideal: 90)
                TableColumn("Status") { c in
                    Text(c.state).foregroundStyle(c.isActive ? .primary : .secondary).lineLimit(1).help(c.state)
                }
            }
        }
    }

    /// The range this connection is filling (ranges shrink when another connection takes their back half).
    private func partSize(_ item: DownloadItem, _ c: ConnectionInfo) -> String {
        if let segment = item.segments.first(where: { $0.start <= c.start && c.start <= $0.end }) {
            return Format.bytes(segment.end - c.start + 1)
        }
        return c.end.map { Format.bytes($0 - c.start + 1) } ?? (item.totalBytes.map { Format.bytes($0 - c.start) } ?? String(localized: "Unknown"))
    }

    private func speedTab(_ item: DownloadItem) -> some View {
        Form {
            Toggle("Limit this download's speed", isOn: Binding(
                get: { item.speedLimit != nil },
                set: { on in app.center.setSpeedLimit(item.id, bytesPerSecond: on ? Double(limitKBps) * 1024 : nil,
                                                      keep: item.keepsSpeedLimit ?? false) }))
            HStack {
                TextField("Maximum speed", value: $limitKBps, format: .number).frame(width: 220)
                Text("KB/s")
                Stepper("", value: $limitKBps, in: 1...1_000_000, step: 64).labelsHidden()
            }
            .disabled(item.speedLimit == nil)
            .onChange(of: limitKBps) {
                guard item.speedLimit != nil else { return }
                app.center.setSpeedLimit(item.id, bytesPerSecond: Double(max(1, limitKBps)) * 1024, keep: item.keepsSpeedLimit ?? false)
            }
            Toggle("Keep this limit when the download is paused and resumed", isOn: Binding(
                get: { item.keepsSpeedLimit ?? false },
                set: { app.center.setSpeedLimit(item.id, bytesPerSecond: item.speedLimit, keep: $0) }))
                .disabled(item.speedLimit == nil)
            Text(app.limitEnabled ? String(localized: "The limit for all downloads (\(app.limitKBps) KB/s) applies too; the lower one wins.")
                 : String(localized: "This limit is only for this download. Settings › Connections has one for all downloads."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    private func whenDoneTab(_ item: DownloadItem) -> some View {
        Form {
            Picker("When this download finishes", selection: Binding(
                get: { item.whenDone ?? .nothing },
                set: { value in app.center.edit(item.id) { $0.whenDone = value == .nothing ? nil : value } })) {
                Text("Do nothing").tag(CompletionAction.nothing)
                Text("Open the file").tag(CompletionAction.openFile)
                Text("Show it in Finder").tag(CompletionAction.showInFinder)
                Divider()
                Text("Put the Mac to sleep").tag(CompletionAction.sleep)
                Text("Shut down the Mac").tag(CompletionAction.shutDown)
                Text("Quit \(AppInfo.name)").tag(CompletionAction.quitApp)
            }
            Toggle("Show the Download Complete window", isOn: Binding(
                get: { item.showsCompleteWindow ?? app.showCompleteWindow },
                set: { value in app.center.edit(item.id) { $0.showsCompleteWindow = value } }))
            if [.sleep, .shutDown, .quitApp].contains(item.whenDone ?? .nothing) {
                Text("You get \(Int(PowerAction.delay)) seconds to change your mind first.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// The file as a bar: received bytes filled, and a mark where each connection started.
struct ConnectionBar: View {
    let item: DownloadItem
    let connections: [ConnectionInfo]

    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(.secondary.opacity(0.18)))
            let fill: Color = item.status == .failed ? .red : .accentColor
            guard let total = item.totalBytes, total > 0 else {
                if let p = item.progress { context.fill(Path(CGRect(x: 0, y: 0, width: size.width * p, height: size.height)), with: .color(fill)) }
                return
            }
            func x(_ byte: Int64) -> CGFloat { CGFloat(Double(byte) / Double(total)) * size.width }
            for s in item.segments where s.received > 0 {
                context.fill(Path(CGRect(x: x(s.start), y: 0, width: max(1, x(s.start + s.received) - x(s.start)), height: size.height)),
                             with: .color(fill))
            }
            if item.segments.isEmpty, item.receivedBytes > 0 {
                context.fill(Path(CGRect(x: 0, y: 0, width: x(item.receivedBytes), height: size.height)), with: .color(fill))
            }
            for c in connections where c.isActive {
                context.fill(Path(CGRect(x: x(c.start), y: 0, width: 2, height: size.height)), with: .color(.pink))
                let head = x(c.start + c.received)
                context.fill(Path(CGRect(x: head - 1, y: size.height * 0.25, width: 2, height: size.height * 0.5)),
                             with: .color(.primary.opacity(0.6)))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .help("Blue: downloaded. Pink: where each open connection started.")
        .accessibilityLabel("Downloaded parts of the file")
        .accessibilityValue(item.progress.map {
            [String(localized: "\(Int($0 * 100)) percent"), String(localized: "\(connections.filter(\.isActive).count) connections")].joined(separator: ", ")
        } ?? "")
    }
}

// MARK: - Download Complete window

struct CompleteWindow: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let downloadID: UUID?

    private var item: DownloadItem? { downloadID.flatMap { app.center.item($0) } }

    var body: some View {
        Group {
            if let item { content(item) } else { Color.clear.frame(width: 1, height: 1) }
        }
        .modifier(CloseIfStale(id: downloadID, isValid: item?.status == .completed))
        .background(WindowAccessor { $0.isRestorable = false })
    }

    private func content(_ item: DownloadItem) -> some View {
        @Bindable var app = app
        let size = (try? item.destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? item.receivedBytes
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                fileIcon(item.fileName, size: 64)
                    .onDrag { NSItemProvider(contentsOf: item.destination) ?? NSItemProvider() }
                    .help("Drag the file to put it somewhere else")
                VStack(alignment: .leading, spacing: 4) {
                    Text("Download complete").font(.title3.bold())
                    Text(item.fileName).lineLimit(2).truncationMode(.middle)
                    Text("\(Format.bytes(size)) (\(size.formatted()) bytes)").foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Address").foregroundStyle(.secondary)
                    Text(item.url.absoluteString).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                GridRow {
                    Text("Saved as").foregroundStyle(.secondary)
                    Text(item.destination.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
            }
            .font(.callout)
            if item.totalBytes == nil {
                Label("The server didn't say how big the file is, so there is no way to check that all of it arrived.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Toggle("Don't show this window again", isOn: Binding(get: { !app.showCompleteWindow }, set: { app.showCompleteWindow = !$0 }))
                    .toggleStyle(.checkbox).font(.callout)
                Spacer()
                HelpLink { app.showHelp(.windows) }.controlSize(.small)
            }
            HStack {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.destination]); dismiss() }
                openWithMenu(item)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Open") { NSWorkspace.shared.open(item.destination); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .navigationTitle("Download Complete")
        .onAppear { NSApp.activate(ignoringOtherApps: true) }
    }

    private func openWithMenu(_ item: DownloadItem) -> some View {
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: item.destination)
        return Menu("Open With") {
            ForEach(apps.prefix(15), id: \.self) { appURL in
                Button {
                    NSWorkspace.shared.open([item.destination], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
                    dismiss()
                } label: {
                    Label {
                        Text(FileManager.default.displayName(atPath: appURL.path))
                    } icon: {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                    }
                }
            }
            if !apps.isEmpty { Divider() }
            Button("Other…") {
                let panel = NSOpenPanel()
                panel.directoryURL = URL(fileURLWithPath: "/Applications")
                panel.allowedContentTypes = [.application]
                if panel.runModal() == .OK, let appURL = panel.url {
                    NSWorkspace.shared.open([item.destination], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
                    dismiss()
                }
            }
        }
        .fixedSize()
        .disabled(!FileManager.default.fileExists(atPath: item.destination.path))
    }
}

// MARK: - Sleep / shut down / quit countdown

struct PowerWindow: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let action = app.powerAction {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let left = max(0, Int(action.deadline.timeIntervalSince(context.date).rounded(.up)))
                    content(action, left)
                        .onChange(of: left) { if left == 0 { app.performPowerAction(); dismiss() } }
                }
            } else {
                Color.clear.frame(width: 1, height: 1).onAppear { dismiss() }
            }
        }
        .background(WindowAccessor { window in
            window.isRestorable = false
            window.level = .floating
        })
    }

    private func content(_ action: PowerAction, _ left: Int) -> some View {
        let others = app.center.items.filter { $0.status.isActive }.count
        return VStack(alignment: .leading, spacing: 12) {
            Label(action.action == .quitApp ? String(localized: "\(AppInfo.name) will quit in \(left) s")
                  : action.action == .sleep ? String(localized: "Your Mac will sleep in \(left) s")
                  : String(localized: "Your Mac will shut down in \(left) s"),
                  systemImage: action.action == .sleep ? "moon.zzz" : (action.action == .shutDown ? "power" : "xmark.circle"))
                .font(.title3.bold())
            Text("Because “\(action.fileName)” finished and you asked for this when it was done.")
                .fixedSize(horizontal: false, vertical: true)
            if others > 0 {
                Label("\(others) other downloads are still running or waiting and will stop.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Don't") { app.powerAction = nil; dismiss() }.keyboardShortcut(.cancelAction)
                Button("Do It Now") { app.performPowerAction(); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .navigationTitle("When Done")
        .onAppear { NSApp.activate(ignoringOtherApps: true) }
    }
}

// MARK: - Remove confirmation

struct RemoveConfirmation: ViewModifier {
    @Environment(AppState.self) private var app

    func body(content: Content) -> some View {
        @Bindable var app = app
        let request = app.removeRequest
        let items = request.map { r in app.center.items.filter { r.ids.contains($0.id) } } ?? []
        let unfinished = items.filter { $0.status != .completed }.count
        let finished = items.count - unfinished
        let groupIDs = Set(items.map(\.groupID))
        let playlist = groupIDs.count == 1 ? groupIDs.first!.flatMap { app.center.group($0) } : nil
        let wholePlaylist = playlist.map { app.center.items(inGroup: $0.id).count == items.count } ?? false
        return content.confirmationDialog(
            wholePlaylist ? String(localized: "Remove the playlist “\(playlist!.title)” (\(items.count) videos) from the list?")
                : items.count == 1 ? String(localized: "Remove “\(items.first?.displayName ?? "")” from the list?") : String(localized: "Remove \(items.count) downloads from the list?"),
            isPresented: Binding(get: { app.removeRequest != nil }, set: { if !$0 { app.removeRequest = nil } }),
            presenting: request
        ) { request in
            Button("Remove", role: .destructive) { app.center.remove(request.ids, deleteFiles: false) }
            if finished > 0 {
                Button(finished == 1 ? String(localized: "Remove and Move the File to the Trash") : String(localized: "Remove and Move the Files to the Trash"), role: .destructive) {
                    app.center.remove(request.ids, deleteFiles: true)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(unfinished > 0
                 ? String(localized: "\(unfinished) downloads aren't finished. What they downloaded so far is deleted.")
                 : String(localized: "Finished files stay on your Mac unless you move them to the Trash."))
        }
        .dialogSuppressionToggle("Don't ask again", isSuppressed: Binding(get: { !app.confirmRemoval }, set: { app.confirmRemoval = !$0 }))
    }
}

// MARK: - Settings › Downloads

struct DownloadSettings: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        Form {
            Section("When a link arrives") {
                Toggle("Show the start window (Start Download / Download Later / Cancel)", isOn: $app.showStartWindow)
                Toggle("Start downloading while the start window is open", isOn: $app.startWhileAsking)
                    .disabled(!app.showStartWindow)
                Toggle("But not on a metered connection (a phone's hotspot, or Low Data Mode)", isOn: $app.earlyStartSkipsMetered)
                    .disabled(!app.showStartWindow || !app.startWhileAsking)
                    .help("macOS marks these connections. The start window can still start one by hand: \"Download while I decide\".")
                Picker("Without the start window", selection: $app.quietQueueID) {
                    Text("Start each download at once").tag("")
                    ForEach(app.center.queues) { Text("Add it to “\($0.name)” without starting").tag($0.id) }
                }
                .disabled(app.showStartWindow)
                .help("Links from the browser or the clipboard go to the list paused, until the queue starts.")
                Picker("If the link was downloaded before", selection: $app.duplicateAction) {
                    ForEach(DuplicateAction.allCases) { Text($0.title).tag($0) }
                }
            }
            Section("While downloading") {
                Picker("Each download's own window", selection: $app.progressWindowStart) {
                    ForEach(WindowStart.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Show the Download Complete window", isOn: $app.showCompleteWindow)
                Toggle("Ask before removing downloads from the list", isOn: $app.confirmRemoval)
                Picker("Double-clicking a download", selection: $app.doubleClickAction) {
                    ForEach(DoubleClickAction.allCases) { Text($0.title).tag($0) }
                }
            }
            VirusCheckSettings()
            Section("Unfinished downloads") {
                Toggle("Keep unfinished downloads in a separate folder", isOn: $app.keepUnfinishedApart)
                LabeledContent("Folder") {
                    HStack {
                        Text(app.unfinishedFolder.path).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                            .help(app.unfinishedFolder.path)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.canCreateDirectories = true
                            panel.directoryURL = app.unfinishedFolder
                            if panel.runModal() == .OK, let url = panel.url { app.unfinishedFolder = url }
                        }
                        Button("Use Default") { app.unfinishedFolder = AppState.defaultUnfinishedFolder }
                            .disabled(app.unfinishedFolder.standardizedFileURL == AppState.defaultUnfinishedFolder.standardizedFileURL)
                    }
                }
                .disabled(!app.keepUnfinishedApart)
                Text("Off: an unfinished download is a “.partial” file next to where it will be saved. On: it waits in this folder and moves into place when it finishes. Downloads that already have data stay where they are.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Resuming") {
                Toggle("Resume even if the server reports a new file date", isOn: $app.ignoreDateChanges)
                Text("Some servers change the date without changing the file. The size, and the server's file tag if it has one, are still checked.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Use the server's date for finished files", isOn: $app.useServerFileDate)
                TextField("Identify as (User-Agent)", text: $app.userAgent, prompt: Text("Default"))
                Text("Used for links you add yourself. Links from a browser use that browser's.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
