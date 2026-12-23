import Foundation
import UniformTypeIdentifiers

/// Splits a file into byte ranges for parallel connections.
///
/// Our approach: start with one connection for the whole file. Each time a connection is free,
/// it takes the second half of the range with the most bytes left, as long as both halves stay
/// above a minimum size. Fast connections therefore keep taking work from slow ones, and the
/// download never waits on one straggler for long.
public enum SegmentPlanner {
    public static let minimumSplit: Int64 = 512 * 1024

    /// The initial plan: one segment covering the whole file.
    public static func initial(totalBytes: Int64) -> [Segment] {
        totalBytes > 0 ? [Segment(start: 0, end: totalBytes - 1)] : []
    }

    /// Splits the segment with the most remaining bytes, skipping those already being worked on
    /// only if `busy` says they can't be split. Returns the index of the new segment, or nil if
    /// nothing is big enough to split.
    ///
    /// - Parameters:
    ///   - busy: indexes of segments that have a connection. A busy segment is split by shrinking its
    ///     end; its connection stops when it reaches the new end.
    ///   - inFlight: per busy segment, bytes requested past `nextOffset` that may still arrive. The
    ///     split point stays clear of them.
    public static func split(_ segments: inout [Segment], busy: Set<Int>, minimum: Int64 = minimumSplit) -> Int? {
        // An idle, unfinished segment comes first: it needs a connection, not a split.
        if let idle = segments.indices.first(where: { !segments[$0].isComplete && !busy.contains($0) }) {
            return idle
        }
        guard let index = segments.indices
            .filter({ segments[$0].remaining >= 2 * minimum })
            .max(by: { segments[$0].remaining < segments[$1].remaining }) else { return nil }
        let s = segments[index]
        let half = s.remaining / 2
        let newStart = s.nextOffset + (s.remaining - half)
        let newSegment = Segment(start: newStart, end: s.end)
        segments[index].end = newStart - 1
        segments.append(newSegment)
        return segments.count - 1
    }
}

/// What a response tells us, parsed from its headers.
public struct ResponseFacts: Equatable, Sendable {
    public var status: Int
    public var totalBytes: Int64?
    /// True for a 206 whose Content-Range starts where we asked.
    public var isPartial: Bool
    public var rangeStart: Int64?
    public var acceptsRanges: Bool
    public var etag: String?
    public var lastModified: String?
    public var mimeType: String?
    public var suggestedName: String?

    public init(status: Int, headers: [String: String]) {
        var h: [String: String] = [:]
        for (k, v) in headers { h[k.lowercased()] = v }
        self.status = status
        etag = h["etag"]
        lastModified = h["last-modified"]
        mimeType = h["content-type"].map { String($0.split(separator: ";")[0]).trimmingCharacters(in: .whitespaces).lowercased() }
        suggestedName = h["content-disposition"].flatMap(FileNaming.name(fromContentDisposition:))
        isPartial = false
        rangeStart = nil
        acceptsRanges = h["accept-ranges"]?.lowercased().contains("bytes") == true
        if status == 206, let range = h["content-range"], let parsed = Self.parseContentRange(range) {
            isPartial = true
            acceptsRanges = true
            rangeStart = parsed.start
            totalBytes = parsed.total
        } else if status == 200, let length = h["content-length"].flatMap({ Int64($0) }) {
            totalBytes = length
        }
    }

    /// "bytes 0-99/1234" → (0, 1234). The total is nil for "*".
    static func parseContentRange(_ value: String) -> (start: Int64, total: Int64?)? {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard v.lowercased().hasPrefix("bytes") else { return nil }
        let rest = v.dropFirst(5).trimmingCharacters(in: .whitespaces)
        let parts = rest.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let dash = parts[0].firstIndex(of: "-"),
              let start = Int64(parts[0][..<dash]) else { return nil }
        return (start, Int64(parts[1]))
    }
}

public enum FileNaming {
    /// File name from a Content-Disposition header; prefers the RFC 5987 `filename*` form.
    public static func name(fromContentDisposition value: String) -> String? {
        var plain: String?
        for part in value.split(separator: ";") {
            let p = part.trimmingCharacters(in: .whitespaces)
            let lower = p.lowercased()
            if lower.hasPrefix("filename*=") {
                var v = String(p.dropFirst("filename*=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                // charset'language'percent-encoded
                if let quote = v.range(of: "'", options: .backwards) { v = String(v[quote.upperBound...]) }
                if let decoded = v.removingPercentEncoding, let clean = sanitize(decoded) { return clean }
            } else if lower.hasPrefix("filename=") {
                let v = String(p.dropFirst("filename=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                plain = sanitize(v)
            }
        }
        return plain
    }

    /// Last path component of a URL, decoded, if it looks like a file name.
    public static func name(fromURL url: URL) -> String? {
        let last = url.lastPathComponent
        guard !last.isEmpty, last != "/" else { return nil }
        return sanitize(last.removingPercentEncoding ?? last)
    }

    /// Picks a name: the server's suggestion, else the URL's, else the host; then makes sure it has an
    /// extension that fits the MIME type when it has none.
    /// `firstBytes`: the start of the file, if read; used when the server's type is vague and the name has no
    /// extension or a script's (see `FileSignature`).
    public static func choose(suggested: String?, url: URL, mimeType: String?, firstBytes: [UInt8]? = nil) -> String {
        var name = suggested ?? name(fromURL: url) ?? sanitize(url.host ?? "") ?? "download"
        if let firstBytes, FileSignature.wouldHelp(name: name, mimeType: mimeType),
           let found = FileSignature.fileExtension(for: firstBytes) {
            let ext = (name as NSString).pathExtension
            return (ext.isEmpty ? name : (name as NSString).deletingPathExtension) + "." + found
        }
        if (name as NSString).pathExtension.isEmpty, let mimeType,
           let ext = UTType(mimeType: mimeType)?.preferredFilenameExtension {
            name += "." + ext
        }
        return name
    }

    /// Invisible characters that change the direction text is shown in. In a file name they can disguise its type
    /// ("fdp.exe" shown as "exe.pdf"), so names never keep them (like the original, for names taken from titles).
    static let directionMarks: Set<UInt32> = [0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
                                               0x2066, 0x2067, 0x2068, 0x2069]

    /// Removes path separators, direction marks and characters Finder can't show; trims to 200 characters.
    public static func sanitize(_ raw: String) -> String? {
        var s = raw.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        s = String(s.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 && !directionMarks.contains($0.value) })
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        guard !s.isEmpty else { return nil }
        if s.count > 200 {
            let ext = (s as NSString).pathExtension
            let stem = String((s as NSString).deletingPathExtension.prefix(190))
            s = ext.isEmpty ? stem : stem + "." + ext
        }
        return s
    }

    /// "name.ext", or "name (2).ext" etc. if something already has that name (or is reserved).
    public static func unique(_ name: String, in folder: URL, reserved: Set<String> = [],
                              exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> String {
        func taken(_ n: String) -> Bool {
            reserved.contains(n) || exists(folder.appendingPathComponent(n)) || exists(folder.appendingPathComponent(n + DownloadItem.partialSuffix))
        }
        guard taken(name) else { return name }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for i in 2...9999 {
            let candidate = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
            if !taken(candidate) { return candidate }
        }
        return UUID().uuidString + (ext.isEmpty ? "" : "." + ext)
    }
}

/// A category sorts files into a folder by extension, or by the site they come from.
public struct Category: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var symbol: String
    public var extensions: [String]
    /// nil means a subfolder named after the category inside the default download folder.
    public var folder: URL?
    /// Sites whose files belong here whatever their type: "example.com" (and its subdomains), or patterns with `*`
    /// like "*.example.com/videos/*". A site match wins over an extension match.
    public var sites: [String]?
    /// The folder becomes whichever folder was last chosen for a file of this category in the start window.
    public var rememberLastFolder: Bool?

    public init(id: String, name: String, symbol: String, extensions: [String], folder: URL? = nil) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.extensions = extensions
        self.folder = folder
    }

    public static let defaults: [Category] = [
        Category(id: "archives", name: String(localized: "Archives"), symbol: "archivebox",
                 extensions: ["zip", "rar", "7z", "gz", "tgz", "bz2", "xz", "tar", "dmg", "iso", "sit", "zst"]),
        Category(id: "documents", name: String(localized: "Documents"), symbol: "doc.text",
                 extensions: ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "txt", "rtf", "epub", "csv", "odt"]),
        Category(id: "music", name: String(localized: "Music"), symbol: "music.note",
                 extensions: ["mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "aiff", "alac"]),
        Category(id: "programs", name: String(localized: "Programs"), symbol: "app.badge",
                 extensions: ["pkg", "app", "exe", "msi", "deb", "rpm", "apk", "appimage", "jar"]),
        Category(id: "video", name: String(localized: "Video"), symbol: "film",
                 extensions: ["mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "mpg", "mpeg", "ts"]),
        Category(id: "images", name: String(localized: "Images"), symbol: "photo",
                 extensions: ["jpg", "jpeg", "png", "gif", "heic", "webp", "tiff", "bmp", "svg", "raw"]),
    ]

    /// The category for a file: one whose sites cover its address, else one listing its extension.
    public static func match(fileName: String, url: URL? = nil, in categories: [Category]) -> Category? {
        if let url, let bySite = categories.first(where: { $0.covers(url) }) { return bySite }
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        return categories.first { $0.extensions.contains(ext) }
    }

    /// Whether one of `sites` covers the address. A plain name ("example.com") covers that host and its
    /// subdomains; a pattern with `*` or a path is matched against "host/path".
    public func covers(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), let sites, !sites.isEmpty else { return false }
        for raw in sites {
            var site = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if let r = site.range(of: "://") { site = String(site[r.upperBound...]) }
            guard !site.isEmpty else { continue }
            if !site.contains("*"), !site.contains("/") {
                if host == site || host.hasSuffix("." + site) { return true }
            } else if MaskList(site).matches(address: url) || MaskList(site + "/*").matches(address: url) {
                return true
            }
        }
        return false
    }

    /// A new, empty category with an id of its own.
    public static func new(name: String) -> Category {
        Category(id: "custom-" + UUID().uuidString.prefix(8).lowercased(), name: name, symbol: "folder", extensions: [])
    }
}

/// Expands a URL pattern with one `*` into numbered or lettered URLs:
/// `https://example.com/img*.jpg` from 1 to 12, padded to 3 digits → img001.jpg … img012.jpg.
public enum BatchPattern {
    public static let limit = 1000

    public enum Range: Equatable, Sendable {
        case numbers(from: Int, to: Int, width: Int)
        case letters(from: Character, to: Character)
    }

    public enum Failure: Error, Equatable {
        case noWildcard, tooManyWildcards, invalidRange, tooMany(Int), invalidURL
    }

    public static func expand(_ pattern: String, _ range: Range) throws -> [URL] {
        let stars = pattern.filter { $0 == "*" }.count
        if stars == 0 { throw Failure.noWildcard }
        if stars > 1 { throw Failure.tooManyWildcards }
        var values: [String] = []
        switch range {
        case let .numbers(from, to, width):
            guard from >= 0, to >= from else { throw Failure.invalidRange }
            let count = to - from + 1
            if count > limit { throw Failure.tooMany(count) }
            values = (from...to).map { n in
                let s = String(n)
                return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
            }
        case let .letters(from, to):
            guard let a = from.asciiValue, let b = to.asciiValue, from.isLetter, to.isLetter, a <= b,
                  from.isUppercase == to.isUppercase else { throw Failure.invalidRange }
            values = (a...b).map { String(UnicodeScalar($0)) }
        }
        return try values.map { v in
            guard let url = URL(string: pattern.replacingOccurrences(of: "*", with: v)),
                  let scheme = url.scheme?.lowercased(), DownloadItem.schemes.contains(scheme) else { throw Failure.invalidURL }
            return url
        }
    }
}

/// Finds web addresses in text (a pasted list, a page's text, an exported list).
public enum LinkText {
    public static func urls(in text: String) -> [URL] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        var seen = Set<URL>()
        return detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match -> URL? in
            guard let url = match.url, DownloadItem.schemes.contains(url.scheme?.lowercased() ?? ""), url.host != nil,
                  seen.insert(url).inserted else { return nil }
            return url
        }
    }
}

/// Links from something dropped on the app: a web address, or a saved link file (.webloc from Safari and Finder,
/// .url from Windows and some browsers).
public enum DroppedLink {
    public static func links(from url: URL) -> [URL] {
        guard url.isFileURL else { return DownloadItem.schemes.contains(url.scheme?.lowercased() ?? "") ? [url] : [] }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count < 1_000_000 else { return [] }
        switch url.pathExtension.lowercased() {
        case "webloc":
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            return (plist?["URL"] as? String).map { LinkText.urls(in: $0) } ?? []
        case "url":
            // [InternetShortcut]\nURL=https://…
            let text = String(decoding: data, as: UTF8.self)
            let line = text.split(whereSeparator: \.isNewline).first { $0.lowercased().hasPrefix("url=") }
            return line.map { LinkText.urls(in: String($0.dropFirst(4))) } ?? []
        default:
            return []
        }
    }
}

/// The download list as a file, to move it to another Mac or keep a copy. Logins and cookies are left out.
public struct ExportedList: Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public var url: URL
        public var fileName: String
        public var folder: String
        public var referrer: String?
        public var note: String
        public var categoryID: String?
        public var queueName: String?
        public var finished: Bool
    }
    public var format = "download-list"
    public var version = 1
    public var exported: Date
    public var downloads: [Entry]

    public init(items: [DownloadItem], queues: [DownloadQueue], date: Date = Date()) {
        exported = date
        downloads = items.filter { $0.media == nil }.map { item in
            Entry(url: item.url, fileName: item.fileName, folder: item.folder.path, referrer: item.referrer, note: item.note,
                  categoryID: item.categoryID, queueName: queues.first { $0.id == item.queueID }?.name,
                  finished: item.status == .completed)
        }
    }

    /// Plain text: one address per line.
    public static func text(_ items: [DownloadItem]) -> String {
        items.filter { $0.media == nil }.map(\.url.absoluteString).joined(separator: "\n") + "\n"
    }
}

@MainActor
extension DownloadCenter {
    /// Adds an exported list's downloads (paused; finished ones are skipped unless asked). Returns how many were added.
    @discardableResult
    public func importList(_ list: ExportedList, includeFinished: Bool = false) -> Int {
        var added = 0
        for entry in list.downloads where includeFinished || !entry.finished {
            guard existing(url: entry.url) == nil else { continue }
            let queueID = entry.queueName.flatMap { name in queues.first { $0.name == name }?.id } ?? DownloadQueue.mainID
            add(url: entry.url, fileName: entry.fileName, folder: URL(fileURLWithPath: entry.folder, isDirectory: true),
                categoryID: entry.categoryID, referrer: entry.referrer, note: entry.note, queueID: queueID, start: false)
            added += 1
        }
        return added
    }
}

/// Unfinished-download files that no download in the list owns any more (left by a crash, or a list edited by hand).
public struct LeftoverParts: Sendable {
    public var files: [URL]
    public var bytes: Int64

    /// Looks in the given folders (not their subfolders) for `.partial` files and hidden `.parts` folders.
    public static func find(in folders: [URL], keeping items: [DownloadItem]) -> LeftoverParts {
        let fm = FileManager.default
        let owned = Set(items.flatMap { item -> [String] in
            [item.partialFile.standardizedFileURL.path, item.partsFolder.standardizedFileURL.path]
        })
        var files: [URL] = []
        var bytes: Int64 = 0
        var seenFolders = Set<String>()
        for folder in folders where seenFolders.insert(folder.standardizedFileURL.path).inserted {
            let entries = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey])) ?? []
            for url in entries {
                let name = url.lastPathComponent
                let isParts = name.hasPrefix(".") && name.hasSuffix(".parts")
                guard name.hasSuffix(DownloadItem.partialSuffix) || isParts, !owned.contains(url.standardizedFileURL.path) else { continue }
                files.append(url)
                bytes += size(of: url)
            }
        }
        return LeftoverParts(files: files.sorted { $0.path < $1.path }, bytes: bytes)
    }

    /// Every unfinished-download file on disk: the parts of the downloads in `items` that aren't finished, and the
    /// leftovers in `folders`. Finished files are never included. (For removing everything the app keeps.)
    public static func all(in folders: [URL], items: [DownloadItem]) -> LeftoverParts {
        let fm = FileManager.default
        var found = find(in: folders, keeping: items)
        var seen = Set(found.files.map(\.standardizedFileURL.path))
        for item in items where item.status != .completed {
            for url in [item.partialFile, item.partsFolder]
            where fm.fileExists(atPath: url.path) && seen.insert(url.standardizedFileURL.path).inserted {
                found.files.append(url)
                found.bytes += size(of: url)
            }
        }
        found.files.sort { $0.path < $1.path }
        return found
    }

    static func size(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let inside = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])?.allObjects as? [URL] ?? []
        return inside.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

/// The command run on each finished file (e.g. a virus scanner): the program's arguments,
/// written like a shell's (quotes group words), with %f standing for the file. Without %f the file goes last.
public enum ScanCommand {
    public static func arguments(_ template: String, file: String) -> [String] {
        var words: [String] = []
        var word = ""
        var inWord = false
        var quote: Character?
        for c in template {
            if let q = quote {
                if c == q { quote = nil } else { word.append(c) }
            } else if c == "\"" || c == "'" {
                quote = c
                inWord = true
            } else if c.isWhitespace {
                if inWord { words.append(word); word = ""; inWord = false }
            } else {
                word.append(c)
                inWord = true
            }
        }
        if inWord { words.append(word) }
        guard words.contains(where: { $0.contains("%f") }) else { return words + [file] }
        return words.map { $0.replacingOccurrences(of: "%f", with: file) }
    }
}

/// A downloaded playlist file (.m3u, .m3u8, .pls) that lists files to download, as opposed to an HLS stream.
public enum PlaylistFile {
    public static let extensions: Set<String> = ["m3u", "m3u8", "pls"]

    /// The addresses it lists (relative ones resolved against where it came from), or [] for a stream or no list.
    public static func links(in text: String, base: URL?) -> [URL] {
        // HLS playlists describe one stream in pieces; those are videos, handled elsewhere.
        if text.contains("#EXT-X-TARGETDURATION") || text.contains("#EXT-X-STREAM-INF") || text.contains("#EXT-X-MEDIA-SEQUENCE") { return [] }
        var seen = Set<URL>()
        var out: [URL] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            // .pls: "File1=http://…"
            if line.lowercased().hasPrefix("file"), let eq = line.firstIndex(of: "="), line[..<eq].dropFirst(4).allSatisfy(\.isNumber) {
                line = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            }
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix("["), !line.contains("=") || line.contains("://") else { continue }
            guard let url = URL(string: line, relativeTo: base)?.absoluteURL ?? URL(string: line.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "", relativeTo: base)?.absoluteURL,
                  DownloadItem.schemes.contains(url.scheme?.lowercased() ?? ""), url.host != nil, seen.insert(url).inserted else { continue }
            out.append(url)
        }
        return out
    }
}

/// Renames a set of files by a pattern: `*` becomes each file's number in the set, padded to the same width
/// ("Holiday *" → "Holiday 01.jpg" … "Holiday 12.jpg"). The original extension is kept unless the pattern has one.
/// Without a `*` the number goes at the end, so names never collide.
public enum BatchRename {
    public static func name(_ pattern: String, number: Int, count: Int, original: String) -> String {
        let trimmed = pattern.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return original }
        let width = String(max(count, 1)).count
        let digits = String(repeating: "0", count: max(0, width - String(number).count)) + String(number)
        var stem = trimmed.contains("*") ? trimmed.replacingOccurrences(of: "*", with: digits) : trimmed + " " + digits
        var ext = (original as NSString).pathExtension
        let own = (stem as NSString).pathExtension
        if !own.isEmpty, own.count <= 5, !own.contains(" ") { ext = own; stem = (stem as NSString).deletingPathExtension }
        let name = ext.isEmpty ? stem : stem + "." + ext
        return FileNaming.sanitize(name) ?? original
    }
}
