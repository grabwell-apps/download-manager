import DownloadEngine
import Foundation

/// The folder the native host drops browser requests into and the app picks them up from.
///
/// A file per request means the host never has to talk to the app directly: if the app is not
/// running yet, the request waits until it starts. Files are written under a temporary name and
/// renamed, so the app never reads half a file. The folder is private to the user (0700).
public struct Spool: Sendable {
    public let folder: URL

    public init(folder: URL = Branding.supportFolder.appendingPathComponent("Incoming", isDirectory: true)) {
        self.folder = folder
    }

    /// Requests older than this are discarded rather than acted on (e.g. left over from a crash).
    public static let maxAge: TimeInterval = 24 * 3600

    public func prepare() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// Saves a request. Returns its file.
    @discardableResult
    public func write(_ request: BrowserRequest) throws -> URL {
        try prepare()
        let data = try JSONEncoder().encode(request)
        let name = String(format: "%.6f-%@", Date().timeIntervalSince1970, UUID().uuidString)
        let temp = folder.appendingPathComponent(name + ".tmp")
        let final = folder.appendingPathComponent(name + ".json")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.moveItem(at: temp, to: final)
        return final
    }

    /// Reads and deletes every waiting request, oldest first. Unreadable or stale files are deleted too.
    public func takeAll(now: Date = Date()) -> [BrowserRequest] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        var out: [BrowserRequest] = []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if file.pathExtension == "json" {
                defer { try? fm.removeItem(at: file) }
                guard now.timeIntervalSince(modified) < Self.maxAge,
                      let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int, size <= NativeMessaging.maxIncoming,
                      let data = try? Data(contentsOf: file),
                      let request = try? JSONDecoder().decode(BrowserRequest.self, from: data) else { continue }
                out.append(request)
            } else if now.timeIntervalSince(modified) > 60 {
                try? fm.removeItem(at: file) // abandoned temporary file
            }
        }
        return out
    }
}

/// Calls back on the main queue whenever files appear in the spool folder.
public final class SpoolWatcher {
    public let spool: Spool
    private var source: DispatchSourceFileSystemObject?
    private let onRequests: ([BrowserRequest]) -> Void

    public init(spool: Spool = Spool(), onRequests: @escaping ([BrowserRequest]) -> Void) {
        self.spool = spool
        self.onRequests = onRequests
    }

    public func start() {
        guard source == nil else { return }
        try? spool.prepare()
        let fd = open(spool.folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.drain() }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
        drain() // anything that arrived before we started
    }

    public func stop() {
        source?.cancel()
        source = nil
    }

    private func drain() {
        let requests = spool.takeAll()
        if !requests.isEmpty { onRequests(requests) }
    }

    deinit { source?.cancel() }
}
