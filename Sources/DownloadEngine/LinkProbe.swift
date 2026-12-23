import Foundation

/// What a link leads to, asked before downloading (for the start window): the file's name, size and type.
public struct LinkInfo: Equatable, Sendable {
    public var fileName: String
    public var size: Int64?
    public var mimeType: String?
    public var resumable: Bool
    public var etag: String? = nil
    public var lastModified: String? = nil
}

public enum LinkProbe {
    /// Asks the server for the first bytes only and reads the answer's headers (and, when the server's type is vague,
    /// those bytes, to tell what the file is).
    public static func probe(_ url: URL, headers: [String: String] = [:], referrer: String? = nil,
                             session: URLSession = .inMemory) async throws -> LinkInfo {
        if url.scheme?.lowercased() == "ftp" { return try await probeFTP(url) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("bytes=0-\(FileSignature.headLength - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let referrer { request.setValue(referrer, forHTTPHeaderField: "Referer") }
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        if !headers.keys.contains(where: { $0.lowercased() == "user-agent" }), let agent = DownloadTask.userAgent {
            request.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200...299).contains(http.statusCode) else {
            throw NSError(domain: "LinkProbe", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey:
                String(localized: "The server answered HTTP \(http.statusCode) (\(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))).")])
        }
        let headers = http.allHeaderFields.reduce(into: [String: String]()) { $0["\($1.key)"] = "\($1.value)" }
        let facts = ResponseFacts(status: http.statusCode, headers: headers)
        let size = facts.isPartial ? facts.totalBytes : (facts.totalBytes ?? (http.expectedContentLength > 0 ? http.expectedContentLength : nil))
        let provisional = FileNaming.choose(suggested: facts.suggestedName, url: http.url ?? url, mimeType: facts.mimeType)
        var head: [UInt8]?
        if FileSignature.wouldHelp(name: facts.suggestedName ?? FileNaming.name(fromURL: http.url ?? url) ?? provisional, mimeType: facts.mimeType) {
            var read: [UInt8] = []
            for try await byte in bytes {
                read.append(byte)
                if read.count >= FileSignature.headLength { break }
            }
            head = read
        }
        return LinkInfo(fileName: FileNaming.choose(suggested: facts.suggestedName, url: http.url ?? url, mimeType: facts.mimeType, firstBytes: head),
                        size: size, mimeType: facts.mimeType, resumable: facts.isPartial && facts.rangeStart == 0,
                        etag: facts.etag, lastModified: facts.lastModified)
    }
}

/// The answer to "has the file changed on the server since it was downloaded?"
public enum VersionCheck: Equatable, Sendable {
    case unchanged
    case changed
    /// The server gave nothing to compare (no size, date or tag), or the check failed.
    case unknown(String)

    /// Compares what the server says now with what it said when the file was downloaded.
    public static func compare(before: ServerInfo?, now: LinkInfo, ignoringDateChanges: Bool = false) -> VersionCheck {
        guard let before else { return .unknown(String(localized: "Nothing was recorded about the file when it was downloaded.")) }
        var compared = false
        if let a = before.totalBytes, let b = now.size {
            if a != b { return .changed }
            compared = true
        }
        if let a = before.etag, let b = now.etag, !a.hasPrefix("W/"), !b.hasPrefix("W/") {
            if a != b { return .changed }
            compared = true
        }
        if !ignoringDateChanges, let a = before.lastModified, let b = now.lastModified {
            if a != b { return .changed }
            compared = true
        }
        return compared ? .unchanged : .unknown(String(localized: "The server doesn't say the file's size, date or version tag."))
    }
}

/// What a synchronization check found.
public struct SyncSummary: Equatable, Sendable {
    public var updated: [UUID] = []
    public var unchanged: [UUID] = []
    public var unknown: [UUID: String] = [:]
    public init() {}
}
