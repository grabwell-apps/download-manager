import DownloadEngine
import Foundation

/// What the command-line tool was asked to do, parsed from its arguments.
///
/// The same purposes as a Windows download manager's command-line switches (an address, a folder, a file name,
/// no questions, add without starting, quit when done, start the queue), in our own syntax.
public enum CommandLineAction: Equatable, Sendable {
    case help
    case version
    case list
    /// Something to hand to the app.
    case send(BrowserRequest)
}

public struct CommandLineError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

public enum CommandLineOptions {
    /// `command` is the name the tool was run as; `readLines` gives the addresses for "-" (standard input).
    public static func usage(command: String) -> String {
        func table(_ rows: [(String, String)]) -> String {
            let width = rows.map(\.0.count).max() ?? 0
            return rows.map { "  " + $0.0.padding(toLength: width + 2, withPad: " ", startingAt: 0) + $0.1 }.joined(separator: "\n")
        }
        let uses = table([
            ("\(command) [options] <address>…", text("Download these addresses (- reads them from standard input)")),
            ("\(command) --start-queue [<queue>]", text("Start a queue (the main queue if none is named)")),
            ("\(command) --pause-all | --resume-all", text("Pause or resume every download")),
            ("\(command) --list", text("Show the download list")),
        ])
        let options = table([
            ("-d, --folder <folder>", text("Save into this folder")),
            ("-n, --name <name>", text("Save under this name (one address only)")),
            ("-y, --now", text("Start at once, without asking or opening windows")),
            ("-l, --later", text("Add to the list without starting (it waits in its queue)")),
            ("-q, --queue <queue>", text("Put them in this queue (default: the main queue)")),
            ("-r, --referrer <page>", text("The page the address came from (some sites want it)")),
            ("    --quit-when-done", String(localized: "Quit \(Branding.appName) once these downloads have finished", bundle: Branding.textBundle)),
            ("-h, --help", text("Show this help")),
            ("-v, --version", text("Show the version")),
        ])
        return """
        \(String(localized: "Download files with \(Branding.appName).", bundle: Branding.textBundle))

        \(text("Usage:"))
        \(uses)

        \(text("Options:"))
        \(options)

        \(String(localized: "Without --now or --later, each address opens \(Branding.appName)'s start window, as a link from a browser does.", bundle: Branding.textBundle))

        \(text("Examples:"))
          \(command) https://example.com/file.zip
          \(command) -y -d ~/Desktop https://example.com/a.iso https://example.com/b.iso
          \(command) -l -q Night < addresses.txt -
        """
    }

    /// A text in the user's language (the tool runs outside the app's bundle, see `Branding.textBundle`).
    static func text(_ key: String.LocalizationValue, comment: StaticString? = nil) -> String {
        String(localized: key, bundle: Branding.textBundle, comment: comment)
    }

    /// Parses the arguments (without the command's own name). Relative folders are taken from `directory`.
    public static func parse(_ arguments: [String], directory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
                             readLines: () -> [String] = { readStandardInput() }) -> Result<CommandLineAction, CommandLineError> {
        var addresses: [String] = []
        var folder: String?
        var name: String?
        var mode: String?
        var queue: String?
        var referrer: String?
        var quit = false
        var startQueue: String?
        var list = false
        var action: String?
        // "--folder=x" is "--folder x" (until "--", after which everything is an address).
        var split: [String] = []
        for (i, argument) in arguments.enumerated() {
            if argument == "--" { split += arguments[i...]; break }
            if argument.hasPrefix("--"), let eq = argument.firstIndex(of: "=") {
                split += [String(argument[..<eq]), String(argument[argument.index(after: eq)...])]
            } else {
                split.append(argument)
            }
        }
        var rest = split[...]
        var onlyAddresses = false

        func value(_ option: String) -> Result<String, CommandLineError> {
            guard let next = rest.popFirst(), !next.isEmpty else { return .failure(.init(text("\(option) needs a value."))) }
            return .success(next)
        }

        while let argument = rest.popFirst() {
            if onlyAddresses || !argument.hasPrefix("-") || argument == "-" {
                if argument == "-" { addresses += readLines() } else { addresses.append(argument) }
                continue
            }
            switch argument {
            case "--": onlyAddresses = true
            case "-h", "--help": return .success(.help)
            case "-v", "--version": return .success(.version)
            case "--list": list = true
            case "--pause-all": action = "pauseAll"
            case "--resume-all": action = "resumeAll"
            case "-d", "--folder":
                switch value(argument) { case .success(let v): folder = v; case .failure(let e): return .failure(e) }
            case "-n", "--name":
                switch value(argument) { case .success(let v): name = v; case .failure(let e): return .failure(e) }
            case "-q", "--queue":
                switch value(argument) { case .success(let v): queue = v; case .failure(let e): return .failure(e) }
            case "-r", "--referrer":
                switch value(argument) { case .success(let v): referrer = v; case .failure(let e): return .failure(e) }
            case "-y", "--now":
                if mode == "later" { return .failure(.init(text("Choose --now or --later, not both."))) }
                mode = "now"
            case "-l", "--later":
                if mode == "now" { return .failure(.init(text("Choose --now or --later, not both."))) }
                mode = "later"
            case "--quit-when-done": quit = true
            case "--start-queue":
                // An optional queue name follows, unless the next word is an option or an address.
                if let next = rest.first, !next.hasPrefix("-"), URL(string: next)?.scheme == nil {
                    startQueue = rest.popFirst()
                } else {
                    startQueue = ""
                }
            default:
                return .failure(.init(text("Unknown option \(argument). See --help.")))
            }
        }

        if let action {
            guard addresses.isEmpty, startQueue == nil, !list else {
                return .failure(.init(text("--pause-all and --resume-all work on their own.")))
            }
            var request = BrowserRequest(type: "command")
            request.command = .init(action: action)
            return .success(.send(request))
        }
        if list {
            guard addresses.isEmpty, startQueue == nil else { return .failure(.init(text("--list can't be combined with addresses or --start-queue."))) }
            return .success(.list)
        }
        if let startQueue {
            guard addresses.isEmpty else { return .failure(.init(text("--start-queue doesn't take addresses; add them first, with --later."))) }
            var request = BrowserRequest(type: "command")
            request.command = .init(startQueue: startQueue)
            return .success(.send(request))
        }
        let cleaned = addresses.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return .failure(.init(text("No address given. See --help."))) }
        let bad = cleaned.filter { text in
            guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return true }
            return !DownloadItem.schemes.contains(scheme) || (url.host ?? "").isEmpty
        }
        guard bad.isEmpty else {
            let shown = bad.prefix(3).joined(separator: ", ") + (bad.count > 3 ? ", …" : "")
            return .failure(.init(text("Not a web or FTP address: \(shown)")))
        }
        guard cleaned.count <= IncomingBatch.maxLinks else { return .failure(.init(text("At most \(IncomingBatch.maxLinks) addresses at once."))) }
        if let name {
            guard cleaned.count == 1 else { return .failure(.init(text("--name works with one address only."))) }
            guard FileNaming.sanitize(name) == name else { return .failure(.init(text("“\(name)” can't be used as a file name."))) }
        }
        if quit, mode == "later" { return .failure(.init(text("--quit-when-done needs downloads that start (not --later)."))) }
        if let referrer, URL(string: referrer).flatMap({ ["http", "https"].contains($0.scheme?.lowercased() ?? "") }) != true {
            return .failure(.init(text("The referrer must be a web address.")))
        }
        var folderPath: String?
        if let folder {
            let expanded = (folder as NSString).expandingTildeInPath
            let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded, isDirectory: true)
                : directory.appendingPathComponent(expanded, isDirectory: true)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue {
                return .failure(.init(text("\(url.path) is a file, not a folder.")))
            }
            folderPath = url.standardizedFileURL.path
        }
        var request = BrowserRequest(type: "download", kind: "cli",
                                     items: cleaned.map { BrowserRequest.Link(url: $0, fileName: name, referrer: referrer) },
                                     browser: "command line")
        request.command = .init(folder: folderPath, start: mode ?? "ask", queue: queue, quitWhenDone: quit ? true : nil)
        return .success(.send(request))
    }

    /// Every non-empty line of standard input.
    public static func readStandardInput() -> [String] {
        var lines: [String] = []
        while let line = readLine() { lines.append(line) }
        return lines
    }

    /// The download list as text, one download per line.
    public static func listText(_ state: SavedState?) -> String {
        guard let state else { return text("No download list yet (\(Branding.appName) hasn't saved one).") }
        let items = state.items.filter { $0.awaitingStart != true }
        guard !items.isEmpty else { return text("The download list is empty.") }
        let bytes = ByteCountFormatter()
        bytes.countStyle = .file
        return items.map { item in
            let size: String
            if let total = item.totalBytes {
                size = item.status == .completed ? bytes.string(fromByteCount: total)
                    : text("\(bytes.string(fromByteCount: item.receivedBytes)) of \(bytes.string(fromByteCount: total))")
            } else {
                size = item.receivedBytes > 0 ? bytes.string(fromByteCount: item.receivedBytes) : "–"
            }
            let status = statusName(item.status)
            let width = max(12, DownloadStatus.allNames.map { statusName($0).count }.max() ?? 0)
            return "\(status.padding(toLength: width, withPad: " ", startingAt: 0)) \(size.padding(toLength: 22, withPad: " ", startingAt: 0)) "
                + "\(item.displayName)"
        }.joined(separator: "\n")
    }

    /// A download's state, as a word in the list.
    static func statusName(_ status: DownloadStatus) -> String {
        switch status {
        case .queued: return text("Queued", comment: "A download's state in the command-line list")
        case .downloading: return text("Downloading", comment: "A download's state in the command-line list")
        case .paused: return text("Paused", comment: "A download's state in the command-line list")
        case .completed: return text("Completed", comment: "A download's state in the command-line list")
        case .failed: return text("Failed", comment: "A download's state in the command-line list")
        }
    }
}

extension DownloadStatus {
    static let allNames: [DownloadStatus] = [.queued, .downloading, .paused, .completed, .failed]
}
