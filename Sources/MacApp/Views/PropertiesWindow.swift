import AppKit
import DownloadEngine
import SwiftUI
import UniformTypeIdentifiers

/// Everything about one download, with the parts that can change editable: where it's saved (moves the file,
/// even while it downloads), its address and referring page (for links that changed), category and description.
struct PropertiesWindow: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let downloadID: UUID?

    @Local private var fileName = ""
    @Local private var folder: URL?
    @Local private var address = ""
    @Local private var referrer = ""
    @Local private var note = ""
    @Local private var categoryID = ""
    @Local private var loaded = false
    @Local private var problem: String?
    @Local private var useLogin = false
    @Local private var loginUser = ""
    @Local private var loginPassword = ""

    private var item: DownloadItem? { downloadID.flatMap { app.center.item($0) } }

    var body: some View {
        Group {
            if let item { content(item) } else { Color.clear.frame(width: 1, height: 1) }
        }
        .onAppear {
            if let downloadID, !app.openedThisRun.contains(downloadID) || item == nil { dismiss() }
            if downloadID == nil { dismiss() }
        }
        .background(WindowAccessor { $0.isRestorable = false })
    }

    private func content(_ item: DownloadItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: (item.displayName as NSString).pathExtension) ?? .data))
                    .resizable().frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.displayName).font(.headline).lineLimit(2).textSelection(.enabled)
                    Text(kind(item)).foregroundStyle(.secondary)
                    Text(statusLine(item)).foregroundStyle(item.status == .failed ? .red : .secondary)
                }
                Spacer()
            }

            Form {
                Section {
                    TextField("Name", text: $fileName, prompt: Text("Chosen when the server answers"))
                    LabeledContent("Folder") {
                        HStack {
                            Text((folder ?? item.folder).path).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                            Button("Choose…") { chooseFolder(item) }
                        }
                    }
                    Picker("Category", selection: $categoryID) {
                        Text("None").tag("")
                        ForEach(app.center.categories) { Text($0.name).tag($0.id) }
                    }
                    TextField("Description", text: $note, prompt: Text("Optional"))
                }
                Section {
                    TextField("Address", text: $address, axis: .vertical).lineLimit(1...3)
                    TextField("Referring page", text: $referrer, prompt: Text("None"), axis: .vertical).lineLimit(1...2)
                    if item.media != nil {
                        Text("A video: the address is the page or stream it was found on.").font(.caption).foregroundStyle(.secondary)
                    } else if item.status != .completed {
                        Text("If the link stopped working, paste a fresh one here. What was downloaded is kept if it's the same file.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Toggle("Use a login for this download", isOn: $useLogin)
                    if useLogin {
                        TextField("User name", text: $loginUser)
                        SecureField("Password", text: $loginPassword, prompt: Text(item.loginUser == nil ? "" : String(localized: "Unchanged")))
                    } else if let site = app.logins.sites.first(where: { $0.fit(item.url) != nil }) {
                        Text("The saved login for \(site.site) (\(site.user)) is used if the server asks.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    LabeledContent("Size", value: item.totalBytes.map { String(localized: "\(Format.bytes($0)) (\($0.formatted()) bytes)") } ?? String(localized: "Unknown"))
                    LabeledContent("Downloaded", value: Format.size(item) + (item.progress.map { " (\(Int($0 * 100))%)" } ?? ""))
                    LabeledContent("Resumable", value: item.server.map { $0.acceptsRanges ? String(localized: "Yes") : String(localized: "No") } ?? String(localized: "Not known yet"))
                    LabeledContent("Added") { Text(item.dateAdded, format: .dateTime) }
                    if let tried = item.dateLastTry { LabeledContent("Last try") { Text(tried, format: .dateTime) } }
                    if let done = item.dateCompleted { LabeledContent("Finished") { Text(done, format: .dateTime) } }
                    LabeledContent("Result", value: result(item))
                }
            }
            .screenHighForm(reserved: 180)

            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }

            HStack {
                if item.status == .completed {
                    Button("Open") { NSWorkspace.shared.open(item.destination) }
                }
                Button("Show in Finder") { app.reveal([item]) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("OK") { if apply(item) { dismiss() } }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 580)
        .navigationTitle("Properties: \(item.displayName)")
        .onAppear { load(item) }
    }

    private func load(_ item: DownloadItem) {
        guard !loaded else { return }
        loaded = true
        fileName = item.fileName
        address = item.url.absoluteString
        referrer = item.referrer ?? ""
        note = item.note
        categoryID = item.categoryID ?? ""
        useLogin = item.loginUser != nil
        loginUser = item.loginUser ?? ""
        NSApp.activate(ignoringOtherApps: true)
    }

    private func kind(_ item: DownloadItem) -> String {
        if item.media != nil { return String(localized: "Video") }
        let ext = (item.displayName as NSString).pathExtension
        return UTType(filenameExtension: ext)?.localizedDescription ?? (ext.isEmpty ? String(localized: "File") : String(localized: "\(ext.uppercased()) file"))
    }

    private func statusLine(_ item: DownloadItem) -> String {
        switch item.status {
        case .completed: return String(localized: "Finished")
        case .downloading: return String(localized: "Downloading, \(item.progress.map { "\(Int($0 * 100))%" } ?? Format.size(item))")
        case .queued: return String(localized: "Waiting in its queue")
        case .paused: return item.progress.map { String(localized: "Paused at \(Int($0 * 100))%") } ?? String(localized: "Paused")
        case .failed: return String(localized: "Failed")
        }
    }

    private func result(_ item: DownloadItem) -> String {
        if let error = item.errorMessage { return error }
        switch item.status {
        case .completed: return String(localized: "Downloaded")
        case .failed: return String(localized: "Failed")
        default: return item.dateLastTry == nil ? String(localized: "Not started yet") : String(localized: "Not finished")
        }
    }

    private func chooseFolder(_ item: DownloadItem) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder ?? item.folder
        if panel.runModal() == .OK { folder = panel.url }
    }

    /// Saves the changes; false (with a message) if something can't be done.
    private func apply(_ item: DownloadItem) -> Bool {
        problem = nil
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), DownloadItem.schemes.contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            problem = String(localized: "The address must start with http, https or ftp.")
            return false
        }
        let name = fileName.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty, FileNaming.sanitize(name) == nil {
            problem = String(localized: "That name can't be used for a file.")
            return false
        }
        let id = item.id
        if useLogin, !loginUser.isEmpty {
            if loginUser != item.loginUser || !loginPassword.isEmpty {
                let password = loginPassword.isEmpty ? (app.logins.keychain.login(for: id, url: item.url)?.password ?? "") : loginPassword
                app.setDownloadLogin(id, user: loginUser, password: password)
            }
        } else if item.loginUser != nil {
            app.setDownloadLogin(id, user: nil, password: "")
        }
        app.center.edit(id) {
            $0.note = note
            $0.categoryID = categoryID.isEmpty ? nil : categoryID
        }
        let ref = referrer.trimmingCharacters(in: .whitespacesAndNewlines)
        app.center.changeAddress(id, to: url, referrer: ref.isEmpty ? nil : ref)
        let renamed = !name.isEmpty && name != item.fileName
        let moved = folder.map { $0.standardizedFileURL != item.folder.standardizedFileURL } ?? false
        if renamed || moved {
            do {
                try app.center.relocate(id, fileName: renamed ? name : nil, folder: folder)
            } catch {
                problem = String(localized: "Couldn't move it: \(error.localizedDescription)")
                return false
            }
        }
        return true
    }
}

extension AppState {
    /// Move or rename a download with a save panel (its file moves too, finished or not).
    func moveOrRename(_ item: DownloadItem) {
        let panel = NSSavePanel()
        panel.title = String(localized: "Move or Rename")
        panel.prompt = String(localized: "Move", comment: "Save panel button: move the file")
        panel.directoryURL = item.folder
        panel.nameFieldStringValue = item.displayName
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let target = panel.url else { return }
        do {
            // The panel already asked about replacing an existing file.
            let replacing = target.standardizedFileURL != item.destination.standardizedFileURL
                && FileManager.default.fileExists(atPath: target.path)
            try center.relocate(item.id, fileName: target.lastPathComponent, folder: target.deletingLastPathComponent(), replacing: replacing)
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = String(localized: "Couldn't move “\(item.displayName)”")
            alert.runModal()
        }
    }

    /// Apps that can open a finished file, for an Open With menu.
    func appsToOpen(_ item: DownloadItem) -> [URL] {
        guard item.status == .completed else { return [] }
        return Array(NSWorkspace.shared.urlsForApplications(toOpen: item.destination).prefix(15))
    }

    func open(_ item: DownloadItem, with appURL: URL) {
        NSWorkspace.shared.open([item.destination], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// What double-clicking a download does.
enum DoubleClickAction: String, CaseIterable, Identifiable {
    case openOrResume, properties, downloadWindow
    var id: String { rawValue }
    var title: String {
        switch self {
        case .openOrResume: return String(localized: "Open it (or resume it if unfinished)")
        case .properties: return String(localized: "Show its properties")
        case .downloadWindow: return String(localized: "Show its download window (or open it if finished)")
        }
    }
}
