import AppKit
import DownloadEngine
import SwiftUI
import WebKit

// MARK: - Window

/// A site grabber project: four steps of settings, then what exploring found, with download buttons.
struct GrabberWindow: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID?

    var body: some View {
        if let id = projectID, let run = app.grabberRuns[id] {
            GrabberContent(run: run)
                .navigationTitle(run.project.name.isEmpty ? String(localized: "Site Grabber") : run.project.name)
                .onAppear { app.grabberWindowsOpen.insert(id) }
                .onDisappear {
                    app.grabberWindowsOpen.remove(id)
                    addOnClose(run)
                    offerToSave(run)
                }
        } else {
            ContentUnavailableView("This project isn't open", systemImage: "globe",
                                   description: Text("Open it again from the sidebar's Site Grabber section."))
                .frame(width: 420, height: 240)
                .onAppear { if projectID == nil { dismiss() } }
        }
    }

    /// Settings: the checked files go into the list, paused, when the window closes (ones already there are skipped).
    private func addOnClose(_ run: GrabberRun) {
        guard app.grabberAddOnClose, run.step == .results, !run.checked.isEmpty else { return }
        let queue = app.center.queue(app.lastQueueID) != nil ? app.lastQueueID : DownloadQueue.mainID
        let added = run.addCheckedToList(app: app, queueID: queue, start: false, onlyNew: true)
        if added > 0 {
            app.notify(title: String(localized: "Added \(added) files to the list"),
                       body: String(localized: "From “\(run.project.name)”, paused in “\(app.center.queue(queue)?.name ?? "")”."))
        }
    }

    /// Closing a project that has changes (or was never saved, but found something) offers to save it.
    private func offerToSave(_ run: GrabberRun) {
        guard run.hasUnsavedChanges, run.isSaved || !run.files.isEmpty else {
            if !run.isSaved, !run.exploring { app.grabberRuns[run.id] = nil }
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Save the project “\(run.project.name)”?")
        alert.informativeText = String(localized: "A saved project is listed in the sidebar under Site Grabber, where you can open it again, run it or schedule it.")
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Don't Save"))
        if alert.runModal() == .alertFirstButtonReturn {
            run.save(app: app)
        } else if !run.isSaved, !run.exploring {
            app.grabberRuns[run.id] = nil
        }
    }
}

private struct GrabberContent: View {
    @Environment(AppState.self) private var app
    @Bindable var run: GrabberRun

    var body: some View {
        VStack(spacing: 0) {
            StepBar(run: run)
            Divider()
            Group {
                switch run.step {
                case .start: StartPageStep(run: run)
                case .saveTo: SaveToStep(run: run)
                case .explore: ExploreStep(run: run)
                case .files: FilesStep(run: run)
                case .results: GrabberResults(run: run)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if run.step != .results {
                Divider()
                WizardButtons(run: run)
            }
        }
        .frame(minWidth: 760, minHeight: 520)
    }
}

private struct StepBar: View {
    @Environment(AppState.self) private var app
    @Bindable var run: GrabberRun

    var body: some View {
        HStack(spacing: 4) {
            ForEach(GrabberRun.Step.allCases, id: \.self) { step in
                if step != .start { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                Button {
                    guard canGo(to: step) else { return }
                    if let url = GrabberRules.startURL(from: run.address) { run.project.rules.startURL = url }
                    run.step = step
                } label: {
                    Text(step == .results ? step.title : "\(step.rawValue + 1). \(step.title)")
                        .fontWeight(run.step == step ? .semibold : .regular)
                        .foregroundStyle(run.step == step ? Color.primary : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!canGo(to: step))
            }
            Spacer()
            HelpLink { app.showHelp(.grabber) }.controlSize(.small)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func canGo(to step: GrabberRun.Step) -> Bool {
        if run.exploring { return step == .results }
        if step == .results { return run.project.lastExplored != nil || !run.files.isEmpty }
        return step == .start || GrabberRules.startURL(from: run.address) != nil
    }
}

private struct WizardButtons: View {
    @Environment(AppState.self) private var app
    @Bindable var run: GrabberRun
    @Local private var templateName = ""
    @Local private var namingTemplate = false
    @Local private var scheduling = false

    var body: some View {
        HStack {
            if let problem = run.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).lineLimit(2)
            }
            Spacer()
            Button("Schedule…") {
                guard run.step != .start || acceptAddress() else { return }
                if !run.isSaved || run.hasUnsavedChanges { run.save(app: app) }
                scheduling = true
            }
            if !run.isSaved || run.hasUnsavedChanges {
                Button("Save Project") { if run.step != .start || acceptAddress() { run.save(app: app) } }
            }
            Button("Save as Template…") { templateName = run.project.name; namingTemplate = true }
            if run.step != .start {
                Button("Back") { run.step = GrabberRun.Step(rawValue: run.step.rawValue - 1) ?? .start }
            }
            if run.step == .files {
                Button("Explore") { begin(download: false) }
                Button("Explore and Download") { begin(download: true) }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Next") { next() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
        .sheet(isPresented: $scheduling) { GrabberScheduleSheet(projectID: run.id) }
        .alert("Save these settings as a template", isPresented: $namingTemplate) {
            TextField("Name", text: $templateName)
            Button("Save") { saveTemplate() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("New projects can start from it. The start page and folder aren't part of it.")
        }
    }

    private func next() {
        if run.step == .start, !acceptAddress() { return }
        run.problem = nil
        run.step = GrabberRun.Step(rawValue: run.step.rawValue + 1) ?? .files
    }

    private func acceptAddress() -> Bool {
        guard let url = GrabberRules.startURL(from: run.address) else {
            run.problem = String(localized: "Type the address of the page to start from, like example.com/docs/.")
            return false
        }
        defer { if run.folderFollowsName { run.project.saving.folder = app.grabberFolder(named: run.project.name) } }
        if url != run.project.rules.startURL {
            if run.project.name.isEmpty || run.project.name == String(localized: "New Project")
                || run.project.name == GrabberProject.suggestedName(for: run.project.rules.startURL) {
                run.project.name = GrabberProject.suggestedName(for: url)
            }
            run.project.rules.startURL = url
        }
        run.address = url.absoluteString
        return true
    }

    private func begin(download: Bool) {
        guard acceptAddress() else { run.step = .start; return }
        run.storeLogin(app: app)
        if run.project.manualLogin == true, !run.signedIn {
            run.problem = String(localized: "Sign in on the start page first (step 1), or turn off signing in on a web page.")
            return
        }
        run.explore(app: app, then: download)
    }

    private func saveTemplate() {
        let name = templateName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        var templates = app.grabberStore.templates().filter { $0.name != name }
        templates.append(SavedGrabberTemplate(name: name, rules: run.project.rules, saving: run.project.saving))
        do { try app.grabberStore.saveTemplates(templates); run.project.template = name } catch { run.problem = error.localizedDescription }
    }
}

// MARK: - Step 1: start page

private struct StartPageStep: View {
    @Environment(AppState.self) private var app
    @Bindable var run: GrabberRun
    @Local private var signingIn = false

    var body: some View {
        Form {
            Section {
                TextField("Start page", text: $run.address, prompt: Text("example.com/docs/"))
                TextField("Project name", text: $run.project.name)
                templatePicker
            } footer: {
                Text("A template only fills in the next steps; you can still change everything.").foregroundStyle(.secondary)
            }
            Section(String(localized: "Signing in", comment: "Section heading (a noun, not an action in progress): how the grabber signs in to the site")) {
                TextField("User name", text: $run.loginUser, prompt: Text("Only if the site asks for a password"))
                SecureField("Password", text: $run.loginPassword)
                Toggle("Sign in on a web page before exploring", isOn: Binding(
                    get: { run.project.manualLogin == true }, set: { run.project.manualLogin = $0 ? true : nil }))
                if run.project.manualLogin == true {
                    HStack {
                        Button(run.signedIn ? String(localized: "Sign In Again…") : String(localized: "Sign In…")) { signingIn = true }
                            .disabled(GrabberRules.startURL(from: run.address) == nil)
                        if run.signedIn { Label("Signed in", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    }
                }
                if let browser = run.signInBrowser {
                    Label(String(localized: "Using your sign-in from \(browser) (kept in memory only)"), systemImage: "person.crop.circle.badge.checkmark")
                        .foregroundStyle(.secondary)
                }
                TextField("Never open pages like", text: $run.project.rules.logoutPages)
            }
            .help("The password is kept in your Keychain. A web page sign-in lasts until you quit; nothing of it is saved.")
        }
        .formStyle(.grouped)
        .sheet(isPresented: $signingIn) { ManualLoginSheet(run: run) }
    }

    private var templatePicker: some View {
        let saved = app.grabberStore.templates()
        return Picker("Template", selection: Binding(get: { run.project.template ?? "custom" }, set: { apply($0, saved: saved) })) {
            ForEach(GrabberTemplate.builtIn) { t in Text(t.name).tag(t.id) }
            if !saved.isEmpty {
                Divider()
                ForEach(saved) { t in Text(t.name).tag(t.name) }
            }
        }
    }

    private func apply(_ id: String, saved: [SavedGrabberTemplate]) {
        if let t = GrabberTemplate.builtIn.first(where: { $0.id == id }) {
            t.apply(to: &run.project.rules, &run.project.saving)
        } else if let t = saved.first(where: { $0.name == id }) {
            t.apply(to: &run.project.rules, &run.project.saving)
        }
        run.project.template = id
    }
}

// MARK: - Step 2: save to

private struct SaveToStep: View {
    @Environment(AppState.self) private var app
    @Bindable var run: GrabberRun

    var body: some View {
        Form {
            Section {
                Picker("Put files", selection: $run.project.saving.layout) {
                    Text("In one folder, keeping the site's folders").tag(GrabberSaving.Layout.mirror)
                    Text("All in one folder").tag(GrabberSaving.Layout.oneFolder)
                    Text("Each in its category's folder").tag(GrabberSaving.Layout.byCategory)
                    Text("All in one category's folder").tag(GrabberSaving.Layout.oneCategory)
                }
                .pickerStyle(.radioGroup)
                if run.project.saving.layout == .oneCategory {
                    Picker("Category", selection: Binding(
                        get: { run.project.saving.categoryID ?? app.center.categories.first?.id ?? "" },
                        set: { run.project.saving.categoryID = $0 })) {
                        ForEach(app.center.categories) { Text($0.name).tag($0.id) }
                    }
                    .onAppear { if run.project.saving.categoryID == nil { run.project.saving.categoryID = app.center.categories.first?.id } }
                    if let category = app.center.categories.first(where: { $0.id == run.project.saving.categoryID }) {
                        Text(app.center.folder(for: category).path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    }
                } else if run.project.saving.layout != .byCategory {
                    LabeledContent("Folder") {
                        HStack {
                            Text(run.project.saving.folder.path).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                            Button("Choose…") { chooseFolder() }
                        }
                    }
                }
            } footer: {
                Text(run.project.saving.layout == .mirror
                     ? String(localized: "Files from other sites go into a folder named after that site.")
                     : String(localized: "Files with the same name are kept side by side, numbered.")).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Save the explored pages too, to read the site offline", isOn: $run.project.rules.includePagesAsFiles)
                Toggle("Point links in saved pages at the saved copies", isOn: $run.project.saving.convertLinks)
                    .disabled(!run.project.rules.includePagesAsFiles)
                Toggle("Replace files that are already there", isOn: $run.project.saving.overwrite)
                Stepper("Download \(run.project.saving.filesAtOnce) files at a time", value: $run.project.saving.filesAtOnce, in: 1...10)
            } footer: {
                Text("Replaced files go to the Trash. Links to files that weren't saved point at their web addresses.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = run.project.saving.folder
        if panel.runModal() == .OK, let url = panel.url {
            run.project.saving.folder = url
            run.folderFollowsName = false
        }
    }
}

// MARK: - Step 3: where to look

private struct ExploreStep: View {
    @Bindable var run: GrabberRun

    var body: some View {
        let rules = $run.project.rules
        Form {
            Section {
                Picker("Explore", selection: rules.wholeSite) {
                    Text("The whole site").tag(true)
                    Text("A number of link levels").tag(false)
                }
                .pickerStyle(.radioGroup)
                if !run.project.rules.wholeSite {
                    Stepper("\(run.project.rules.levelsThisSite) levels on this site", value: rules.levelsThisSite, in: 0...20)
                }
                Stepper("\(run.project.rules.levelsOtherSites) levels on other sites", value: rules.levelsOtherSites, in: 0...5)
                if run.project.rules.levelsOtherSites > 0 {
                    Text("Other sites can link to a great many pages; keep this low.").font(.caption).foregroundStyle(.orange)
                }
            } footer: {
                Text("Levels count pages only. With 0, only the start page is explored, but the files it links to are still listed.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Stay in the start page's folder", isOn: rules.noParentFolders)
                    .disabled(SiteScope(rules: run.project.rules).startFolder == "/")
                Toggle("Treat all sites of the main domain as this site", isOn: rules.allSitesInMainDomain)
                Toggle("Skip pages that open as popup windows", isOn: rules.ignorePopups)
                Toggle("Respect the site's robots.txt", isOn: rules.obeyRobots)
                TextField("Only explore pages like", text: rules.includePages, prompt: Text("Any page"))
                TextField("Don't explore pages like", text: rules.excludePages, prompt: Text("*/print/*,*?sort=*"))
            } footer: {
                Text("Separate patterns with commas; * stands for anything. Pages aren't run, so links that scripts build while the page runs aren't found (addresses written in scripts are).")
                    .foregroundStyle(.secondary)
            }
            Section {
                Stepper("Explore \(run.project.rules.pagesAtOnce) pages at a time", value: rules.pagesAtOnce, in: 1...10)
                Picker("Wait between requests to a site", selection: rules.politeDelay) {
                    Text("No wait").tag(0.0)
                    Text("¼ second").tag(0.25)
                    Text("½ second").tag(0.5)
                    Text("1 second").tag(1.0)
                    Text("2 seconds").tag(2.0)
                }
            } footer: {
                Text("Many pages at once with no wait can slow the site down for others, and some sites block it.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Step 4: which files

private struct FilesStep: View {
    @Environment(AppState.self) private var app
    @Bindable var run: GrabberRun
    @Local private var editingFilters = false

    var body: some View {
        let rules = $run.project.rules
        Form {
            Section {
                HStack {
                    TextField("File types", text: rules.fileTypes, prompt: Text("*"))
                    Menu("Add") {
                        ForEach(FileKinds.filters) { f in Button(f.name) { add(f.masks, to: \.fileTypes) } }
                        ownFilters(\.fileTypes)
                    }
                    .fixedSize()
                }
                HStack {
                    TextField("Except", text: rules.excludeFileTypes, prompt: Text("None"))
                    Menu("Add") {
                        ForEach(FileKinds.filters.dropFirst()) { f in Button(f.name) { add(f.masks, to: \.excludeFileTypes) } }
                        ownFilters(\.excludeFileTypes)
                    }
                    .fixedSize()
                }
                SizeField(title: "At least", bytes: rules.minSize)
                SizeField(title: "At most", bytes: rules.maxSize)
            } footer: {
                Text("Patterns like *.jpg,img*.png, separated by commas.").foregroundStyle(.secondary)
            }
            Section {
                Toggle("Only files on the explored site", isOn: rules.filesThisSiteOnly)
                Toggle("List a file once when the same name and size turn up in several places", isOn: rules.hideDuplicates)
                    .disabled(run.project.saving.layout == .mirror)
                Toggle("Ask servers for each file's size and type", isOn: rules.checkFiles)
                TextField("Only files at addresses like", text: rules.includeFiles, prompt: Text("Any address"))
                TextField("Not files at addresses like", text: rules.excludeFiles, prompt: Text("*/thumbs/*"))
            } footer: {
                Text(run.project.saving.layout == .mirror ? String(localized: "Duplicates are kept when the site's folders are kept.") : "")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $editingFilters) { GrabberFiltersSheet(current: run.project.rules.fileTypes) }
    }

    /// The user's own filters, and a way to edit them.
    @ViewBuilder private func ownFilters(_ field: WritableKeyPath<GrabberRules, String>) -> some View {
        Divider()
        ForEach(app.grabberFilters) { f in Button(f.name) { add(f.masks, to: field) } }
        Button("Edit Filters…") { editingFilters = true }
    }

    private func add(_ masks: String, to field: WritableKeyPath<GrabberRules, String>) {
        let current = run.project.rules[keyPath: field].trimmingCharacters(in: .whitespaces)
        run.project.rules[keyPath: field] = masks == "*" || current.isEmpty || current == "*" ? masks : current + "," + masks
    }
}

/// A size in KB or MB, stored in bytes; empty means no limit.
private struct SizeField: View {
    let title: LocalizedStringKey
    @Binding var bytes: Int64?
    @Local private var text = ""
    @Local private var unit: Int64 = 1_048_576

    var body: some View {
        LabeledContent(title) {
            HStack {
                TextField("", text: $text, prompt: Text("No limit")).frame(width: 90)
                    .onChange(of: text) { store() }
                Picker("", selection: $unit) {
                    Text("KB").tag(Int64(1024))
                    Text("MB").tag(Int64(1_048_576))
                    Text("GB").tag(Int64(1_073_741_824))
                }
                .labelsHidden().fixedSize()
                .onChange(of: unit) { store() }
            }
        }
        .onAppear(perform: load)
    }

    private func load() {
        guard let bytes else { text = ""; return }
        for u: Int64 in [1_073_741_824, 1_048_576, 1024] where bytes % u == 0 { unit = u; text = String(bytes / u); return }
        unit = 1024; text = String(bytes / 1024)
    }

    private func store() {
        let value = Double(text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces))
        bytes = value.map { Int64($0 * Double(unit)) }
    }
}

// MARK: - Results

private struct GrabberResults: View {
    @Environment(AppState.self) private var app
    @Bindable var run: GrabberRun

    /// Where the files go: the project's folder, or the chosen category's.
    private var shownFolder: URL { run.saveFolder(app: app) }
    @Local private var showing = Showing.files
    @Local private var matchingOnly = false
    @Local private var search = ""
    @Local private var selection = Set<String>()
    @Local private var sort = [KeyPathComparator(\FileRow.name)]
    @Local private var scheduling = false
    @Local private var properties: GrabberFile?

    enum Showing: String, CaseIterable {
        case files = "Files", folders = "Folders", thumbnails = "Thumbnails", pages = "Pages", siteMap = "Site Map"
        var title: String {
            switch self {
            case .files: return String(localized: "Files")
            case .folders: return String(localized: "Folders")
            case .thumbnails: return String(localized: "Thumbnails")
            case .pages: return String(localized: "Pages")
            case .siteMap: return String(localized: "Site Map")
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            switch showing {
            case .files: filesTable
            case .folders: GrabberFolderView(run: run, showProperties: { properties = $0 })
            case .thumbnails: GrabberThumbnails(run: run, showProperties: { properties = $0 })
            case .pages: pagesTable
            case .siteMap: GrabberSiteMap(run: run)
            }
            Divider()
            footer
        }
        .sheet(item: $properties) { file in GrabberFileProperties(run: run, file: file) }
    }

    // Header: what's happening, and the counts.
    private var header: some View {
        HStack(spacing: 12) {
            if run.exploring { ProgressView().controlSize(.small) }
            VStack(alignment: .leading, spacing: 2) {
                Text(headline).font(.headline)
                Text(statsLine)
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
            Picker("", selection: $showing) { ForEach(Showing.allCases, id: \.self) { Text($0.title) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            if run.exploring {
                Button("Stop") { run.stop() }
            }
            let downloading = run.activeDownloads(in: app.center).count
            if downloading > 0 {
                Button("Stop Downloads") { run.stopDownloads(app: app) }
                    .help("Pause the \(downloading) files this project is downloading; resume them from the list")
            }
            if !run.exploring {
                Menu("Explore Again") {
                    Button("Explore Only") { run.explore(app: app) }
                    Button("Explore and Download Matching Files") { run.explore(app: app, then: true) }
                    Button("Update: Download New and Changed Files") { run.explore(app: app, then: true, onlyChanged: true) }
                } primaryAction: { run.explore(app: app) }
                .fixedSize()
                Button("Settings") { run.step = .start }
                Button("Schedule…") { if !run.isSaved { run.save(app: app) }; scheduling = true }
            }
            if !run.isSaved || run.hasUnsavedChanges { Button("Save Project") { run.save(app: app) } }
        }
        .padding(12)
        .sheet(isPresented: $scheduling) { GrabberScheduleSheet(projectID: run.id) }
    }

    private var statsLine: String {
        var parts = [String(localized: "\(run.stats.pagesExplored) pages explored"),
                     String(localized: "\(run.stats.filesFound) files found"),
                     String(localized: "\(run.stats.filesMatching) match")]
        if run.stats.pagesFailed > 0 { parts.append(String(localized: "\(run.stats.pagesFailed) pages not opened")) }
        if run.stats.duplicatesHidden > 0 { parts.append(String(localized: "\(run.stats.duplicatesHidden) duplicates hidden")) }
        return parts.joined(separator: " · ")
    }

    private var headline: String {
        if run.exploring { return String(localized: "Exploring \(run.project.rules.startURL.host ?? "")…") }
        if run.stoppedEarly { return String(localized: "Stopped") }
        if let date = run.project.lastExplored { return String(localized: "Explored \(date.formatted(date: .abbreviated, time: .shortened))") }
        return String(localized: "Not explored yet")
    }

    struct FileRow: Identifiable {
        let file: GrabberFile
        let status: String
        var id: String { file.id }
        var name: String { file.fileName }
        var size: Int64 { file.size ?? -1 }
        var type: String { file.isPage ? String(localized: "Page") : ((file.fileName as NSString).pathExtension.uppercased()) }
        var address: String { file.url.absoluteString }
        var foundOn: String { file.foundOn.absoluteString }
        var text: String { file.text }
    }

    private func status(_ file: GrabberFile) -> String {
        grabberStatus(file, run: run, center: app.center)
    }

    private var rows: [FileRow] {
        run.files
            .filter { !matchingOnly || $0.matches }
            .filter { search.isEmpty || $0.fileName.localizedCaseInsensitiveContains(search) || $0.url.absoluteString.localizedCaseInsensitiveContains(search) }
            .map { FileRow(file: $0, status: status($0)) }
            .sorted(using: sort)
    }

    private var filesTable: some View {
        Table(rows, selection: $selection, sortOrder: $sort) {
            TableColumn("") { row in
                Toggle("", isOn: Binding(get: { run.checked.contains(row.id) }, set: { on in
                    let ids = selection.contains(row.id) ? selection : [row.id]
                    if on { run.checked.formUnion(ids) } else { run.checked.subtract(ids) }
                    run.hasUnsavedChanges = true
                }))
                .labelsHidden()
            }
            .width(24)
            TableColumn("Name", value: \.name) { row in
                HStack(spacing: 6) {
                    Image(nsImage: NSWorkspace.shared.icon(for: .init(filenameExtension: (row.name as NSString).pathExtension) ?? .data))
                        .resizable().frame(width: 16, height: 16)
                    Text(row.name).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(row.file.matches ? Color.primary : Color.secondary)
                }
                .help(row.text)
            }
            .width(min: 160, ideal: 240)
            TableColumn("Size", value: \.size) { row in
                Text(row.size >= 0 ? Format.bytes(row.size) : "").monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 80)
            TableColumn("Type", value: \.type) { row in Text(row.type).foregroundStyle(.secondary) }.width(min: 40, ideal: 60)
            TableColumn("Status", value: \.status) { row in
                Text(row.status).lineLimit(1).foregroundStyle(row.status == String(localized: "Downloaded") ? Color.green : Color.secondary)
            }
            .width(min: 80, ideal: 160)
            TableColumn("Found On", value: \.foundOn) { row in Text(row.foundOn).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary) }
            TableColumn("Address", value: \.address) { row in Text(row.address).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary) }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            Button("Check") { run.checked.formUnion(ids); run.hasUnsavedChanges = true }
            Button("Uncheck") { run.checked.subtract(ids); run.hasUnsavedChanges = true }
            Divider()
            let files = run.files.filter { ids.contains($0.id) }
            let done = files.compactMap { run.download(of: $0, in: app.center) }.filter { $0.status == .completed }
            Button("Open") { for item in done { NSWorkspace.shared.open(item.destination) } }.disabled(done.isEmpty)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(done.map(\.destination)) }.disabled(done.isEmpty)
            Divider()
            Button("Copy Address") { copy(files.map(\.url.absoluteString)) }
            Button("Copy Page Address") { copy(files.map(\.foundOn.absoluteString)) }
            Divider()
            Button("Properties…") { properties = files.first }.disabled(files.count != 1)
        } primaryAction: { ids in
            for file in run.files where ids.contains(file.id) {
                if let item = run.download(of: file, in: app.center), item.status == .completed { NSWorkspace.shared.open(item.destination) }
                else { NSWorkspace.shared.open(file.url) }
            }
        }
        .searchable(text: $search, placement: .toolbar, prompt: Text("Find Files"))
        .overlay {
            if rows.isEmpty, !run.exploring {
                ContentUnavailableView(run.files.isEmpty ? String(localized: "No files found") : String(localized: "Nothing here"), systemImage: "doc.text.magnifyingglass",
                                       description: Text(run.files.isEmpty ? String(localized: "Try more link levels, or other file types, in Settings.") : ""))
            }
        }
    }

    private var pagesTable: some View {
        Table(run.pages) {
            TableColumn("Page") { page in Text(page.url.absoluteString).lineLimit(1).truncationMode(.middle) }
                .width(min: 240, ideal: 420)
            TableColumn("Level") { page in Text("\(page.level)").monospacedDigit().foregroundStyle(.secondary) }.width(44)
            TableColumn("Links") { page in Text(page.state == .explored ? "\(page.links)" : "").monospacedDigit().foregroundStyle(.secondary) }.width(50)
            TableColumn("Status") { page in
                switch page.state {
                case .explored: Text("Explored").foregroundStyle(.secondary)
                case .failed: Text(page.note ?? String(localized: "Failed")).foregroundStyle(.red)
                case .blockedByRobots: Text("Not opened (robots.txt)").foregroundStyle(.orange).help(page.note ?? "")
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("\(run.checked.count) of \(run.files.count) checked").foregroundStyle(.secondary).monospacedDigit()
            Button("Check Matching") { run.checked = Set(run.files.filter(\.matches).map(\.id)); run.hasUnsavedChanges = true }
            Button("Uncheck All") { run.checked = []; run.hasUnsavedChanges = true }
            Toggle("Matching only", isOn: $matchingOnly).toggleStyle(.checkbox)
            Spacer()
            if let group = run.project.groupID, app.center.group(group) != nil {
                let s = app.center.summary(ofGroup: group)
                Text(s.isDone ? (s.failed > 0 ? String(localized: "Downloaded \(s.completed) of \(s.total), \(s.failed) failed")
                                  : String(localized: "Downloaded \(s.completed) of \(s.total)"))
                     : String(localized: "Downloading \(s.completed) of \(s.total)…")).foregroundStyle(.secondary).monospacedDigit()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([shownFolder]) }
                    .disabled(run.project.saving.layout == .byCategory)
            }
            Menu("Add to List") {
                ForEach(app.center.queues) { queue in
                    Menu(queue.name) {
                        Button("Start Now") { run.addCheckedToList(app: app, queueID: queue.id, start: true) }
                        Button("Later (Paused)") { run.addCheckedToList(app: app, queueID: queue.id, start: false) }
                    }
                }
                Divider()
                Toggle("Add Checked Files When Closing the Window", isOn: Binding(get: { app.grabberAddOnClose }, set: { app.grabberAddOnClose = $0 }))
            }
            .fixedSize()
            .disabled(run.checked.isEmpty)
            .help("Each checked file as its own download in a queue")
            Button("Download Checked") { run.downloadChecked(app: app) }
                .keyboardShortcut(.defaultAction)
                .disabled(run.checked.isEmpty || run.exploring)
        }
        .padding(12)
    }

    private func copy(_ lines: [String]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
}

// MARK: - Signing in on a web page

/// The start page in a private web view, to sign in. Its cookies for the site are then sent with the
/// explorer's requests and the downloads, and are forgotten when the app quits.
private struct ManualLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    let run: GrabberRun
    @Local private var web = WebHolder()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Sign in, then click Done.").font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Done") { finish() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Divider()
            WebViewBox(holder: web, url: GrabberRules.startURL(from: run.address) ?? run.project.rules.startURL)
        }
        .frame(minWidth: 820, minHeight: 600)
    }

    private func finish() {
        let scope = SiteScope(rules: GrabberRules(startURL: GrabberRules.startURL(from: run.address) ?? run.project.rules.startURL))
        web.view.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            let mine = cookies.filter { cookie in
                let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
                return SiteScope.mainDomain(of: domain) == scope.mainDomain
            }
            Task { @MainActor in
                run.cookieHeader = mine.isEmpty ? nil : mine.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                run.cookieOrigin = GrabberRules.startURL(from: run.address) ?? run.project.rules.startURL
                run.signInBrowser = nil
                run.signedIn = !mine.isEmpty
                dismiss()
            }
        }
    }
}

@MainActor
final class WebHolder {
    let view: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        return WKWebView(frame: .zero, configuration: config)
    }()
}

private struct WebViewBox: NSViewRepresentable {
    let holder: WebHolder
    let url: URL

    func makeNSView(context: Context) -> WKWebView {
        holder.view.load(URLRequest(url: url))
        return holder.view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}
}

// MARK: - Sidebar

struct GrabberSidebarSection: View {
    @Environment(AppState.self) private var app
    @Local private var deleting: GrabberProject?

    var body: some View {
        Section("Site Grabber") {
            ForEach(app.grabberProjects) { project in
                Button { app.openGrabberProject(project.id) } label: {
                    Label {
                        HStack(spacing: 4) {
                            Text(project.name).lineLimit(1)
                            if project.schedule?.enabled == true {
                                Image(systemName: "clock").font(.caption).foregroundStyle(.secondary)
                            }
                            if app.grabberRuns[project.id]?.exploring == true { ProgressView().controlSize(.mini) }
                        }
                    } icon: {
                        Image(systemName: "globe")
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Open") { app.openGrabberProject(project.id) }
                    Button("Explore Now") { _ = app.runGrabberProject(project.id, action: .explore) }
                    Button("Explore and Download") { _ = app.runGrabberProject(project.id, action: .exploreAndDownload) }
                    Button("Schedule…") { app.grabberScheduleEditor = project.id }
                    Divider()
                    Button("Delete…") { deleting = project }
                }
            }
            Button { app.newGrabberProject() } label: { Label("New Project…", systemImage: "plus") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .alert("Delete the project “\(deleting?.name ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) { if let p = deleting { app.deleteGrabberProject(p.id) }; deleting = nil }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            Text("Its settings and list of found files are deleted. Files it already downloaded stay where they are.")
        }
    }
}

// MARK: - Schedule

/// When a project runs by itself, what it does, and what happens afterwards.
struct GrabberScheduleSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    @Local private var draft = GrabberSchedule(start: Date().addingTimeInterval(3600))
    @Local private var hasStop = false
    @Local private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    Toggle("Run this project by itself", isOn: $draft.enabled)
                    Picker("Runs", selection: $draft.kind) {
                        Text("Once").tag(GrabberSchedule.Kind.once)
                        Text("Every day, or on chosen days").tag(GrabberSchedule.Kind.daily)
                        Text("Repeatedly, keeping the saved copy up to date").tag(GrabberSchedule.Kind.periodic)
                    }
                    .pickerStyle(.radioGroup)
                    DatePicker(draft.kind == .once ? String(localized: "At") : draft.kind == .daily ? String(localized: "Starting") : String(localized: "From"), selection: $draft.start)
                    if draft.kind == .daily {
                        let symbols = Calendar.current.veryShortWeekdaySymbols
                        let first = Calendar.current.firstWeekday
                        HStack(spacing: 6) {
                            ForEach((0..<7).map { (first - 1 + $0) % 7 + 1 }, id: \.self) { day in
                                Toggle(symbols[day - 1], isOn: Binding(
                                    get: { draft.days?.isEmpty != false || draft.days!.contains(day) },
                                    set: { on in
                                        var days = draft.days?.isEmpty == false ? draft.days! : Set(1...7)
                                        if on { days.insert(day) } else if days.count > 1 { days.remove(day) }
                                        draft.days = days.count == 7 ? nil : days
                                    }))
                                .toggleStyle(.button)
                            }
                        }
                        if let next = draft.nextRun(after: Date()) {
                            Text("Next run: \(next.formatted(date: .complete, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if draft.kind == .periodic {
                        Stepper(everyText, value: $draft.every, in: 5...10_080, step: draft.every >= 60 ? 60 : 5)
                    }
                    Toggle(draft.kind == .periodic ? String(localized: "Until") : String(localized: "Stop at a set time"), isOn: $hasStop)
                    if hasStop {
                        let stop = Binding(get: { draft.stop ?? draft.start.addingTimeInterval(draft.kind == .periodic ? 86_400 : 7_200) },
                                           set: { draft.stop = $0 })
                        if draft.kind == .daily {
                            DatePicker("Stop each day's run at", selection: stop, displayedComponents: .hourAndMinute)
                        } else {
                            DatePicker("Stop at", selection: stop)
                        }
                        Text(draft.kind == .periodic ? String(localized: "No new run starts after this; one still running stops, and its unfinished files are paused.")
                             : String(localized: "Exploring stops, and files not yet downloaded are paused in the list."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else if draft.kind == .periodic {
                        Text("Runs until the end of that day.").font(.caption).foregroundStyle(.secondary)
                    }
                    if draft.kind != .periodic {
                        Picker("It does", selection: $draft.action) {
                            Text("Explore only").tag(GrabberSchedule.Action.explore)
                            Text("Explore and download the matching files").tag(GrabberSchedule.Action.exploreAndDownload)
                            Text("Download the checked files").tag(GrabberSchedule.Action.downloadChecked)
                        }
                    }
                } footer: {
                    Text(verbatim: (draft.kind != .once
                         ? String(localized: "Each run explores the site again and downloads only new and changed files, replacing the saved copies (old ones go to the Trash).")
                         : String(localized: "A run is skipped while the project is open for editing."))
                         + " " + String(localized: "\(AppInfo.name) has to be open at that time (it can be just in the menu bar).")).foregroundStyle(.secondary)
                }
                Section {
                    Picker("Afterwards", selection: Binding(get: { draft.afterwards ?? .nothing }, set: { draft.afterwards = $0 == .nothing ? nil : $0 })) {
                        Text("Nothing").tag(CompletionAction.nothing)
                        Text("Open the folder").tag(CompletionAction.showInFinder)
                        Text("Put the Mac to sleep").tag(CompletionAction.sleep)
                        Text("Shut down the Mac").tag(CompletionAction.shutDown)
                        Text("Quit \(AppInfo.name)").tag(CompletionAction.quitApp)
                    }
                } footer: {
                    Text("Sleep, shut down and quit wait \(Int(PowerAction.delay)) seconds, so you can cancel.").foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear(perform: load)
    }

    private var everyText: String {
        draft.every % 60 == 0 ? String(localized: "Every \(draft.every / 60) hours") : String(localized: "Every \(draft.every) minutes")
    }

    private func project() -> GrabberProject? { app.grabberRuns[projectID]?.project ?? app.grabberStore.project(projectID) }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let schedule = project()?.schedule {
            draft = schedule
            hasStop = schedule.stop != nil
        }
    }

    private func save() {
        var schedule = draft
        if !hasStop { schedule.stop = nil }
        else if schedule.stop == nil { schedule.stop = schedule.start.addingTimeInterval(schedule.kind == .periodic ? 86_400 : 7_200) }
        // A changed time is a new plan: it may run again.
        if schedule.start != project()?.schedule?.start || schedule.kind != project()?.schedule?.kind || schedule.days != project()?.schedule?.days {
            schedule.lastRun = nil
        }
        if let run = app.grabberRuns[projectID] {
            run.project.schedule = schedule
            run.save(app: app)
        } else if var p = app.grabberStore.project(projectID) {
            p.schedule = schedule
            try? app.grabberStore.save(p)
            app.reloadGrabberProjects()
        }
        dismiss()
    }
}

/// The user's own named file filters for the grabber: a name and patterns each.
private struct GrabberFiltersSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    /// The project's file types now, offered as a new filter's patterns.
    let current: String
    @Local private var selection: String?

    var body: some View {
        @Bindable var app = app
        VStack(alignment: .leading, spacing: 10) {
            Text("File Filters").font(.headline)
            Text("Your own filters appear under the built-in ones in the Add menus.").font(.callout).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 0) {
                    List(selection: $selection) {
                        ForEach(app.grabberFilters) { Text($0.name).tag($0.id) }
                    }
                    .frame(width: 180, height: 220)
                    HStack(spacing: 0) {
                        Button { addFilter() } label: { Image(systemName: "plus").frame(width: 24, height: 20) }
                        Button { remove() } label: { Image(systemName: "minus").frame(width: 24, height: 20) }
                            .disabled(selection == nil)
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                }
                if let i = app.grabberFilters.firstIndex(where: { $0.id == selection }) {
                    Form {
                        TextField("Name", text: $app.grabberFilters[i].name)
                        TextField("Patterns", text: $app.grabberFilters[i].masks, prompt: Text("*.jpg,*.png"), axis: .vertical)
                            .lineLimit(3...6)
                        Text("Separated by commas, like *.psd,*.ai or report-*.pdf.").font(.caption).foregroundStyle(.secondary)
                    }
                    .formStyle(.grouped)
                } else {
                    Text("Add a filter with +.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            HStack {
                Spacer()
                Button("Done") { tidy(); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 560, height: 340)
    }

    private func addFilter() {
        let masks = current.trimmingCharacters(in: .whitespaces)
        let filter = FileKinds.Filter(name: String(localized: "New Filter"), masks: masks.isEmpty || masks == "*" ? "" : masks)
        app.grabberFilters.append(filter)
        selection = filter.id
    }

    private func remove() {
        app.grabberFilters.removeAll { $0.id == selection }
        selection = app.grabberFilters.first?.id
    }

    /// Filters left without a name or patterns go; names are trimmed.
    private func tidy() {
        app.grabberFilters = app.grabberFilters.compactMap { f in
            var f = f
            f.name = f.name.trimmingCharacters(in: .whitespaces)
            f.masks = f.masks.trimmingCharacters(in: .whitespacesAndNewlines)
            return f.name.isEmpty || f.masks.isEmpty ? nil : f
        }
    }
}

// MARK: - Other result views

/// The grabber's status text for one file (its download, else why it doesn't match).
@MainActor private func grabberStatus(_ file: GrabberFile, run: GrabberRun, center: DownloadCenter) -> String {
    if let item = run.download(of: file, in: center) {
        switch item.status {
        case .completed: return String(localized: "Downloaded")
        case .downloading: return item.progress.map { "\(Int($0 * 100))%" } ?? String(localized: "Downloading")
        case .queued: return String(localized: "Waiting")
        case .paused: return String(localized: "Paused")
        case .failed: return item.errorMessage ?? String(localized: "Failed")
        }
    }
    return file.note ?? ""
}

/// A tick box for several files at once: on when all are checked, mixed when some are.
private struct CheckBox: View {
    @Bindable var run: GrabberRun
    let ids: [String]

    var body: some View {
        let on = ids.filter { run.checked.contains($0) }.count
        Toggle("", isOn: Binding(get: { on == ids.count && !ids.isEmpty }, set: { value in
            if value { run.checked.formUnion(ids) } else { run.checked.subtract(ids) }
            run.hasUnsavedChanges = true
        }))
        .labelsHidden()
        .toggleStyle(.checkbox)
        .modifier(MixedState(mixed: on > 0 && on < ids.count))
    }
}

private struct MixedState: ViewModifier {
    let mixed: Bool
    func body(content: Content) -> some View {
        // SwiftUI draws a mixed checkbox for a toggle bound to several values; a dash says the same here.
        content.overlay { if mixed { Image(systemName: "minus").font(.system(size: 8, weight: .heavy)).allowsHitTesting(false) } }
    }
}

/// The found files by site and folder.
private struct GrabberFolderView: View {
    @Environment(AppState.self) private var app
    @Bindable var run: GrabberRun
    let showProperties: (GrabberFile) -> Void

    var body: some View {
        let byID = Dictionary(run.files.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let tree = GrabberTree.build(run.files.map { ($0.id, $0.url) })
        List {
            OutlineGroup(tree, children: \.children) { node in
                HStack(spacing: 6) {
                    CheckBox(run: run, ids: node.itemIDs)
                    if let id = node.itemID, let file = byID[id] {
                        Image(nsImage: NSWorkspace.shared.icon(for: .init(filenameExtension: (file.fileName as NSString).pathExtension) ?? .data))
                            .resizable().frame(width: 16, height: 16)
                        Text(file.fileName).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(file.matches ? Color.primary : Color.secondary)
                        if file.fileName != node.name {
                            Text(node.name).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Text(grabberStatus(file, run: run, center: app.center)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Text(file.size.map(Format.bytes) ?? "").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 70, alignment: .trailing)
                    } else {
                        Image(systemName: node.id.split(separator: "/").count == 1 ? "globe" : "folder").foregroundStyle(.secondary)
                        Text(node.name).lineLimit(1)
                        Text("\(node.itemIDs.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        Spacer()
                    }
                }
                .contextMenu {
                    if let id = node.itemID, let file = byID[id] {
                        Button("Properties…") { showProperties(file) }
                        Button("Copy Address") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(file.url.absoluteString, forType: .string) }
                    }
                }
            }
        }
        .overlay { if run.files.isEmpty, !run.exploring { ContentUnavailableView("No files found", systemImage: "folder") } }
    }
}

/// The found pictures as thumbnails (a saved copy when there is one, else from the site).
private struct GrabberThumbnails: View {
    @Environment(AppState.self) private var app
    @Bindable var run: GrabberRun
    let showProperties: (GrabberFile) -> Void
    static let limit = 400

    private var images: [GrabberFile] {
        let exts = Set(DownloadEngine.Category.defaults.first { $0.id == "images" }?.extensions ?? []).union(["ico", "avif"])
        return run.files.filter { f in
            f.mimeType?.hasPrefix("image/") == true || exts.contains((f.fileName as NSString).pathExtension.lowercased())
        }
    }

    var body: some View {
        let all = images
        ScrollView {
            if all.count > Self.limit {
                Text("Showing the first \(Self.limit) of \(all.count) pictures.").font(.caption).foregroundStyle(.secondary).padding(.top, 8)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 12)], spacing: 12) {
                ForEach(all.prefix(Self.limit)) { file in
                    let saved = run.download(of: file, in: app.center).flatMap { $0.status == .completed ? $0.destination : nil }
                    VStack(spacing: 4) {
                        ZStack(alignment: .topLeading) {
                            AsyncImage(url: saved ?? file.url) { phase in
                                switch phase {
                                case .success(let image): image.resizable().scaledToFit()
                                case .failure: Image(systemName: "photo").font(.largeTitle).foregroundStyle(.tertiary)
                                default: ProgressView().controlSize(.small)
                                }
                            }
                            .frame(width: 130, height: 100)
                            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                            CheckBox(run: run, ids: [file.id]).padding(4)
                        }
                        Text(file.fileName).font(.caption).lineLimit(1).truncationMode(.middle).frame(width: 130)
                        Text(file.size.map(Format.bytes) ?? " ").font(.caption2).foregroundStyle(.secondary)
                    }
                    .onTapGesture(count: 2) { NSWorkspace.shared.open(saved ?? file.url) }
                    .contextMenu {
                        Button("Properties…") { showProperties(file) }
                        Button("Open") { NSWorkspace.shared.open(saved ?? file.url) }
                    }
                    .help(file.text.isEmpty ? file.url.absoluteString : file.text)
                }
            }
            .padding(12)
        }
        .overlay { if all.isEmpty, !run.exploring { ContentUnavailableView("No pictures found", systemImage: "photo.on.rectangle") } }
    }
}

/// The explored pages by site and folder, with how each went.
private struct GrabberSiteMap: View {
    @Bindable var run: GrabberRun

    var body: some View {
        let byID = Dictionary(run.pages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let tree = GrabberTree.build(run.pages.map { ($0.id, $0.url) })
        List {
            OutlineGroup(tree, children: \.children) { node in
                HStack(spacing: 6) {
                    if let id = node.itemID, let page = byID[id] {
                        Image(systemName: "doc.richtext").foregroundStyle(.secondary)
                        Text(node.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        switch page.state {
                        case .explored: Text("\(page.links) links · level \(page.level)").font(.caption).foregroundStyle(.secondary)
                        case .failed: Text(page.note ?? String(localized: "Failed")).font(.caption).foregroundStyle(.red)
                        case .blockedByRobots: Text("Not opened (robots.txt)").font(.caption).foregroundStyle(.orange)
                        }
                    } else {
                        Image(systemName: node.id.split(separator: "/").count == 1 ? "globe" : "folder").foregroundStyle(.secondary)
                        Text(node.name)
                        Text("\(node.itemIDs.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        Spacer()
                    }
                }
                .onTapGesture(count: 2) { if let id = node.itemID, let page = byID[id] { NSWorkspace.shared.open(page.url) } }
            }
        }
        .overlay {
            if run.pages.isEmpty, !run.exploring {
                ContentUnavailableView("No pages", systemImage: "map", description: Text("The site map fills in when the site is explored."))
            }
        }
    }
}

/// One found file: where it is, what it is, and the name it is saved under.
private struct GrabberFileProperties: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Bindable var run: GrabberRun
    let file: GrabberFile
    @Local private var name = ""
    @Local private var loaded = false

    var body: some View {
        Form {
            TextField("Save as", text: $name)
            if run.project.renames?[file.id] != nil {
                Button("Use the Site's Name") { name = "" }.buttonStyle(.link)
            }
            LabeledContent("Address") { Text(file.url.absoluteString).textSelection(.enabled).lineLimit(3).truncationMode(.middle) }
            LabeledContent("Found on") { Text(file.foundOn.absoluteString).textSelection(.enabled).lineLimit(2).truncationMode(.middle) }
            if !file.text.isEmpty { LabeledContent("Link text", value: file.text) }
            LabeledContent("Size", value: file.size.map(Format.bytes) ?? String(localized: "Unknown"))
            LabeledContent("Type", value: file.mimeType ?? (file.isPage ? String(localized: "Page") : String(localized: "Unknown")))
            LabeledContent("Link level", value: "\(file.level)")
            LabeledContent("Status", value: grabberStatus(file, run: run, center: app.center).isEmpty ? (file.matches ? String(localized: "Matches") : String(localized: "Doesn't match"))
                           : grabberStatus(file, run: run, center: app.center))
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("OK") {
                    if name != file.fileName { run.rename(file.id, to: name) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { if !loaded { loaded = true; name = file.fileName } }
    }
}
