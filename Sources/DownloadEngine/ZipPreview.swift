import Foundation

/// Lists what a .zip on a server holds without downloading it: a zip keeps its table of contents (the
/// "central directory") at the end, so two small byte-range requests are enough. Format: PKWARE APPNOTE.TXT.
public enum ZipPreview {
    public struct Entry: Hashable, Sendable {
        public var name: String
        public var size: Int64
        public var compressedSize: Int64
        public var isFolder: Bool { name.hasSuffix("/") }
    }

    public enum Failure: LocalizedError, Equatable {
        case noRanges
        case notZip
        case tooBig

        public var errorDescription: String? {
            switch self {
            case .noRanges: String(localized: "The server doesn't send parts of files, so the contents can't be listed before downloading.")
            case .notZip: String(localized: "This doesn't look like a zip archive.")
            case .tooBig: String(localized: "The archive's list of contents is too large to preview.")
            }
        }
    }

    /// The archive's entries, in the order the archive lists them.
    public static func entries(of url: URL, headers: [String: String] = [:], session: URLSession = .inMemory) async throws -> [Entry] {
        // The end record is 22 bytes plus a comment of up to 64 KB.
        let (tail, total) = try await range(url, suffix: 65_557, headers: headers, session: session)
        guard let end = endRecord(in: tail) else { throw Failure.notZip }
        var directoryOffset = end.offset, directorySize = end.size
        if let zip64 = zip64Location(in: tail, before: end.position) {
            // Large archives point to a ZIP64 end record instead.
            let tailStart = total - Int64(tail.count)
            let record: Data
            if zip64 >= tailStart {
                record = tail.subdata(in: Int(zip64 - tailStart)..<tail.count)
            } else {
                record = try await range(url, from: zip64, length: 56, headers: headers, session: session)
            }
            guard record.count >= 56, record.u32(0) == 0x0606_4b50 else { throw Failure.notZip }
            directorySize = Int64(record.u64(40))
            directoryOffset = Int64(record.u64(48))
        }
        guard directorySize <= 32_000_000 else { throw Failure.tooBig }
        let tailStart = total - Int64(tail.count)
        let directory: Data
        if directoryOffset >= tailStart, directoryOffset + directorySize <= total {
            let start = Int(directoryOffset - tailStart)
            directory = tail.subdata(in: start..<start + Int(directorySize))
        } else {
            directory = try await range(url, from: directoryOffset, length: directorySize, headers: headers, session: session)
        }
        return try parseDirectory(directory)
    }

    // MARK: Parsing

    struct EndRecord { var position: Int; var size: Int64; var offset: Int64 }

    /// The "end of central directory" record, searched from the end (a comment may follow it).
    static func endRecord(in data: Data) -> EndRecord? {
        guard data.count >= 22 else { return nil }
        var i = data.count - 22
        while i >= 0 {
            if data.u32(i) == 0x0605_4b50 {
                return EndRecord(position: i, size: Int64(data.u32(i + 12)), offset: Int64(data.u32(i + 16)))
            }
            i -= 1
        }
        return nil
    }

    /// Where the ZIP64 end record is, when the 20-byte ZIP64 locator sits right before the end record.
    static func zip64Location(in data: Data, before end: Int) -> Int64? {
        let at = end - 20
        guard at >= 0, data.u32(at) == 0x0706_4b50 else { return nil }
        return Int64(data.u64(at + 8))
    }

    static func parseDirectory(_ data: Data) throws -> [Entry] {
        var entries: [Entry] = []
        var i = 0
        while i + 46 <= data.count, data.u32(i) == 0x0201_4b50 {
            let flags = data.u16(i + 8)
            var compressed = Int64(data.u32(i + 20))
            var size = Int64(data.u32(i + 24))
            let nameLength = Int(data.u16(i + 28)), extraLength = Int(data.u16(i + 30)), commentLength = Int(data.u16(i + 32))
            let nameStart = i + 46
            guard nameStart + nameLength + extraLength + commentLength <= data.count else { throw Failure.notZip }
            let nameData = data.subdata(in: nameStart..<nameStart + nameLength)
            // Bit 11: UTF-8 names. Older archives use the DOS code page; Latin-1 reads them close enough.
            let name = (flags & 0x0800 != 0 ? String(data: nameData, encoding: .utf8) : nil)
                ?? String(data: nameData, encoding: .utf8) ?? String(decoding: nameData, as: UTF8.self)
            // ZIP64 sizes live in extra field 0x0001 when the 32-bit ones are full.
            var e = nameStart + nameLength
            let extraEnd = e + extraLength
            while e + 4 <= extraEnd {
                let id = data.u16(e), length = Int(data.u16(e + 2))
                if id == 0x0001 {
                    var p = e + 4
                    if size == 0xFFFF_FFFF, p + 8 <= e + 4 + length { size = Int64(data.u64(p)); p += 8 }
                    if compressed == 0xFFFF_FFFF, p + 8 <= e + 4 + length { compressed = Int64(data.u64(p)) }
                }
                e += 4 + length
            }
            entries.append(Entry(name: name, size: size, compressedSize: compressed))
            i = extraEnd + commentLength
        }
        guard !entries.isEmpty || data.isEmpty else { throw Failure.notZip }
        return entries
    }

    // MARK: Requests

    private static func range(_ url: URL, suffix: Int, headers: [String: String], session: URLSession) async throws -> (Data, Int64) {
        let (data, response) = try await fetch(url, range: "bytes=-\(suffix)", headers: headers, session: session)
        guard response.statusCode == 206, let total = ResponseFacts(status: 206, headers: headerMap(response)).totalBytes else {
            throw Failure.noRanges
        }
        return (data, total)
    }

    private static func range(_ url: URL, from: Int64, length: Int64, headers: [String: String], session: URLSession) async throws -> Data {
        let (data, response) = try await fetch(url, range: "bytes=\(from)-\(from + length - 1)", headers: headers, session: session)
        guard response.statusCode == 206, data.count == length else { throw Failure.noRanges }
        return data
    }

    private static func fetch(_ url: URL, range: String, headers: [String: String], session: URLSession) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue(range, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if request.value(forHTTPHeaderField: "User-Agent") == nil, let agent = DownloadTask.userAgent {
            request.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 200 { throw Failure.noRanges }
        return (data, http)
    }

    private static func headerMap(_ response: HTTPURLResponse) -> [String: String] {
        response.allHeaderFields.reduce(into: [:]) { $0["\($1.key)"] = "\($1.value)" }
    }
}

private extension Data {
    func u16(_ at: Int) -> UInt16 { UInt16(self[startIndex + at]) | UInt16(self[startIndex + at + 1]) << 8 }
    func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) | UInt32(u16(at + 2)) << 16 }
    func u64(_ at: Int) -> UInt64 { UInt64(u32(at)) | UInt64(u32(at + 4)) << 32 }
}
