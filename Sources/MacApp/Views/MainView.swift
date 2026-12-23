import BrowserBridge
import DownloadEngine
import SwiftUI

struct MainView: View {
    @Environment(AppState.self) private var app
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 180, ideal: 210, max: 280)
        } detail: {
            DownloadTable()
                .inspector(isPresented: $app.showInspector) {
                    DetailsPanel()
                        .inspectorColumnWidth(min: 260, ideal: 300, max: 420)
                }
        }
        .toolbar(id: "main") { MainToolbar() }
        // scripts/dev/preview-windows.sh settings-<tab>: the real Settings window.
        .onChange(of: app.previewSettingsRequests) { openSettings() }
        .sheet(item: $app.addRequest) { request in
            AddDownloadSheet(request: request)
        }
        .background {
            Color.clear.sheet(item: $app.queueEditor) { request in QueueSheet(request: request) }
        }
        .background {
            Color.clear.sheet(item: $app.loginRequest) { request in LoginPrompt(request: request) }
        }
        .background {
            Color.clear.sheet(item: $app.categoryEditor) { request in
                VStack(spacing: 0) {
                    CategoryEditor(id: request.categoryID)
                    Divider()
                    HStack {
                        Spacer()
                        Button("Done") { app.categoryEditor = nil }.keyboardShortcut(.defaultAction)
                    }
                    .padding(12)
                }
                .frame(width: 480, height: 540)
            }
        }
        .background {
            Color.clear.sheet(isPresented: Binding(get: { app.grabberScheduleEditor != nil }, set: { if !$0 { app.grabberScheduleEditor = nil } })) {
                if let id = app.grabberScheduleEditor { GrabberScheduleSheet(projectID: id) }
            }
        }
        .background {
            // A second sheet host, so a browser's link list can't collide with the Add sheet.
            Color.clear.sheet(item: $app.linkBatch, onDismiss: { app.showNextBatch() }) { batch in
                LinkPickerSheet(batch: batch)
            }
        }
        .background {
            Color.clear.sheet(item: $app.mediaRequest, onDismiss: { app.showNextMedia() }) { request in
                MediaSheet(request: request)
            }
        }
        .dropDestination(for: DroppedLinks.self) { drops, _ in app.acceptDropped(drops) }
        .modifier(RemoveConfirmation())
        .safeAreaInset(edge: .top) {
          VStack(spacing: 0) {
            QuotaBanner()
            if let target = app.refreshTarget {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.tint)
                    Text("Waiting for a new link for “\(target.fileName)”: click its download link on the page that opened.")
                        .lineLimit(2)
                    Spacer()
                    Button("Cancel") { app.refreshTarget = nil }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.bar)
            }
          }
        }
        .navigationTitle(app.filter.title(in: app.center))
        .searchable(text: $app.searchText, placement: .toolbar, prompt: "Find")
        .navigationSubtitle(subtitle)
    }

    private var subtitle: String {
        let active = app.center.activeCount
        guard active > 0 else { return String(localized: "\(app.listEntries.count) downloads") }
        return String(localized: "\(active) downloading · \(Format.speed(app.center.totalSpeed))")
    }
}

extension ListFilter {
    func title(categories: [DownloadEngine.Category]) -> String {
        if case .category(let id) = self { return categories.first { $0.id == id }?.name ?? String(localized: "Category") }
        return title
    }

    @MainActor func title(in center: DownloadCenter) -> String {
        if case .queue(let id) = self { return center.queue(id).map { String(localized: "\($0.name) queue") } ?? String(localized: "Queue") }
        return title(categories: center.categories)
    }
}

private struct Sidebar: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        let items = app.listEntries
        List(selection: Binding(get: { app.filter }, set: { if let f = $0 { app.filter = f } })) {
            Section("Downloads") {
                row(.all, "tray.full", items)
                row(.downloading, "arrow.down.circle", items)
                row(.unfinished, "clock.arrow.circlepath", items)
                row(.finished, "checkmark.circle", items)
            }
            Section("Categories") {
                ForEach(app.center.categories) { category in
                    row(.category(category.id), category.symbol, items, title: category.name)
                        .contextMenu {
                            Button("Edit Category…") { app.categoryEditor = CategoryEditRequest(categoryID: category.id) }
                            Button("Add Category…") { app.addCategory() }
                            Divider()
                            Button("Delete Category…") { app.deleteCategory(category.id) }
                        }
                }
                row(.uncategorized, "questionmark.folder", items)
                    .contextMenu { Button("Add Category…") { app.addCategory() } }
            }
            QueueSidebarSection()
            GrabberSidebarSection()
        }
        .listStyle(.sidebar)
    }

    private func row(_ filter: ListFilter, _ symbol: String, _ items: [DownloadItem], title: String? = nil) -> some View {
        let count = items.filter(filter.includes).count
        return Label(title ?? filter.title, systemImage: symbol)
            .badge(count)
            .tag(filter)
    }
}

/// One table row, flattened so every column can sort.
private struct Row: Identifiable {
    let item: DownloadItem
    let speed: Double
    var queueName = ""
    /// Set when the row is a playlist (its videos' totals).
    var playlist: GroupSummary?
    var note: String { item.note }
    var lastTry: Date { item.dateLastTry ?? .distantPast }
    var folderPath: String { item.folder.path }
    var referrer: String { item.referrer ?? "" }
    var address: String { item.url.absoluteString }
    var id: UUID { item.id }
    var name: String { item.displayName }
    var size: Int64 { playlist.map { $0.totalBytes ?? $0.receivedBytes } ?? item.totalBytes ?? item.receivedBytes }
    var progress: Double { playlist?.progress ?? item.progress ?? 0 }
    var statusOrder: Int {
        switch item.status {
        case .downloading: return 0
        case .queued: return 1
        case .paused: return 2
        case .failed: return 3
        case .completed: return 4
        }
    }
    var eta: Double {
        guard playlist == nil, let total = item.totalBytes, speed > 0 else { return .infinity }
        return Double(total - item.receivedBytes) / speed
    }
    var added: Date { item.dateAdded }
}

private struct DownloadTable: View {
    @Environment(AppState.self) private var app
    @Local private var sortOrder = [KeyPathComparator(\Row.added, order: .reverse)]
    @Local private var columns = TableColumnCustomization<Row>()
    @Local private var columnsLoaded = false

    var body: some View {
        @Bindable var app = app
        let queueNames = Dictionary(uniqueKeysWithValues: app.center.queues.map { ($0.id, $0.name) } + [(DownloadQueue.noneID, String(localized: "No Queue"))])
        let rows = app.listEntries.filter(app.filter.includes).filter(app.matchesSearch)
            .map { item -> Row in
                guard app.center.group(item.id) != nil else {
                    return Row(item: item, speed: app.center.speeds[item.id] ?? 0, queueName: queueNames[item.queueID] ?? "")
                }
                let speed = app.center.items(inGroup: item.id).reduce(0.0) { $0 + (app.center.speeds[$1.id] ?? 0) }
                return Row(item: item, speed: speed, queueName: "", playlist: app.center.summary(ofGroup: item.id))
            }
            .sorted(using: sortOrder)
        Table(rows, selection: $app.selection, sortOrder: $sortOrder, columnCustomization: $columns) {
            mainColumns
            extraColumns
        }
        // A fresh table after View › Reset List Columns, so widths go back to their defaults as well.
        .id(app.columnsReset)
        .font(app.listTextSize.font)
        .onAppear {
            guard !columnsLoaded else { return }
            columnsLoaded = true
            if let data = UserDefaults.standard.data(forKey: "tableColumns"),
               let saved = try? JSONDecoder().decode(TableColumnCustomization<Row>.self, from: data) { columns = saved }
        }
        .onChange(of: columns) { UserDefaults.standard.set(try? JSONEncoder().encode(columns), forKey: "tableColumns") }
        .onChange(of: app.columnsReset) {
            columns = TableColumnCustomization<Row>()
            UserDefaults.standard.removeObject(forKey: "tableColumns")
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if ids.isEmpty {
                Button("Reset Columns") { app.columnsReset += 1 }
            } else if ids.count == 1, let id = ids.first, let group = app.center.group(id) {
                PlaylistRowMenu(group: group)
            } else {
                RowMenu(ids: app.center.expand(ids))
            }
        } primaryAction: { ids in
            for id in ids {
                guard let group = app.center.group(id) else { continue }
                if let project = group.grabber?.projectID, app.grabberProjects.contains(where: { $0.id == project }) || app.grabberRuns[project] != nil {
                    app.openGrabberProject(project)
                } else {
                    app.open(.playlist(id))
                }
            }
            for item in app.center.items where ids.contains(item.id) {
                switch app.doubleClickAction {
                case .properties:
                    app.open(.properties(item.id))
                case .downloadWindow where item.status != .completed:
                    app.showProgress(item.id, always: true)
                default:
                    if item.status == .completed { app.openFile(item) } else { app.resume([item.id]) }
                }
            }
        }
        .onDeleteCommand { app.confirmRemove(app.selectedIDs) }
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView {
                    Label(app.center.items.isEmpty ? String(localized: "No Downloads Yet") : String(localized: "Nothing Here"), systemImage: "arrow.down.circle")
                } description: {
                    Text(app.center.items.isEmpty ? String(localized: "Add a download with ⌘N, paste a link, or drop a link on this window.")
                         : String(localized: "No downloads match this list."))
                } actions: {
                    if app.center.items.isEmpty { Button("Add Download…") { app.beginAdd() } }
                }
            }
        }
    }

    @TableColumnBuilder<Row, KeyPathComparator<Row>>
    private var mainColumns: some TableColumnContent<Row, KeyPathComparator<Row>> {

        TableColumn("Name", value: \.name) { row in
            HStack(spacing: 8) {
                if let playlist = row.playlist {
                    let grabber = app.center.group(row.id)?.grabber != nil
                    Image(systemName: grabber ? "globe" : "list.and.film").foregroundStyle(.tint).frame(width: 18, height: 18)
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                    Text(grabber ? String(localized: "\(playlist.total) files") : String(localized: "\(playlist.total) videos")).font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                } else {
                    Image(nsImage: NSWorkspace.shared.icon(for: .init(filenameExtension: (row.name as NSString).pathExtension) ?? .data))
                        .resizable().frame(width: 18, height: 18)
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                }
            }
            .help(row.playlist == nil ? "" : app.center.group(row.id)?.grabber != nil
                  ? String(localized: "Files from the site grabber. Double-click to see them.") : String(localized: "A playlist. Double-click to see its videos."))
        }
        .width(min: 160, ideal: 260)
        .customizationID("name")
        TableColumn("Size", value: \.size) { row in
            Text(row.playlist.map { p in p.receivedBytes > 0 || p.totalBytes != nil ? Format.bytes(p.totalBytes ?? p.receivedBytes) : "" }
                 ?? Format.size(row.item)).monospacedDigit().foregroundStyle(.secondary)
        }
        .width(min: 70, ideal: 120)
        .customizationID("size")
        TableColumn("Progress", value: \.progress) { row in
            if let playlist = row.playlist { PlaylistProgressCell(summary: playlist) } else { ProgressCell(item: row.item) }
        }
        .width(min: 100, ideal: 130)
        .customizationID("progress")
        TableColumn("Status", value: \.statusOrder) { row in
            if let playlist = row.playlist { PlaylistStatusText(summary: playlist) } else { StatusText(item: row.item) }
        }
        .width(min: 70, ideal: 90)
        .customizationID("status")
        TableColumn("Speed", value: \.speed) { row in
            Text(row.item.status == .downloading ? Format.speed(row.speed) : "").monospacedDigit()
        }
        .width(min: 60, ideal: 80)
        .customizationID("speed")
        TableColumn("Time Left", value: \.eta) { row in
            Text(row.item.status == .downloading && row.playlist == nil ? Format.eta(row.eta) : "").monospacedDigit().foregroundStyle(.secondary)
        }
        .width(min: 60, ideal: 80)
        .customizationID("eta")
        TableColumn("Added", value: \.added) { row in
            Text(row.added, format: .dateTime.day().month().hour().minute()).foregroundStyle(.secondary)
        }
        .width(min: 80, ideal: 110)
        .customizationID("added")

    }

    @TableColumnBuilder<Row, KeyPathComparator<Row>>
    private var extraColumns: some TableColumnContent<Row, KeyPathComparator<Row>> {
            TableColumn("Last Try", value: \.lastTry) { row in
            if let date = row.item.dateLastTry {
                Text(date, format: .dateTime.day().month().hour().minute()).foregroundStyle(.secondary)
            }
        }
        .width(min: 80, ideal: 110)
        .customizationID("lastTry")
        .defaultVisibility(.hidden)
        TableColumn("Description", value: \.note) { row in Text(row.note).lineLimit(1).foregroundStyle(.secondary) }
            .width(min: 80, ideal: 150)
            .customizationID("note")
            .defaultVisibility(.hidden)
        TableColumn("Queue", value: \.queueName) { row in Text(row.queueName).foregroundStyle(.secondary) }
            .width(min: 60, ideal: 90)
            .customizationID("queue")
            .defaultVisibility(.hidden)
        TableColumn("Save To", value: \.folderPath) { row in
            Text(row.folderPath).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
        }
        .width(min: 90, ideal: 180)
        .customizationID("folder")
        .defaultVisibility(.hidden)
        TableColumn("Address", value: \.address) { row in
            Text(row.address).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
        }
        .width(min: 90, ideal: 200)
        .customizationID("address")
        .defaultVisibility(.hidden)
        TableColumn("Referring Page", value: \.referrer) { row in
            Text(row.referrer).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
        }
        .width(min: 90, ideal: 200)
        .customizationID("referrer")
        .defaultVisibility(.hidden)
        
    }
}

private struct RowMenu: View {
    @Environment(AppState.self) private var app
    let ids: Set<UUID>

    var body: some View {
        let items = app.center.items.filter { ids.contains($0.id) }
        if items.count == 1, let item = items.first, item.status == .completed {
            Button("Open") { app.openFile(item) }
            let apps = app.appsToOpen(item)
            if !apps.isEmpty {
                Menu("Open With") {
                    ForEach(apps, id: \.self) { appURL in
                        Button(FileManager.default.displayName(atPath: appURL.path)) { app.open(item, with: appURL) }
                    }
                }
            }
        }
        Button("Show in Finder") { app.reveal(items) }
        Button("Copy Address") { app.copyAddresses(items) }
        if items.contains(where: { $0.status == .completed && $0.media == nil }) {
            Button("Check for a Newer Version") { app.checkForNewerVersions(items.filter { $0.media == nil }) }
        }
        if items.count == 1, let item = items.first {
            Button("Move or Rename…") { app.moveOrRename(item) }
            if item.status != .completed, item.media == nil {
                Button("Refresh Download Address…") { app.beginRefresh(item) }
            }
        }
        Menu("Move to Queue") {
            ForEach(app.center.queues) { queue in
                Button(queue.name) { app.center.moveToQueue(ids, queueID: queue.id) }
                    .disabled(items.allSatisfy { $0.queueID == queue.id })
            }
            Divider()
            Button("No Queue") { app.center.moveToQueue(ids, queueID: DownloadQueue.noneID) }
                .disabled(items.allSatisfy { $0.queueID == DownloadQueue.noneID })
                .help("Out of every queue: starting a queue never picks it up; it starts only when you resume it")
        }
        Button("Properties") { for item in items.prefix(5) { app.open(.properties(item.id)) } }
        Divider()
        if items.contains(where: { $0.status == .paused || $0.status == .failed }) {
            Button("Resume") { app.resume(ids) }
        }
        if items.contains(where: { $0.status.isActive }) {
            Button("Pause") { app.center.pause(ids) }
        }
        if items.count == 1, let item = items.first, item.status != .downloading {
            Button("Download Again from the Start") { app.restart(item.id) }
        }
        Divider()
        if items.contains(where: { $0.status != .completed }) {
            Button("Show Download Window") { for item in items { app.showProgress(item.id, always: true) } }
        }
        Divider()
        Button("Remove…") { app.confirmRemove(ids) }
    }
}

struct ProgressCell: View {
    let item: DownloadItem

    var body: some View {
        HStack(spacing: 6) {
            if let p = item.progress {
                ProgressView(value: p).progressViewStyle(.linear)
                    .tint(item.status == .failed ? .red : (item.status == .paused ? .secondary : .accentColor))
                Text(p, format: .percent.precision(.fractionLength(0))).monospacedDigit().font(.caption)
                    .frame(width: 34, alignment: .trailing)
            } else if item.status == .downloading {
                ProgressView().progressViewStyle(.linear)
            }
        }
    }
}

struct StatusText: View {
    let item: DownloadItem

    var body: some View {
        switch item.status {
        case .downloading: Text(item.media?.phase ?? String(localized: "Downloading")).lineLimit(1).help(item.media?.phase ?? "")
        case .queued: Text("Queued").foregroundStyle(.secondary)
        case .paused: Text("Paused").foregroundStyle(.secondary)
        case .completed: Text("Finished").foregroundStyle(.secondary)
        case .failed: Text("Failed").foregroundStyle(.red).help(item.errorMessage ?? "")
        }
    }
}

/// The main window's toolbar. Customizable: right-click it and choose Customize Toolbar.
private struct MainToolbar: CustomizableToolbarContent {
    @Environment(AppState.self) private var app

    var body: some CustomizableToolbarContent {
        @Bindable var app = app
        let selected = app.selectedItems
        ToolbarItem(id: "add", placement: .primaryAction) {
            Button { app.beginAdd() } label: { Label("Add Download", systemImage: "plus") }
                .help("Add a download (⌘N)")
        }
        ToolbarItem(id: "resume", placement: .primaryAction) {
            Button { app.resume(app.selectedIDs) } label: { Label("Resume", systemImage: "play.fill") }
                .disabled(!selected.contains { $0.status == .paused || $0.status == .failed })
                .help("Resume the selected downloads")
        }
        ToolbarItem(id: "pause", placement: .primaryAction) {
            Button { app.center.pause(app.selectedIDs) } label: { Label("Pause", systemImage: "pause.fill") }
                .disabled(!selected.contains { $0.status.isActive })
                .help("Pause the selected downloads")
        }
        ToolbarItem(id: "resumeAll", placement: .primaryAction, showsByDefault: false) {
            Button { app.resumeAll() } label: { Label("Resume All", systemImage: "play.square.stack") }
                .help("Resume every paused or failed download")
        }
        ToolbarItem(id: "pauseAll", placement: .primaryAction, showsByDefault: false) {
            Button { app.center.pauseAll() } label: { Label("Pause All", systemImage: "pause.rectangle") }
                .help("Pause every running download")
        }
        ToolbarItem(id: "remove", placement: .primaryAction) {
            Button { app.confirmRemove(app.selectedIDs) } label: { Label("Remove", systemImage: "minus.circle") }
                .disabled(selected.isEmpty)
                .help("Remove the selected downloads from the list")
        }
        ToolbarItem(id: "removeFinished", placement: .primaryAction, showsByDefault: false) {
            Button { app.confirmRemoveFinished() } label: { Label("Remove Finished", systemImage: "checkmark.circle.badge.xmark") }
                .help("Take finished downloads off the list (the files stay)")
        }
        ToolbarItem(id: "reveal", placement: .primaryAction) {
            Button { app.reveal(selected) } label: { Label("Show in Finder", systemImage: "magnifyingglass") }
                .disabled(selected.isEmpty)
        }
        ToolbarItem(id: "properties", placement: .primaryAction, showsByDefault: false) {
            Button { app.showProperties(app.selection) } label: { Label("Properties", systemImage: "info.circle") }
                .disabled(app.selection.count != 1)
                .help("Name, folder, address and login of the selected download (⌘I)")
        }
        ToolbarItem(id: "queue", placement: .primaryAction) {
            if case .queue(let id) = app.filter, let queue = app.center.queue(id) {
                Button { app.toggleQueue(id) } label: {
                    Label(queue.isRunning == true ? String(localized: "Stop Queue") : String(localized: "Start Queue"),
                          systemImage: queue.isRunning == true ? "stop.circle" : "play.circle")
                }
                .help(queue.isRunning == true ? String(localized: "Stop the \(queue.name) queue") : String(localized: "Start the \(queue.name) queue"))
            } else {
                Menu {
                    ForEach(app.center.queues) { queue in
                        Button(queue.isRunning == true ? String(localized: "Stop “\(queue.name)”") : String(localized: "Start “\(queue.name)”")) { app.toggleQueue(queue.id) }
                    }
                } label: { Label("Queues", systemImage: "play.circle") }
                .help("Start or stop a queue")
            }
        }
        ToolbarItem(id: "queueSettings", placement: .primaryAction) {
            let current: String = { if case .queue(let id) = app.filter { return id }; return DownloadQueue.mainID }()
            Menu {
                ForEach(app.center.queues) { queue in Button(queue.name) { app.editQueue(queue.id) } }
                Divider()
                Button("New Queue…") { app.newQueue() }
            } label: { Label("Queue Settings", systemImage: "calendar.badge.clock") } primaryAction: { app.editQueue(current) }
            .help("Schedule and settings of the “\(app.center.queue(current)?.name ?? "")” queue (click and hold for the others)")
        }
        ToolbarItem(id: "settings", placement: .primaryAction, showsByDefault: false) {
            SettingsLink { Label("Settings", systemImage: "gearshape") }.help("\(AppInfo.name) settings")
        }
        ToolbarItem(id: "grabber", placement: .primaryAction, showsByDefault: false) {
            Button { app.newGrabberProject() } label: { Label("Site Grabber", systemImage: "square.stack.3d.down.right") }
                .help("New site grabber project (⇧⌘G)")
        }
        ToolbarItem(id: "help", placement: .primaryAction, showsByDefault: false) {
            Button { app.showHelp() } label: { Label("Help", systemImage: "questionmark.circle") }
        }
        ToolbarItem(id: "limit", placement: .primaryAction) {
            Toggle(isOn: $app.limitEnabled) { Label("Speed Limit", systemImage: "gauge.with.dots.needle.33percent") }
                .help(app.limitEnabled ? String(localized: "Speed limit on: \(app.limitKBps) KB/s") : String(localized: "Speed limit off"))
        }
        ToolbarItem(id: "dropTarget", placement: .primaryAction, showsByDefault: false) {
            Button { app.open(.dropTarget) } label: { Label("Drop Target", systemImage: "tray.and.arrow.down") }
                .help("A small floating window you can drop links on")
        }
        ToolbarItem(id: "details", placement: .primaryAction) {
            Button { app.showInspector.toggle() } label: { Label("Details", systemImage: "sidebar.trailing") }
                .help("Show or hide details")
        }
    }
}
