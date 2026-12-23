import AppKit
import DownloadEngine
import Foundation

/// Links the app's command-line tool into a folder on the user's PATH (and removes the link again).
enum CommandInstaller {
    /// Folders Terminal usually searches, in order of preference. The first that exists and is writable is used;
    /// otherwise /usr/local/bin, which needs an administrator's password.
    static let candidates = ["/opt/homebrew/bin", "/usr/local/bin"]
    static let adminFolder = "/usr/local/bin"

    enum State: Equatable {
        /// Not a built app (e.g. `swift run`): nothing to link.
        case unavailable
        case notInstalled
        case installed(at: String)
        /// A link with our name that points somewhere else (an older copy of the app, or another program).
        case elsewhere(at: String, target: String)
    }

    static var tool: URL? { Branding.commandURL }

    static func state() -> State {
        guard let tool else { return .unavailable }
        let fm = FileManager.default
        for folder in candidates {
            let link = (folder as NSString).appendingPathComponent(Branding.commandName)
            guard let target = try? fm.destinationOfSymbolicLink(atPath: link) else {
                if fm.fileExists(atPath: link) { return .elsewhere(at: link, target: link) }
                continue
            }
            let resolved = URL(fileURLWithPath: target, relativeTo: URL(fileURLWithPath: folder, isDirectory: true)).standardizedFileURL
            return resolved.path == tool.standardizedFileURL.path ? .installed(at: link) : .elsewhere(at: link, target: resolved.path)
        }
        return .notInstalled
    }

    /// Creates (or repoints) the link. Uses an administrator's password only when no candidate folder is writable.
    static func install() throws -> String {
        guard let tool else { throw CocoaError(.fileNoSuchFile) }
        let fm = FileManager.default
        // Repoint our own link where it already is; never replace someone else's program.
        if case .elsewhere(let at, let target) = state() {
            guard (try? fm.destinationOfSymbolicLink(atPath: at)) != nil, target.hasSuffix("/Contents/Helpers/\(Branding.commandName)") else {
                throw InstallError(String(localized: "\(at) already exists and isn't \(AppInfo.name)'s. Remove it first, or rename the tool in branding.env."))
            }
            if fm.isWritableFile(atPath: (at as NSString).deletingLastPathComponent) {
                try fm.removeItem(atPath: at)
                try fm.createSymbolicLink(atPath: at, withDestinationPath: tool.path)
                return at
            }
            try runAsAdmin("ln -sfn \(quoted(tool.path)) \(quoted(at))")
            return at
        }
        for folder in candidates where fm.fileExists(atPath: folder) && fm.isWritableFile(atPath: folder) {
            let link = (folder as NSString).appendingPathComponent(Branding.commandName)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: tool.path)
            return link
        }
        let link = (adminFolder as NSString).appendingPathComponent(Branding.commandName)
        try runAsAdmin("mkdir -p \(quoted(adminFolder)) && ln -sfn \(quoted(tool.path)) \(quoted(link))")
        return link
    }

    static func uninstall() throws {
        guard case .installed(let link) = state() else { return }
        if FileManager.default.isWritableFile(atPath: (link as NSString).deletingLastPathComponent) {
            try FileManager.default.removeItem(atPath: link)
        } else {
            try runAsAdmin("rm -f \(quoted(link))")
        }
    }

    struct InstallError: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// A shell word in single quotes.
    static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Runs one shell command with an administrator's password (macOS asks for it).
    private static func runAsAdmin(_ command: String) throws {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? Int) == -128 { throw CocoaError(.userCancelled) }
            throw InstallError(error[NSAppleScript.errorMessage] as? String ?? String(localized: "The link couldn't be made."))
        }
    }
}
