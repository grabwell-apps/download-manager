import AppKit
import DownloadEngine
import SwiftUI

/// Details of the selected download, including a map of its byte ranges.
struct DetailsPanel: View {
    @Environment(AppState.self) private var app

    var body: some View {
        let selected = app.selectedItems
        Group {
            if selected.count == 1, let item = selected.first {
                details(item)
            } else {
                ContentUnavailableView(selected.isEmpty ? String(localized: "No Selection") : String(localized: "\(selected.count) Downloads Selected"),
                                       systemImage: "info.circle")
            }
        }
    }

    private func details(_ item: DownloadItem) -> some View {
        let speed = app.center.speeds[item.id] ?? 0
        return Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.displayName).font(.headline).textSelection(.enabled)
                    StatusText(item: item).font(.subheadline)
                    if let error = item.errorMessage {
                        Text(error).font(.caption).foregroundStyle(item.status == .failed ? .red : .secondary)
                    }
                }
                if item.totalBytes != nil || item.receivedBytes > 0 {
                    SegmentMap(item: item).frame(height: 14)
                    LabeledContent("Downloaded", value: Format.size(item))
                }
            }
            Section("Transfer") {
                if item.status == .downloading {
                    LabeledContent("Speed", value: Format.speed(speed))
                    LabeledContent("Connections", value: String(localized: "\(app.center.connections[item.id] ?? 0) of \(item.maxConnections)"))
                    if let total = item.totalBytes, speed > 0 {
                        LabeledContent("Time left", value: Format.eta(Double(total - item.receivedBytes) / speed))
                    }
                }
                LabeledContent("Resumable") {
                    Text(item.server.map { $0.acceptsRanges ? String(localized: "Yes") : String(localized: "No: this server sends the file in one piece") } ?? String(localized: "Not known yet"))
                }
                if !item.segments.isEmpty {
                    LabeledContent("Ranges", value: "\(item.segments.count)")
                }
            }
            Section("File") {
                LabeledContent("Address") {
                    Text(item.url.absoluteString).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                }
                if let referrer = item.referrer {
                    LabeledContent("From page") { Text(referrer).lineLimit(2).truncationMode(.middle).textSelection(.enabled) }
                }
                LabeledContent("Folder") {
                    Button(item.folder.lastPathComponent) { app.reveal([item]) }.buttonStyle(.link)
                }
                if let category = app.center.categories.first(where: { $0.id == item.categoryID }) {
                    LabeledContent("Category", value: category.name)
                }
                LabeledContent("Added") { Text(item.dateAdded, format: .dateTime) }
                if let done = item.dateCompleted { LabeledContent("Finished") { Text(done, format: .dateTime) } }
                if !item.note.isEmpty { LabeledContent("Note", value: item.note) }
            }
        }
        .formStyle(.grouped)
    }
}

/// The file as a bar: each range's received part filled, so parallel connections are visible.
struct SegmentMap: View {
    let item: DownloadItem

    var body: some View {
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(.secondary.opacity(0.18)))
            let fill: Color = item.status == .failed ? .red : (item.status == .completed ? .green : .accentColor)
            if let total = item.totalBytes, total > 0, !item.segments.isEmpty {
                for s in item.segments where s.received > 0 {
                    let x = CGFloat(Double(s.start) / Double(total)) * size.width
                    let w = max(1, CGFloat(Double(s.received) / Double(total)) * size.width)
                    context.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)), with: .color(fill))
                }
                for s in item.segments.dropFirst() {
                    let x = CGFloat(Double(s.start) / Double(total)) * size.width
                    context.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(.primary.opacity(0.25)))
                }
            } else if let p = item.progress {
                context.fill(Path(CGRect(x: 0, y: 0, width: size.width * p, height: size.height)), with: .color(fill))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .accessibilityLabel("Downloaded parts of the file")
        .accessibilityValue(item.progress.map { String(localized: "\(Int($0 * 100)) percent") } ?? "")
    }
}

/// Add one link, or a numbered/lettered series from a pattern.
struct AddDownloadSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let request: AddRequest

    @Local private var mode = 0
    @Local private var address = ""
    @Local private var fileName = ""
    @Local private var categoryID = "auto"
    @Local private var folder: URL?
    @Local private var note = ""
    @Local private var useLetters = false
    @Local private var from = 1
    @Local private var to = 10
    @Local private var width = 1
    @Local private var fromLetter = "a"
    @Local private var toLetter = "z"
    @Local private var loaded = false
    @Local private var queueID = DownloadQueue.mainID
    @Local private var startQueueNow = false
    @Local private var user = ""
    @Local private var password = ""
    @Local private var showLogin = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Download").font(.title3.bold())
            Picker("", selection: $mode) {
                Text("One Link").tag(0)
                Text("Series of Links").tag(1)
                Text("Video").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Form {
                if mode == 2 {
                    TextField("Address", text: $address, prompt: Text("Video page, or an .m3u8 / .mpd stream"))
                    Text("A page on YouTube or another video site, or a stream address. You pick the quality next.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if mode == 0 {
                    HStack { TextField("Address", text: $address, prompt: Text("https://example.com/file.zip")); recentAddressMenu }
                    TextField("File name", text: $fileName, prompt: Text("Use the server's name"))
                } else {
                    HStack { TextField("Pattern", text: $address, prompt: Text("https://example.com/photo*.jpg")); recentAddressMenu }
                    Text("Put one * where the number or letter goes.").font(.caption).foregroundStyle(.secondary)
                    Picker("Replace * with", selection: $useLetters) {
                        Text("Numbers").tag(false)
                        Text("Letters").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    if useLetters {
                        HStack {
                            TextField("From", text: $fromLetter).frame(width: 90)
                            TextField("To", text: $toLetter).frame(width: 90)
                        }
                    } else {
                        HStack {
                            TextField("From", value: $from, format: .number).frame(width: 110)
                            TextField("To", value: $to, format: .number).frame(width: 110)
                            Stepper("Digits: \(width)", value: $width, in: 1...8)
                        }
                    }
                    Text(batchPreview).font(.caption).foregroundStyle(batchURLs == nil ? .red : .secondary)
                }
                if mode != 2 {
                    Picker("Category", selection: $categoryID) {
                        Text("Automatic").tag("auto")
                        ForEach(app.center.categories) { Text($0.name).tag($0.id) }
                    }
                }
                LabeledContent("Save to") {
                    HStack {
                        Text((folder ?? defaultFolder).path).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                        Button("Choose…", action: chooseFolder)
                        RecentFoldersMenu { folder = $0 }
                    }
                }
                if mode != 2 {
                    TextField("Description", text: $note, prompt: Text("Optional"))
                    QueuePicker(queueID: $queueID, startQueue: $startQueueNow)
                    DisclosureGroup("Login", isExpanded: $showLogin) {
                        TextField("User name", text: $user)
                        SecureField("Password", text: $password)
                        Text("Given when the server asks for a login. The password is kept in the Keychain, not in the list.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if mode == 2 {
                    Button("Continue") { add(start: true) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(singleURL == nil)
                } else {
                    Button("Download Later") { add(start: false) }
                        .disabled(mode == 1 ? (batchURLs?.isEmpty ?? true) : singleURL == nil)
                        .help("Add to the list, paused")
                    Button(mode == 0 ? String(localized: "Start Download") : String(localized: "Start \(batchURLs?.count ?? 0) Downloads")) { add(start: true) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(mode == 1 ? (batchURLs?.isEmpty ?? true) : singleURL == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 540)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            address = request.url
            if app.center.queue(app.lastQueueID) != nil { queueID = app.lastQueueID }
            if address.contains("*") { mode = 1 }
        }
    }

    private var category: DownloadEngine.Category? { app.center.categories.first { $0.id == categoryID } }
    private var defaultFolder: URL { app.center.folder(for: category) }

    private var singleURL: URL? {
        let s = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: s), DownloadItem.schemes.contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }

    private var batchURLs: [URL]? {
        let pattern = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let range: BatchPattern.Range
        if useLetters {
            guard let a = fromLetter.first, let b = toLetter.first, fromLetter.count == 1, toLetter.count == 1 else { return nil }
            range = .letters(from: a, to: b)
        } else {
            range = .numbers(from: from, to: to, width: width)
        }
        return try? BatchPattern.expand(pattern, range)
    }

    private var batchPreview: String {
        let pattern = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if pattern.filter({ $0 == "*" }).count != 1 { return String(localized: "The pattern needs exactly one *.") }
        guard let urls = batchURLs, let first = urls.first, let last = urls.last else {
            return String(localized: "Check the range: up to \(BatchPattern.limit) web addresses, from ≤ to.")
        }
        return urls.count == 1 ? first.lastPathComponent
            : String(localized: "\(urls.count) files: \(first.lastPathComponent) … \(last.lastPathComponent)")
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder ?? defaultFolder
        if panel.runModal() == .OK { folder = panel.url }
    }

    private func add(start startNow: Bool) {
        let cat = categoryID == "auto" ? nil : categoryID
        let streamSource = singleURL.map { MediaResolver.source(for: $0) }
        if let url = singleURL, mode == 2 || (mode == 0 && streamSource != .extractor) {
            // A video page, or a playlist/manifest typed as one link: pick the quality first.
            dismiss()
            let source = mode == 2 ? (streamSource ?? .extractor) : streamSource!
            app.showMedia(MediaRequest(source: source, address: url, referrer: request.referrer, folder: folder))
            return
        }
        app.noteAddress(address)
        if folder != nil { app.noteFolder(folder) }
        if mode == 0, let url = singleURL.map(withLogin) {
            let id = app.center.add(url: url, fileName: fileName, folder: folder, categoryID: cat, referrer: request.referrer,
                                    note: note, queueID: queueID, start: startNow)
            if startNow { app.showProgress(id) }
        } else if let urls = batchURLs {
            for url in urls.map(withLogin) { app.center.add(url: url, folder: folder, categoryID: cat, note: note, queueID: queueID, start: startNow) }
        }
        app.lastQueueID = queueID
        if !startNow, startQueueNow, queueID != DownloadQueue.mainID { app.center.startQueue(queueID) }
        dismiss()
    }

    /// The login typed in goes into the address (user:password@); the list takes it out again and keeps the
    /// password in the Keychain, where the download finds it when the server asks.
    private func withLogin(_ url: URL) -> URL {
        let name = user.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty || !password.isEmpty, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.user = name
        parts.password = password.isEmpty ? nil : password
        return parts.url ?? url
    }

    private var recentAddressMenu: some View {
        Menu {
            ForEach(app.recentAddresses, id: \.self) { text in
                Button(text.count > 90 ? String(text.prefix(87)) + "…" : text) { address = text }
            }
            if app.recentAddresses.isEmpty { Text("No earlier addresses") } else {
                Divider()
                Button("Clear Menu") { app.recentAddresses = [] }
            }
        } label: {
            Image(systemName: "clock.arrow.circlepath")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Addresses added before")
    }
}

struct SettingsView: View {
    @Environment(AppState.self) private var app
    /// Opens on the tab scripts/dev/preview-windows.sh asks for ("settings-browsers"…), else the first.
    @Local private var tab = ["general", "connections", "proxy", "categories", "downloads", "logins", "video", "browsers"]
        .firstIndex(of: String((ProcessInfo.processInfo.environment["APP_PREVIEW_WINDOW"] ?? "").dropFirst("settings-".count))) ?? 0

    var body: some View {
        @Bindable var app = app
        TabView(selection: $tab) {
            Form {
                LabeledContent("Download folder") {
                    HStack {
                        Text(app.downloadFolder.path).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                        Button("Choose…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.canCreateDirectories = true
                            panel.directoryURL = app.downloadFolder
                            if panel.runModal() == .OK, let url = panel.url { app.downloadFolder = url }
                        }
                    }
                }
                Toggle("Sort files into a folder per category", isOn: $app.useCategoryFolders)
                Toggle("Notify when a download finishes or fails", isOn: $app.notifyWhenDone)
                Toggle("Offer to download file links copied to the clipboard", isOn: $app.watchClipboard)
                GeneralExtrasSettings()
            }
            .settingsPage()
            .tabItem { Label("General", systemImage: "gearshape") }.tag(0)

            Form {
                ConnectionCountSettings()
                SpeedLimitSettings()
                QuotaSettings()
            }
            .settingsPage()
            .tabItem { Label("Connections", systemImage: "network") }.tag(1)

            Form {
                ProxySettingsSection()
            }
            .settingsPage()
            .tabItem { Label("Proxy", systemImage: "point.3.connected.trianglepath.dotted") }.tag(2)

            CategorySettings()
                .frame(width: 600)
                .frame(minHeight: 500)
                .tabItem { Label("Categories", systemImage: "folder") }.tag(3)

            DownloadSettings()
                .settingsPage()
                .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }.tag(4)

            LoginSettings()
                .frame(width: 600, height: 500)
                .tabItem { Label("Logins", systemImage: "person.badge.key") }.tag(5)

            VideoSettings()
                .settingsPage()
                .tabItem { Label("Video", systemImage: "film") }.tag(6)

            BrowserSettings()
                .settingsPage()
                .tabItem { Label("Browsers", systemImage: "globe") }.tag(7)
        }
    }
}

extension View {
    /// A Settings tab that is as tall as its content, so the window grows or shrinks per tab. On a screen too short
    /// for it, the tab stops at the screen's height and scrolls, so no row is ever out of reach (tabs with a list
    /// keep a fixed size; only the list scrolls).
    func settingsPage() -> some View { ScreenHighForm(content: self, width: 600, reserved: 100) }

    /// A grouped form as tall as its content, up to the screen's usable height less `reserved` (the window's title
    /// bar and anything else around the form); taller than that, it scrolls, so no row is ever out of reach.
    func screenHighForm(reserved: CGFloat) -> some View { ScreenHighForm(content: self, width: nil, reserved: reserved) }
}

/// See `screenHighForm`. The form is laid out at its full height inside a scroll view and measured; the scroll view
/// is that tall, up to the limit.
private struct ScreenHighForm<Content: View>: View {
    let content: Content
    let width: CGFloat?
    let reserved: CGFloat
    @Local private var height: CGFloat = 0

    private var limit: CGFloat { max(300, ((NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.height ?? 800) - reserved) }

    var body: some View {
        ScrollView(.vertical) {
            content
                .formStyle(.grouped)
                .scrollDisabled(true)
                .frame(width: width)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: width, height: height > 0 ? min(height, limit) : nil)
    }
}

/// Settings › Categories: add, rename and remove categories; each one's file types, sites and folder.
private struct CategorySettings: View {
    @Environment(AppState.self) private var app
    @Local private var selection: String?
    @Local private var removing: DownloadEngine.Category?
    @Local private var restoring = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(app.center.categories) { category in
                        Label(category.name, systemImage: category.symbol).tag(category.id)
                    }
                    .onMove { from, to in app.center.categories.move(fromOffsets: from, toOffset: to) }
                }
                Divider()
                HStack(spacing: 0) {
                    Button { selection = app.center.addCategory(named: String(localized: "New Category")) } label: { Image(systemName: "plus").frame(width: 24, height: 20) }
                        .help("Add a category")
                    Button { removing = app.center.categories.first { $0.id == selection } } label: { Image(systemName: "minus").frame(width: 24, height: 20) }
                        .disabled(selection == nil)
                        .help("Remove the selected category")
                    Spacer()
                    Menu { Button("Restore Default Categories…") { restoring = true } } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize()
                }
                .buttonStyle(.borderless)
                .padding(6)
            }
            .frame(width: 180)
            Divider()
            if let id = selection, app.center.categories.contains(where: { $0.id == id }) {
                CategoryEditor(id: id).id(id)
            } else {
                ContentUnavailableView("No Category Selected", systemImage: "folder",
                                       description: Text("Files are sorted by their type, or by the site they come from. Order matters: the first match wins."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { if selection == nil { selection = app.center.categories.first?.id } }
        .alert("Remove the category “\(removing?.name ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                if let id = removing?.id {
                    app.center.removeCategory(id)
                    if app.filter == .category(id) { app.filter = .all }
                    selection = app.center.categories.first?.id
                }
                removing = nil
            }
            Button("Cancel", role: .cancel) { removing = nil }
        } message: {
            Text("Its downloads are sorted into the other categories. No files are moved or deleted.")
        }
        .alert("Restore the default categories?", isPresented: $restoring) {
            Button("Restore", role: .destructive) {
                app.center.restoreDefaultCategories()
                if case .category(let id) = app.filter, !app.center.categories.contains(where: { $0.id == id }) { app.filter = .all }
                selection = app.center.categories.first?.id
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The built-in categories come back with their usual file types and folders; categories you added are removed. No files are moved.")
        }
    }
}

/// A settings row for a comma-separated list that can grow long (file types, sites): it wraps onto more lines
/// instead of being cut off, keeps a gap from its label (a long list otherwise ran right up to it), and goes under
/// the label when the row is too narrow for both.
private struct ListField: View {
    let title: LocalizedStringKey
    let prompt: LocalizedStringKey
    @Binding var text: String

    var body: some View {
        LabeledContent(title) {
            TextField(title, text: $text, prompt: Text(prompt), axis: .vertical)
                .labelsHidden()
                .lineLimit(1...5)
                .multilineTextAlignment(.trailing)
                .padding(.leading, 24)
        }
    }
}

struct CategoryEditor: View {
    @Environment(AppState.self) private var app
    let id: String

    static let symbols = ["folder", "archivebox", "doc.text", "music.note", "app.badge", "film", "photo", "book", "gamecontroller",
                          "graduationcap", "briefcase", "hammer", "globe", "star", "heart", "tray", "shippingbox", "cpu", "paintpalette", "mic"]

    private var index: Int? { app.center.categories.firstIndex { $0.id == id } }

    private func binding<T>(_ path: WritableKeyPath<DownloadEngine.Category, T>, _ fallback: T) -> Binding<T> {
        Binding(get: { index.map { app.center.categories[$0][keyPath: path] } ?? fallback },
                set: { value in if let i = index { app.center.categories[i][keyPath: path] = value } })
    }

    private static func list(_ text: String, lowercase: Bool = true) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            .map { lowercase ? $0.lowercased() : $0 }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        let category = index.map { app.center.categories[$0] }
        Form {
            Section {
                TextField("Name", text: binding(\.name, ""))
                Picker("Symbol", selection: binding(\.symbol, "folder")) {
                    ForEach(Self.symbols, id: \.self) { Label($0, systemImage: $0).labelStyle(.iconOnly).tag($0) }
                }
            }
            Section {
                ListField(title: "File types", prompt: "zip, dmg", text: Binding(
                    get: { category?.extensions.joined(separator: ", ") ?? "" },
                    set: { if let i = index { app.center.categories[i].extensions = Self.list($0) } }))
                ListField(title: "Sites", prompt: "example.com, *.example.org/videos/*", text: Binding(
                    get: { category?.sites?.joined(separator: ", ") ?? "" },
                    set: { text in if let i = index { let l = Self.list(text); app.center.categories[i].sites = l.isEmpty ? nil : l } }))
            } footer: {
                Text("Files from these sites belong here whatever their type. A plain name covers the site and its subdomains.")
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Folder") {
                    HStack {
                        Text(category.map { app.center.folder(for: $0).path } ?? "").lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                        Button("Choose…") { chooseFolder() }
                        if category?.folder != nil {
                            Button("Default") { if let i = index { app.center.categories[i].folder = nil } }
                                .help("Back to the download folder (or its subfolder for this category, if that's on in General)")
                        }
                    }
                }
                Toggle("Remember the last folder chosen for this category", isOn: Binding(
                    get: { category?.rememberLastFolder == true },
                    set: { on in if let i = index { app.center.categories[i].rememberLastFolder = on ? true : nil } }))
            } footer: {
                Text("When on, picking another folder for one of its files in the start window makes that its folder.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Button("Sort Existing Downloads Again") { app.center.recategorize() }
                    .help("Applies the categories' file types and sites to every download in the list")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func chooseFolder() {
        guard let i = index else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = app.center.folder(for: app.center.categories[i])
        if panel.runModal() == .OK, let url = panel.url { app.center.categories[i].folder = url }
    }
}

/// The menu-bar item's menu.
struct MenuBarMenu: View {
    @Environment(AppState.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var app = app
        let active = app.center.items.filter { $0.status == .downloading }
        if active.isEmpty {
            Text("No active downloads")
        } else {
            Text("\(active.count) downloading · \(Format.speed(app.center.totalSpeed))")
            ForEach(active.prefix(6)) { item in
                Text("\(item.displayName) — \(item.progress.map { "\(Int($0 * 100))%" } ?? Format.size(item))")
            }
        }
        Divider()
        Button("Add Download…") { showMain(); app.beginAdd() }
        Button("Pause All") { app.center.pauseAll() }.disabled(!app.center.items.contains { $0.status.isActive })
        Button("Resume All") { app.resumeAll() }
            .disabled(!app.center.items.contains { $0.status == .paused || $0.status == .failed })
        Toggle("Limit Speed (\(app.limitKBps) KB/s)", isOn: $app.limitEnabled)
        Button("Show Download Windows") { app.showAllProgressWindows() }
            .disabled(!app.center.items.contains { $0.status.isActive })
        Divider()
        Button("Open \(AppInfo.name)") { showMain() }
        Button("Quit \(AppInfo.name)") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    private func showMain() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Menu-bar label: an arrow, plus the total speed while downloading.
struct MenuBarLabel: View {
    @Environment(AppState.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if app.center.activeCount > 0 {
                Label(Format.speed(app.center.totalSpeed), systemImage: "arrow.down.circle.fill").labelStyle(.titleAndIcon)
            } else {
                Image(systemName: "arrow.down.circle")
            }
        }
        // The menu-bar item always exists, so it opens windows when something needs the user.
        .onChange(of: app.windowRequests) {
            let windows = app.pendingWindows
            app.pendingWindows = []
            for window in windows {
                switch window {
                case .main:
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                case .start(let id): openWindow(id: "start", value: id)
                case .progress(let id, _): openWindow(id: "progress", value: id)
                case .complete(let id): openWindow(id: "complete", value: id)
                case .power: openWindow(id: "power")
                case .properties(let id):
                    openWindow(id: "properties", value: id)
                    NSApp.activate(ignoringOtherApps: true)
                case .dropTarget:
                    openWindow(id: "dropTarget")
                case .help:
                    openWindow(id: "help")
                    NSApp.activate(ignoringOtherApps: true)
                case .playlist(let id):
                    openWindow(id: "playlist", value: id)
                case .grabber(let id):
                    openWindow(id: "grabber", value: id)
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
    }
}

/// Whether the speed limit for all downloads is on when the app opens.
enum LimitAtLaunch: String, CaseIterable, Identifiable {
    case asLeft, on, off
    var id: String { rawValue }
    var title: String {
        switch self {
        case .asLeft: String(localized: "As it was when the app quit")
        case .on: String(localized: "Always on")
        case .off: String(localized: "Always off")
        }
    }
}

/// Settings › Connections › Speed Limit.
struct SpeedLimitSettings: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        Section("Speed Limit") {
            Toggle("Limit the speed of all downloads", isOn: $app.limitEnabled)
            Stepper("Maximum for all downloads: \(app.limitKBps) KB/s", value: $app.limitKBps, in: 16...1_000_000, step: 64)
                .disabled(!app.limitEnabled)
            Picker("When the app opens, the limit is", selection: $app.limitAtLaunch) {
                ForEach(LimitAtLaunch.allCases) { Text($0.title).tag($0) }
            }
            Stepper("A single download's limit starts at \(app.perDownloadLimitKBps) KB/s",
                    value: $app.perDownloadLimitKBps, in: 1...1_000_000, step: 64)
            Toggle("Show a speed limit switch on each download's window", isOn: $app.showLimitInWindow)
            Text("Each download's window also has a Speed Limit tab, for a limit on that download only. When both limits apply, the lower one wins.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// How fast the internet connection is, as a quick way to pick the number of connections per download.
enum ConnectionSpeed: Int, CaseIterable, Identifiable {
    case slow = 2, medium = 4, fast = 8, veryFast = 16
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .slow: String(localized: "Slow (mobile or under 5 Mbps)")
        case .medium: String(localized: "Medium (5–50 Mbps)")
        case .fast: String(localized: "Fast (50–300 Mbps)")
        case .veryFast: String(localized: "Very fast (fibre, over 300 Mbps)")
        }
    }
}

/// Settings › Connections: connections per download, per-site exceptions, downloads at once.
struct ConnectionCountSettings: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        Section("Connections") {
            Picker("Your connection", selection: Binding(
                get: { ConnectionSpeed(rawValue: app.connectionsPerDownload)?.rawValue ?? 0 },
                set: { if $0 > 0 { app.connectionsPerDownload = $0 } })) {
                ForEach(ConnectionSpeed.allCases) { Text($0.title).tag($0.rawValue) }
                if ConnectionSpeed(rawValue: app.connectionsPerDownload) == nil { Text("Custom").tag(0) }
            }
            Stepper("Connections per download: \(app.connectionsPerDownload)", value: $app.connectionsPerDownload, in: 1...16)
            Text("More connections can speed up big files on fast lines. Some servers allow only one or two.")
                .font(.caption).foregroundStyle(.secondary)
            Stepper("Downloads at the same time: \(app.simultaneousDownloads)", value: $app.simultaneousDownloads, in: 1...10)
        }
        Section("Fewer or More Connections for Some Sites") {
            if app.serverRules.isEmpty {
                Text("None. Add a site that refuses or slows down many connections.").foregroundStyle(.secondary)
            }
            ForEach($app.serverRules) { $rule in
                HStack {
                    TextField("Site", text: $rule.site, prompt: Text("example.com"))
                    Stepper("\(rule.maxConnections) connections", value: $rule.maxConnections, in: 1...16)
                        .fixedSize()
                    Button {
                        app.serverRules.removeAll { $0.id == rule.id }
                    } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove this site")
                }
            }
            Button("Add Site") { app.serverRules.append(ServerConnectionRule(site: "", maxConnections: 1)) }
            Text("A site covers its subdomains. Applies to downloads from it, including ones already in the list when they start again.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
