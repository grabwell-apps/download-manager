import AppIntents
import BrowserBridge
import DownloadEngine
import Foundation

// Shortcuts actions. Like the command-line tool, each one leaves a request in the app's private request folder,
// which the app picks up as soon as it is ready (also when Shortcuts has just started it).
// Titles are generic on purpose: the product name lives only in branding.env.

enum DownloadStartMode: String, AppEnum {
    case ask, now, later

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "When to Start"
    static let caseDisplayRepresentations: [DownloadStartMode: DisplayRepresentation] = [
        .now: "Start Now",
        .ask: "Ask in the Start Window",
        .later: "Add Without Starting",
    ]
}

struct ShortcutProblem: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

private func pass(_ request: BrowserRequest) throws {
    do {
        try Spool().write(request)
    } catch {
        throw ShortcutProblem(message: String(localized: "The request couldn't be passed on: \(error.localizedDescription)"))
    }
}

struct DownloadFileIntent: AppIntent {
    static let title: LocalizedStringResource = "Download File"
    static let description = IntentDescription("Downloads the file at a web or FTP address.",
                                               categoryName: "Downloads")
    static let openAppWhenRun = false

    @Parameter(title: "Address")
    var address: URL

    @Parameter(title: "When to Start", default: .now)
    var start: DownloadStartMode

    @Parameter(title: "File Name", description: "Leave empty for the name the server gives.")
    var fileName: String?

    @Parameter(title: "Folder", description: "Leave empty for the usual folder.")
    var folder: IntentFile?

    @Parameter(title: "Queue", description: "Leave empty for the main queue.", optionsProvider: QueueNames())
    var queue: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Download \(\.$address)") {
            \.$start
            \.$fileName
            \.$folder
            \.$queue
        }
    }

    func perform() async throws -> some IntentResult {
        guard let scheme = address.scheme?.lowercased(), DownloadItem.schemes.contains(scheme), !(address.host ?? "").isEmpty else {
            throw ShortcutProblem(message: String(localized: "“\(address.absoluteString)” isn't a web or FTP address."))
        }
        let name = fileName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let name, FileNaming.sanitize(name) != name {
            throw ShortcutProblem(message: String(localized: "“\(name)” can't be used as a file name."))
        }
        var folderPath: String?
        if let folder {
            var isFolder: ObjCBool = false
            guard let url = folder.fileURL, FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
                throw ShortcutProblem(message: String(localized: "“\(folder.filename)” isn't a folder."))
            }
            folderPath = url.standardizedFileURL.path
        }
        var request = BrowserRequest(type: "download", kind: "cli",
                                     items: [.init(url: address.absoluteString, fileName: name)], browser: "Shortcuts")
        request.command = .init(folder: folderPath, start: start.rawValue,
                                queue: queue?.nilIfEmpty)
        try pass(request)
        return .result()
    }
}

struct StartQueueIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Download Queue"
    static let description = IntentDescription("Starts a queue: its downloads run, a set number at a time.",
                                               categoryName: "Downloads")
    static let openAppWhenRun = false

    @Parameter(title: "Queue", description: "Leave empty for the main queue.", optionsProvider: QueueNames())
    var queue: String?

    static var parameterSummary: some ParameterSummary { Summary("Start the queue \(\.$queue)") }

    func perform() async throws -> some IntentResult {
        var request = BrowserRequest(type: "command")
        request.command = .init(startQueue: queue ?? "")
        try pass(request)
        return .result()
    }
}

struct PauseAllIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause All Downloads"
    static let description = IntentDescription("Pauses every running or waiting download.", categoryName: "Downloads")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        var request = BrowserRequest(type: "command")
        request.command = .init(action: "pauseAll")
        try pass(request)
        return .result()
    }
}

struct ResumeAllIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume All Downloads"
    static let description = IntentDescription("Resumes every paused or failed download.", categoryName: "Downloads")
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        var request = BrowserRequest(type: "command")
        request.command = .init(action: "resumeAll")
        try pass(request)
        return .result()
    }
}

/// The queues' names, from the saved list.
struct QueueNames: DynamicOptionsProvider {
    func results() async throws -> [String] {
        (DownloadCenter.readSaved()?.queues ?? []).map(\.name)
    }
}

/// Ready-made shortcuts (Spotlight and the Shortcuts app list them without setup).
struct DownloadShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: DownloadFileIntent(), phrases: ["Download a file with \(.applicationName)"],
                    shortTitle: "Download File", systemImageName: "arrow.down.circle")
        AppShortcut(intent: PauseAllIntent(), phrases: ["Pause downloads in \(.applicationName)"],
                    shortTitle: "Pause All", systemImageName: "pause.circle")
        AppShortcut(intent: ResumeAllIntent(), phrases: ["Resume downloads in \(.applicationName)"],
                    shortTitle: "Resume All", systemImageName: "play.circle")
        AppShortcut(intent: StartQueueIntent(), phrases: ["Start the download queue in \(.applicationName)"],
                    shortTitle: "Start Queue", systemImageName: "list.number")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
