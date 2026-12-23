import Foundation

/// Where the grabber saves what it downloads.
public struct GrabberSaving: Codable, Hashable, Sendable {
    public enum Layout: String, Codable, Sendable, CaseIterable {
        /// One folder that copies the site's folders: this site at the top, other sites in a folder named after them.
        case mirror
        /// Every file straight into one folder.
        case oneFolder
        /// Each file into its category's folder, like ordinary downloads.
        case byCategory
        /// Every file into the folder of one category (`categoryID`), and filed under it.
        case oneCategory
    }
    public var layout: Layout = .mirror
    public var folder: URL
    /// After downloading, point links in saved pages at the saved copies (others at their web addresses).
    public var convertLinks = true
    /// Replace files already there (they go to the Trash) instead of saving under a new name.
    public var overwrite = false
    /// Files downloaded at the same time, 1–10.
    public var filesAtOnce = 4
    /// The category for `.oneCategory`.
    public var categoryID: String?

    public init(folder: URL) { self.folder = folder }
}

/// What makes a group in the download list a grabber project's downloads.
public struct GrabberGroupInfo: Codable, Hashable, Sendable {
    public var projectID: UUID?
    public var convertLinks: Bool
    public var layout: GrabberSaving.Layout
    public init(projectID: UUID?, convertLinks: Bool, layout: GrabberSaving.Layout) {
        self.projectID = projectID; self.convertLinks = convertLinks; self.layout = layout
    }
}

public enum GrabberPaths {
    /// A file's place in a mirrored folder, as path components: its folders on the site, then its name.
    /// Files on other sites go under a folder named after the site.
    public static func mirror(_ file: GrabberFile, scope: SiteScope) -> [String] {
        var folders = file.url.path.split(separator: "/", omittingEmptySubsequences: true).map {
            FileNaming.sanitize(String($0).removingPercentEncoding ?? String($0)) ?? "_"
        }
        if !file.url.hasDirectoryPath, !folders.isEmpty { folders.removeLast() }
        if !scope.isStartSite(file.url) {
            var host = file.url.host ?? "site"
            if let port = file.url.port { host += "_\(port)" }
            folders.insert(FileNaming.sanitize(host) ?? "site", at: 0)
        }
        return folders + [file.fileName]
    }

    /// `to` relative to the folder holding `from`, percent-encoded for use in a link.
    public static func relativeLink(from page: URL, to target: URL) -> String {
        let a = page.deletingLastPathComponent().standardizedFileURL.pathComponents
        let b = target.standardizedFileURL.pathComponents
        var common = 0
        while common < a.count, common < b.count - 1, a[common] == b[common] { common += 1 }
        let up = Array(repeating: "..", count: a.count - common)
        let down = b[common...].map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#;"))) ?? $0 }
        return (up + down).joined(separator: "/")
    }
}

extension HTMLLinks {
    static let linkAttributes: [String: Set<String>] = [
        "a": ["href"], "area": ["href"], "link": ["href"], "frame": ["src"], "iframe": ["src"],
        "img": ["src", "data-src"], "input": ["src"], "embed": ["src"], "source": ["src"], "track": ["src"],
        "video": ["src", "poster"], "audio": ["src"], "script": ["src"], "object": ["data"],
        "body": ["background"], "table": ["background"], "td": ["background"], "th": ["background"], "tr": ["background"],
    ]

    /// Rewrites the addresses in a page's links, sources and styles. `replace` gets each resolved address and
    /// returns the text to put instead, or nil to leave it. A `<base>` is pointed at the page itself so the new
    /// links resolve from where the page is saved. Fragments (`#part`) are kept.
    public static func rewrite(_ html: String, base pageURL: URL, _ replace: (URL) -> String?) -> String {
        let scalars = Array(html.unicodeScalars)
        var base = pageURL
        var edits: [(Range<Int>, String)] = []
        func swap(_ raw: String) -> String? {
            let parts = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            guard let url = resolve(raw, against: base), let text = replace(url) else { return nil }
            return parts.count > 1 && !text.contains("#") ? text + "#" + parts[1] : text
        }
        func edit(_ span: Span, _ text: String) {
            let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
            edits.append((span.range, span.quoted ? escaped : "\"" + escaped + "\""))
        }
        func css(_ text: String) -> String {
            var out = text
            for raw in Set(cssURLs(text)) {
                if let new = swap(raw) { out = out.replacingOccurrences(of: raw, with: new) }
            }
            return out
        }

        var i = 0
        while i < scalars.count {
            guard scalars[i] == "<" else { i += 1; continue }
            if i + 3 < scalars.count, scalars[i + 1] == "!", scalars[i + 2] == "-", scalars[i + 3] == "-" {
                var j = i + 4
                while j + 2 < scalars.count, !(scalars[j] == "-" && scalars[j + 1] == "-" && scalars[j + 2] == ">") { j += 1 }
                i = j + 3
                continue
            }
            guard let tag = readTag(scalars, i) else { i += 1; continue }
            if tag.name == "base", let href = tag.attributes["href"], let span = tag.spans["href"] {
                if let url = resolve(href, against: pageURL) { base = url }
                edit(span, "./")
            }
            for key in linkAttributes[tag.name] ?? [] {
                if let value = tag.attributes[key], let span = tag.spans[key], let new = swap(value) { edit(span, new) }
            }
            if let set = tag.attributes["srcset"], let span = tag.spans["srcset"] {
                let rewritten = set.split(separator: ",").map { candidate -> String in
                    let bits = candidate.split(separator: " ", omittingEmptySubsequences: true)
                    guard let first = bits.first, let new = swap(String(first)) else { return String(candidate) }
                    return ([new] + bits.dropFirst().map(String.init)).joined(separator: " ")
                }.joined(separator: ", ")
                edit(span, rewritten)
            }
            if let style = tag.attributes["style"], let span = tag.spans["style"] {
                let new = css(style)
                if new != style { edit(span, new) }
            }
            if tag.name == "style", !tag.selfClosing {
                var j = tag.end
                while j + 7 < scalars.count, !(scalars[j] == "<" && scalars[j + 1] == "/" && String(String.UnicodeScalarView(scalars[(j + 2)..<(j + 7)])).lowercased() == "style") { j += 1 }
                let end = min(j, scalars.count)
                let text = String(String.UnicodeScalarView(scalars[tag.end..<end]))
                let new = css(text)
                if new != text { edits.append((tag.end..<end, new)) }
                i = end
                continue
            }
            if tag.name == "script", !tag.selfClosing {
                // Script text is left alone; skip to its end so nothing in it is read as a tag.
                var j = tag.end
                while j + 8 < scalars.count, !(scalars[j] == "<" && scalars[j + 1] == "/" && String(String.UnicodeScalarView(scalars[(j + 2)..<(j + 8)])).lowercased() == "script") { j += 1 }
                i = max(j, tag.end)
                continue
            }
            i = tag.end
        }

        guard !edits.isEmpty else { return html }
        var out = String.UnicodeScalarView()
        var at = 0
        for (range, text) in edits.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) where range.lowerBound >= at {
            out.append(contentsOf: scalars[at..<range.lowerBound])
            out.append(contentsOf: text.unicodeScalars)
            at = range.upperBound
        }
        out.append(contentsOf: scalars[at...])
        return String(out)
    }
}

public enum GrabberSync {
    /// The files worth downloading again: new ones, ones whose size or version marks changed since the
    /// last exploration, and ones whose saved copy is gone. A file whose server gives no size and no
    /// version marks counts as changed (there's no way to tell).
    public static func changed(_ files: [GrabberFile], since previous: [GrabberFile], savedCopy: (GrabberFile) -> URL?) -> [GrabberFile] {
        let before = Dictionary(previous.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
        return files.filter { file in
            guard let old = before[file.url], let copy = savedCopy(old), FileManager.default.fileExists(atPath: copy.path) else { return true }
            if file.size == nil, file.etag == nil, file.lastModified == nil { return true }
            return file.size != old.size || file.etag != old.etag || file.lastModified != old.lastModified
        }
    }
}

extension DownloadCenter {
    /// Adds the grabber's chosen files as one entry in the list, downloaded `filesAtOnce` at a time.
    @discardableResult
    public func addGrab(title: String, address: URL, files: [GrabberFile], rules: GrabberRules, saving: GrabberSaving,
                       projectID: UUID? = nil, headers: [String: String] = [:], start: Bool = true) -> UUID {
        var group = DownloadGroup(title: title, address: address, folder: saving.folder,
                                  maxSimultaneous: max(1, min(10, saving.filesAtOnce)))
        group.grabber = GrabberGroupInfo(projectID: projectID, convertLinks: saving.convertLinks, layout: saving.layout)
        groups.append(group)
        let scope = SiteScope(rules: rules)
        var used = Set<String>()
        let chosenCategory = saving.layout == .oneCategory ? saving.categoryID.flatMap { id in categories.first { $0.id == id } } : nil
        for file in files {
            var folder: URL?
            var name = file.fileName
            switch saving.layout {
            case .mirror:
                let parts = GrabberPaths.mirror(file, scope: scope)
                folder = parts.dropLast().reduce(saving.folder) { $0.appendingPathComponent($1, isDirectory: true) }
                name = parts.last ?? file.fileName
            case .oneFolder:
                folder = saving.folder
            case .byCategory:
                folder = nil
            case .oneCategory:
                folder = chosenCategory.map { self.folder(for: $0) }
            }
            // Two addresses can map to one name (e.g. the same file on two sites in one folder): keep both.
            if let f = folder {
                var candidate = name, n = 2
                while used.contains(f.appendingPathComponent(candidate).standardizedFileURL.path.lowercased()) {
                    let ext = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
                    candidate = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
                    n += 1
                }
                name = candidate
                used.insert(f.appendingPathComponent(name).standardizedFileURL.path.lowercased())
            }
            add(url: file.url, fileName: name, folder: folder, categoryID: chosenCategory?.id, referrer: file.foundOn.absoluteString,
                headers: SiteCookies.headers(headers, for: file.url, start: address),
                note: file.text, start: start, groupID: group.id, replacing: saving.overwrite)
        }
        return group.id
    }

    /// Points links in a grabber entry's saved pages at the saved copies; links to anything not saved become
    /// full web addresses so they still work offline-first. Returns how many pages were rewritten.
    @discardableResult
    public func convertGrabbedLinks(groupID: UUID) -> Int {
        let done = items.filter { $0.groupID == groupID && $0.status == .completed }
        var saved: [String: URL] = [:]
        for item in done { saved[HTMLLinks.normalized(item.url).absoluteString] = item.destination }
        var count = 0
        for item in done where ["html", "htm", "shtml", "xhtml"].contains(item.destination.pathExtension.lowercased()) {
            let page = item.destination
            guard let data = try? Data(contentsOf: page), data.count < 32 << 20 else { continue }
            let utf8 = String(data: data, encoding: .utf8)
            guard let html = utf8 ?? String(data: data, encoding: .isoLatin1) else { continue }
            let rewritten = HTMLLinks.rewrite(html, base: item.url) { url in
                if let local = saved[url.absoluteString] { return GrabberPaths.relativeLink(from: page, to: local) }
                return url.absoluteString
            }
            guard rewritten != html, let out = rewritten.data(using: utf8 != nil ? .utf8 : .isoLatin1) else { continue }
            if (try? out.write(to: page, options: .atomic)) != nil { count += 1 }
        }
        // Stylesheets: their url(...) references, the same way.
        for item in done where item.destination.pathExtension.lowercased() == "css" {
            let sheet = item.destination
            guard let data = try? Data(contentsOf: sheet), data.count < 8 << 20,
                  let css = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { continue }
            var out = css
            for raw in Set(HTMLLinks.cssURLs(css)) {
                guard let url = HTMLLinks.resolve(raw, against: item.url) else { continue }
                let new = saved[url.absoluteString].map { GrabberPaths.relativeLink(from: sheet, to: $0) } ?? url.absoluteString
                out = out.replacingOccurrences(of: raw, with: new)
            }
            if out != css, (try? Data(out.utf8).write(to: sheet, options: .atomic)) != nil { count += 1 }
        }
        return count
    }
}
