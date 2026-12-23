import BrowserBridge
import DownloadEngine
import SafariServices
import SwiftUI

/// Links sent from a browser ("Download All Links", or any request when the user asked to see them first):
/// pick some, see their sizes and types as they're looked up, choose where they go and how they're named.
struct LinkPickerSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let batch: IncomingBatch

    enum Destination: Hashable { case byCategory, category, folder }
    struct Edit: Equatable { var name: String?; var note: String?; var folder: URL? }

    @Local private var chosen: Set<URL> = []
    @Local private var search = ""
    @Local private var filesOnly = false
    /// Pictures shown on the page (not links): hidden unless asked for.
    @Local private var includeImages = false
    @Local private var startNow = true
    @Local private var prepared = false
    @Local private var info: [URL: LinkInfo] = [:]
    @Local private var failed: [URL: String] = [:]
    @Local private var destination = Destination.byCategory
    @Local private var categoryID = ""
    @Local private var folder: URL?
    @Local private var queueID = DownloadQueue.mainID
    @Local private var useLinkText = true
    @Local private var renamePattern = ""
    @Local private var edits: [URL: Edit] = [:]
    @Local private var editing: IncomingLink?
    @Local private var tableSelection = Set<URL>()

    struct Row: Identifiable {
        let link: IncomingLink
        let name: String
        let size: Int64
        let type: String
        let note: String
        var id: URL { link.url }
        var address: String { link.url.absoluteString }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(batch.links.count == 1 ? String(localized: "Download from \(browserName)") : String(localized: "\(batch.links.count) links from \(browserName)"))
                    .font(.headline)
                if let source { Text(source).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            if batch.links.count > 1 {
                HStack {
                    TextField("Filter by name or address", text: $search).textFieldStyle(.roundedBorder)
                    Toggle("Files only", isOn: $filesOnly)
                        .help("Hide links that aren't files, such as ordinary pages (by file type, or by what the server says).")
                    if batch.links.contains(where: \.isPageImage) {
                        Toggle("Include the page's images", isOn: $includeImages)
                            .help("Pictures shown on the page, besides what it links to.")
                            .onChange(of: includeImages) { _, on in
                                let images = batch.links.filter(\.isPageImage).map(\.url)
                                if on { chosen.formUnion(images) } else { chosen.subtract(images) }
                            }
                    }
                }
            }
            table
            HStack {
                if batch.links.count > 1 {
                    Button("Select All") { chosen.formUnion(visible.map(\.url)) }
                    Button("Select None") { chosen.subtract(visible.map(\.url)) }
                }
                Spacer()
                if lookingUp > 0 { ProgressView().controlSize(.small); Text("Looking up \(lookingUp)…").foregroundStyle(.secondary) }
                Text(String(localized: "\(selected.count) selected") + (selectedSize > 0 ? " · \(Format.bytes(selectedSize))" : "")).foregroundStyle(.secondary).monospacedDigit()
            }
            Divider()
            options
            Divider()
            HStack {
                QueuePicker(queueID: $queueID).fixedSize()
                Toggle("Start now", isOn: $startNow)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(selected.count == 1 ? String(localized: "Download") : String(localized: "Download \(selected.count)")) {
                    download()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selected.isEmpty || (destination == .folder && folder == nil))
            }
        }
        .padding(16)
        // Resizable like the original's "Download All Links" window; the list takes the extra room.
        .frame(minWidth: 780, idealWidth: 780, maxWidth: .infinity,
               minHeight: batch.links.count > 1 ? 620 : 420, idealHeight: batch.links.count > 1 ? 620 : 420, maxHeight: .infinity)
        .onAppear(perform: prepare)
        .task { await lookUp() }
        .sheet(item: $editing) { link in
            LinkEditSheet(link: link, defaultName: name(of: link), defaultNote: note(of: link), edit: edits[link.url] ?? Edit()) { edit in
                edits[link.url] = edit == Edit() ? nil : edit
            }
        }
    }

    // MARK: Table

    private var rows: [Row] {
        let picked = selected
        return visible.map { link in
            let i = info[link.url]
            let ext = ((name(of: link, among: picked)) as NSString).pathExtension.uppercased()
            let type = failed[link.url] ?? (i?.mimeType.map { FileKinds.isPage(mimeType: $0) ? String(localized: "Page") : (ext.isEmpty ? $0 : ext) } ?? ext)
            return Row(link: link, name: name(of: link, among: picked), size: i?.size ?? link.size ?? -1, type: type, note: note(of: link))
        }
    }

    private var table: some View {
        Table(rows, selection: $tableSelection) {
            TableColumn("") { row in
                Toggle("", isOn: Binding(get: { chosen.contains(row.id) }, set: { on in
                    let ids = tableSelection.contains(row.id) ? tableSelection : [row.id]
                    if on { chosen.formUnion(ids) } else { chosen.subtract(ids) }
                }))
                .labelsHidden()
            }
            .width(22)
            TableColumn("Name") { row in
                HStack(spacing: 4) {
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                    if edits[row.id] != nil { Image(systemName: "pencil").font(.caption2).foregroundStyle(.secondary).help("Edited") }
                }
            }
            .width(min: 150, ideal: 220)
            TableColumn("Size") { row in
                Text(row.size >= 0 ? Format.bytes(row.size) : "").monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 70)
            TableColumn("Type") { row in
                Text(row.type).lineLimit(1).foregroundStyle(failed[row.id] != nil ? Color.red : Color.secondary)
            }
            .width(min: 50, ideal: 70)
            TableColumn("Description") { row in Text(row.note).lineLimit(1).foregroundStyle(.secondary) }
                .width(min: 80, ideal: 140)
            TableColumn("Address") { row in
                Text(row.address).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
        }
        .contextMenu(forSelectionType: URL.self) { ids in
            Button("Check") { chosen.formUnion(ids) }
            Button("Uncheck") { chosen.subtract(ids) }
            Divider()
            Button("Edit…") { editing = batch.links.first { ids.first == $0.url } }.disabled(ids.count != 1)
            Button("Reset Edits") { for id in ids { edits[id] = nil } }.disabled(!ids.contains { edits[$0] != nil })
        } primaryAction: { ids in
            if ids.count == 1 { editing = batch.links.first { ids.first == $0.url } }
        }
    }

    // MARK: Options

    private var options: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Save").gridColumnAlignment(.trailing)
                HStack {
                    Picker("", selection: $destination) {
                        Text("Each in its category's folder").tag(Destination.byCategory)
                        Text("All in one category").tag(Destination.category)
                        Text("All in one folder").tag(Destination.folder)
                    }
                    .labelsHidden().fixedSize()
                    switch destination {
                    case .byCategory: EmptyView()
                    case .category:
                        Picker("", selection: $categoryID) {
                            ForEach(app.center.categories) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden().fixedSize()
                    case .folder:
                        Text(folder?.path ?? String(localized: "No folder chosen")).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                        Button("Choose…") { chooseFolder() }
                        RecentFoldersMenu { folder = $0 }
                    }
                }
            }
            GridRow {
                Text("Rename").gridColumnAlignment(.trailing)
                HStack {
                    TextField("", text: $renamePattern, prompt: Text("Keep the names"))
                        .textFieldStyle(.roundedBorder).frame(width: 200)
                    Text(renamePattern.isEmpty ? String(localized: "e.g. “Holiday *”: * becomes 1, 2, 3…")
                         : String(localized: "First: \(selected.first.map { name(of: $0, among: selected) } ?? "–")"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            GridRow {
                Color.clear.frame(width: 1, height: 1)
                Toggle("Use each link's text as its description", isOn: $useLinkText)
            }
        }
    }

    // MARK: Names, descriptions, places

    /// The name a link is saved under: the user's edit, else the rename pattern, else what the server or the link says.
    private func name(of link: IncomingLink, among picked: [IncomingLink]? = nil) -> String {
        if let edited = edits[link.url]?.name, !edited.isEmpty { return edited }
        let base = info[link.url]?.fileName ?? link.displayName
        guard !renamePattern.trimmingCharacters(in: .whitespaces).isEmpty else { return base }
        let set = picked ?? selected
        guard let index = set.firstIndex(where: { $0.url == link.url }) else { return base }
        return BatchRename.name(renamePattern, number: index + 1, count: set.count, original: base)
    }

    private func note(of link: IncomingLink) -> String {
        if let edited = edits[link.url]?.note { return edited }
        guard useLinkText, let text = link.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              text != link.displayName, text != link.url.absoluteString else { return "" }
        return String(text.prefix(300))
    }

    private func download() {
        let picked = selected
        let category = destination == .category ? app.center.categories.first { $0.id == categoryID } : nil
        for link in picked {
            // A category alone is enough: the list puts the file in that category's folder.
            let place: URL? = edits[link.url]?.folder ?? (destination == .folder ? folder : nil)
            let chosenName = (edits[link.url]?.name).flatMap { $0.isEmpty ? nil : $0 }
                ?? (renamePattern.isEmpty ? link.fileName ?? "" : name(of: link, among: picked))
            app.center.add(url: link.url, fileName: chosenName, folder: place, categoryID: category?.id, referrer: link.referrer,
                           headers: link.headers, note: note(of: link), queueID: queueID, start: startNow)
        }
        app.lastQueueID = queueID
        if destination == .folder { app.noteFolder(folder) }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder ?? app.downloadFolder
        if panel.runModal() == .OK { folder = panel.url }
    }

    // MARK: Looking links up

    @Local private var lookingUp = 0

    /// Asks each link's server for its size and type while the list is open, a few at a time, ticked ones first.
    private func lookUp() async {
        let order = batch.links.filter { chosen.contains($0.url) } + batch.links.filter { !chosen.contains($0.url) }
        let todo = order.filter { ["http", "https", "ftp"].contains($0.url.scheme?.lowercased() ?? "") }.prefix(500)
        lookingUp = todo.count
        let session = app.center.network.session() // the proxy set in Settings
        await withTaskGroup(of: (URL, Result<LinkInfo, Error>).self) { group in
            var next = todo.startIndex
            func launch() {
                guard next < todo.endIndex, !Task.isCancelled else { return }
                let link = todo[next]
                next += 1
                group.addTask {
                    do { return (link.url, .success(try await LinkProbe.probe(link.url, headers: link.headers, referrer: link.referrer, session: session))) }
                    catch { return (link.url, .failure(error)) }
                }
            }
            for _ in 0..<4 { launch() }
            while let (url, result) = await group.next() {
                lookingUp -= 1
                switch result {
                case .success(let i): info[url] = i
                case .failure(let e): if !Task.isCancelled { failed[url] = (e as NSError).domain == "LinkProbe" ? String(localized: "Error \((e as NSError).code)") : String(localized: "Unreachable") }
                }
                launch()
            }
        }
        lookingUp = 0
    }

    // MARK: Lists

    private var browserName: String { browserDisplayName(batch.browser) }

    private var source: String? {
        if let title = batch.pageTitle, !title.isEmpty { return title }
        return batch.pageURL
    }

    private func isFile(_ link: IncomingLink) -> Bool {
        if let mime = info[link.url]?.mimeType { return !FileKinds.isPage(mimeType: mime) }
        return link.fileName != nil || Category.match(fileName: link.displayName, in: app.center.categories) != nil
    }

    private var visible: [IncomingLink] {
        let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
        return batch.links.filter { link in
            (includeImages || !link.isPageImage)
                && (!filesOnly || isFile(link))
                && (needle.isEmpty || link.displayName.lowercased().contains(needle)
                    || link.url.absoluteString.lowercased().contains(needle) || (link.text?.lowercased().contains(needle) ?? false))
        }
    }

    /// What "Download" adds: ticked links the filter shows.
    private var selected: [IncomingLink] { visible.filter { chosen.contains($0.url) } }

    private var selectedSize: Int64 { selected.reduce(0) { $0 + max(0, info[$1.url]?.size ?? $1.size ?? 0) } }

    /// Starts with file links ticked when there are some (a page's links are mostly navigation), else everything.
    private func prepare() {
        guard !prepared else { return }
        prepared = true
        queueID = app.center.queue(app.lastQueueID) != nil ? app.lastQueueID : DownloadQueue.mainID
        categoryID = app.center.categories.first?.id ?? ""
        let links = batch.links.filter { !$0.isPageImage }
        let files = links.filter(isFile)
        if batch.links.count > 1 && !files.isEmpty {
            filesOnly = true
            chosen = Set(files.map(\.url))
        } else if links.isEmpty {
            // Only pictures (e.g. a selection of images): show and tick them.
            includeImages = true
            chosen = Set(batch.links.map(\.url))
        } else {
            chosen = Set(links.map(\.url))
        }
    }
}

/// One link's own name, description and folder in the link list.
private struct LinkEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    let link: IncomingLink
    let defaultName: String
    let defaultNote: String
    let edit: LinkPickerSheet.Edit
    let save: (LinkPickerSheet.Edit) -> Void
    @Local private var name = ""
    @Local private var note = ""
    @Local private var folder: URL?
    @Local private var loaded = false

    var body: some View {
        Form {
            Text(link.url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            TextField("Name", text: $name)
            TextField("Description", text: $note)
            LabeledContent("Folder") {
                HStack {
                    Text(folder?.path ?? String(localized: "As chosen for the others")).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                    Button("Choose…") { chooseFolder() }
                    if folder != nil { Button("Clear") { folder = nil } }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("OK") {
                    save(LinkPickerSheet.Edit(name: name == defaultName ? edit.name : name, note: note == defaultNote ? edit.note : note, folder: folder))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            name = defaultName; note = defaultNote; folder = edit.folder
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if panel.runModal() == .OK { folder = panel.url }
    }
}

/// Settings › Browsers: register the native host with each browser and find the extension folders.
struct BrowserSettings: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        let browsers = app.browsers
        Form {
            Section {
                if browsers.manifest == nil {
                    Text("Only the built app can connect browsers (scripts/build-app.sh).").foregroundStyle(.secondary)
                } else if browsers.entries.isEmpty {
                    Text("No supported browser found. Chrome, Edge, Brave, Chromium, Vivaldi and Firefox are supported once they have been opened at least once.")
                        .foregroundStyle(.secondary)
                }
                ForEach(browsers.entries) { entry in
                    LabeledContent(entry.profile.name) {
                        HStack {
                            status(entry.status)
                            Button(entry.status == .installed ? String(localized: "Disconnect") : String(localized: "Connect")) {
                                if entry.status == .installed { browsers.disconnect(entry.profile) } else { browsers.connect([entry.profile]) }
                            }
                            .disabled(browsers.manifest == nil)
                            if entry.profile.isCustom {
                                Button { browsers.removeCustomBrowser(entry.profile) } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.borderless)
                                    .help("Disconnect and take it off this list")
                            }
                        }
                    }
                    .help(entry.profile.isCustom ? entry.profile.supportFolder.path : "")
                }
                Button("Add Browser…") { browsers.addCustomBrowser() }
                    .disabled(browsers.manifest == nil)
                    .help("Connect a browser that isn't listed: another Chromium browser (Opera, Arc…) or a Firefox-based one.")
                if let error = browsers.lastError {
                    Text(error).foregroundStyle(.red).font(.callout)
                }
            } header: {
                HStack {
                    Text("1. Let browsers reach \(AppInfo.name)")
                    Spacer()
                    Button("Connect All") { browsers.connect(browsers.entries.map(\.profile)) }
                        .disabled(browsers.manifest == nil || browsers.entries.allSatisfy { $0.status == .installed })
                }
            } footer: {
                Text("Puts a small file in each browser's NativeMessagingHosts folder. It names \(AppInfo.name)'s helper and the one extension allowed to start it.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("2. Add the extension") {
                extensionRow(.chromium, title: "Chrome, Edge, Brave, Vivaldi",
                             steps: "Open the browser's Extensions page, turn on Developer mode, click Load Unpacked and choose the folder.")
                extensionRow(.firefox, title: "Firefox",
                             steps: "Open about:debugging, choose This Firefox › Load Temporary Add-on and pick manifest.json. Firefox keeps it until it quits; a permanent install needs a copy signed by Mozilla.")
            }

            SafariExtensionSection()

            Section("Requests from browsers") {
                Toggle("Show the link list before every download a browser sends", isOn: $app.askBeforeBrowserDownloads)
                Text("Off: single links and downloads the browser hands over start right away. \"Download All Links\" always shows the list.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Keep a download's cookies in the Keychain until it finishes", isOn: $app.keepDownloadCookies)
                Text("So a download that needs your sign-in on a site (a video from a web player, for instance) can still resume or start again after \(AppInfo.name) restarts. They are forgotten when the download finishes or is removed. Off: cookies are kept only while \(AppInfo.name) runs.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Sites and Addresses Whose Downloads Stay in the Browser") {
                TextEditor(text: Binding(
                    get: { app.browserExceptions.joined(separator: "\n") },
                    set: { app.browserExceptions = $0.split(whereSeparator: \.isNewline).compactMap { CaptureExceptions.entry(String($0)) } }))
                    .font(.body.monospaced())
                    .frame(minHeight: 60)
                Text("One per line; a site covers its subdomains, and a line with * is an address pattern (https://example.com/files/*). Downloads the browser starts there aren't taken over. Links you send with the right-click menu still come here.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("After two cancelled downloads from one site, offer to leave it to the browser", isOn: $app.askToLeaveToBrowser)
                Toggle("When a site sends a web page instead of the file, offer to let the browser download it", isOn: $app.askWhenPageArrives)
            }
        }
        .formStyle(.grouped)
        .onAppear { browsers.refresh() }
    }

    @ViewBuilder
    private func status(_ status: HostManifest.Status) -> some View {
        switch status {
        case .installed: Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .outdated: Label("Needs updating", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .notInstalled: Text("Not connected").foregroundStyle(.secondary)
        }
    }

    private func extensionRow(_ family: BrowserProfile.Family, title: LocalizedStringKey, steps: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).fontWeight(.semibold)
            Text(steps).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(family == .firefox ? String(localized: "Show manifest.json") : String(localized: "Show Folder")) { app.browsers.revealExtension(family) }
                Button("Copy Path") { app.browsers.copyExtensionPath(family) }
            }
        }
        .padding(.vertical, 2)
    }
}

/// Safari's extension comes inside the app: nothing to connect, only to switch on in Safari.
private struct SafariExtensionSection: View {
    @Local private var state: Bool?
    @Local private var message: String?

    static var identifier: String { Branding.bundleID + ".safari-extension" }

    var body: some View {
        Section {
            LabeledContent("Safari") {
                HStack {
                    switch state {
                    case true?: Label("Turned on", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case false?: Text("Turned off").foregroundStyle(.secondary)
                    case nil: Text("Not found by Safari yet").foregroundStyle(.secondary)
                    }
                    Button("Open Safari Extensions…") { openSettings() }
                }
            }
            Text("The Safari extension comes with \(AppInfo.name): turn it on in Safari › Settings › Extensions and allow it on all websites. Safari has no way for extensions to take over its downloads, so there you send things with the right-click menu, ⌥-click, the selected-links button and the button over video players.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("This copy isn't signed by a registered developer, so Safari only shows it after Safari › Settings › Advanced › “Show features for web developers” is on and Develop › “Allow Unsigned Extensions” is ticked (Safari asks for your password, and forgets it when it quits).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let message { Text(message).font(.caption).foregroundStyle(.orange) }
        } header: {
            Text("Safari")
        }
        .task { await refresh() }
    }

    private func refresh() async {
        state = await withCheckedContinuation { continuation in
            SFSafariExtensionManager.getStateOfSafariExtension(withIdentifier: Self.identifier) { state, error in
                continuation.resume(returning: error == nil ? state?.isEnabled : nil)
            }
        }
    }

    private func openSettings() {
        SFSafariApplication.showPreferencesForExtension(withIdentifier: Self.identifier) { error in
            Task { @MainActor in
                message = error.map { _ in String(localized: "Safari couldn't show it yet: allow unsigned extensions first (see below), then try again.") }
                await refresh()
            }
        }
    }
}


/// A browser's name for the window, from the extension's "chrome", "firefox"…
func browserDisplayName(_ id: String?) -> String {
    switch id {
    case "firefox": return "Firefox"
    case "safari": return "Safari"
    case "edge": return "Microsoft Edge"
    case "brave": return "Brave"
    case "vivaldi": return "Vivaldi"
    case "chrome": return "Chrome"
    default: return String(localized: "your browser")
    }
}
