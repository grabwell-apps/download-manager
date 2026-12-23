import Foundation

/// A link found in a web page.
public struct PageLink: Hashable, Sendable {
    public enum Role: String, Codable, Sendable {
        /// `<a>`, `<area>`, `<frame>`, `<iframe>`: may lead to another page or to a file.
        case navigation
        /// `<img>`, `<script src>`, stylesheets, media sources, `url(...)` in styles: always a file.
        case resource
        /// Opened by a script as a popup window (`window.open(...)`).
        case popup
        /// A quoted address found in script text.
        case script
    }
    public var url: URL
    public var role: Role
    /// The link's text (for `<a>`) or `alt`/`title`, trimmed; empty when there is none.
    public var text: String

    public init(url: URL, role: Role, text: String = "") {
        self.url = url; self.role = role; self.text = text
    }
}

/// Finds links in HTML without a browser: tags and attributes, inline styles, and addresses quoted in
/// script text. Links built at run time by complex script expressions are missed (the user is told so).
public enum HTMLLinks {
    public static func extract(_ html: String, base pageURL: URL) -> [PageLink] {
        var base = pageURL
        var found: [PageLink] = []
        var seen = Set<String>()
        func add(_ raw: String, _ role: PageLink.Role, _ text: String = "", relativeTo: URL? = nil) {
            guard let url = resolve(raw, against: relativeTo ?? base) else { return }
            let key = role.rawValue + " " + url.absoluteString
            if seen.insert(key).inserted { found.append(PageLink(url: url, role: role, text: text)) }
        }

        let scalars = Array(html.unicodeScalars)
        var i = 0
        var openAnchor: (href: String, start: Int, title: String)?
        while i < scalars.count {
            guard scalars[i] == "<" else { i += 1; continue }
            // Comments.
            if match(scalars, i, "<!--") {
                i = find(scalars, from: i + 4, "-->").map { $0 + 3 } ?? scalars.count
                continue
            }
            guard let tag = readTag(scalars, i) else { i += 1; continue }
            let name = tag.name
            let a = tag.attributes
            switch name {
            case "base":
                if let href = a["href"], let url = resolve(href, against: pageURL) { base = url }
            case "a", "area":
                if let href = a["href"] {
                    if name == "a", !tag.selfClosing { openAnchor = (href, tag.end, a["title"] ?? "") }
                    else { addNavigation(href, text: a["alt"] ?? a["title"] ?? "") }
                }
                for handler in eventHandlers(a) { for raw in popupTargets(handler) { add(raw, .popup) } }
            case "/a":
                if let anchor = openAnchor {
                    var text = plainText(String(String.UnicodeScalarView(scalars[anchor.start..<i])))
                    if text.isEmpty { text = anchor.title }
                    addNavigation(anchor.href, text: text)
                    openAnchor = nil
                }
            case "frame", "iframe":
                if let src = a["src"] { add(src, .navigation) }
            case "img", "input", "embed", "source", "track", "video", "audio":
                for key in ["src", "data-src", "poster"] { if let v = a[key] { add(v, .resource, a["alt"] ?? a["title"] ?? "") } }
                if let set = a["srcset"] { for v in srcset(set) { add(v, .resource) } }
            case "object":
                if let v = a["data"] { add(v, .resource) }
            case "link":
                let rel = (a["rel"] ?? "").lowercased()
                if let href = a["href"], ["stylesheet", "icon", "shortcut icon", "apple-touch-icon", "preload", "enclosure"].contains(where: rel.contains) {
                    add(href, .resource)
                } else if let href = a["href"], rel.contains("alternate") || rel.contains("next") || rel.contains("prev") {
                    add(href, .navigation)
                }
            case "body", "table", "td", "th", "tr":
                if let v = a["background"] { add(v, .resource) }
            case "meta":
                if (a["http-equiv"] ?? "").lowercased() == "refresh", let content = a["content"],
                   let range = content.range(of: "url=", options: .caseInsensitive) {
                    add(String(content[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " '\"")), .navigation)
                }
            case "script":
                if let src = a["src"] { add(src, .resource) }
                if !tag.selfClosing {
                    let end = find(scalars, from: tag.end, "</script", caseInsensitive: true) ?? scalars.count
                    let body = String(String.UnicodeScalarView(scalars[tag.end..<end]))
                    for raw in popupTargets(body) { add(raw, .popup) }
                    for raw in quotedAddresses(body) { add(raw, .script) }
                    i = end
                    continue
                }
            case "style":
                if !tag.selfClosing {
                    let end = find(scalars, from: tag.end, "</style", caseInsensitive: true) ?? scalars.count
                    for raw in cssURLs(String(String.UnicodeScalarView(scalars[tag.end..<end]))) { add(raw, .resource) }
                    i = end
                    continue
                }
            default: break
            }
            if !name.hasPrefix("/") {
                if let style = a["style"] { for raw in cssURLs(style) { add(raw, .resource) } }
                if !["a", "area"].contains(name) {
                    for handler in eventHandlers(a) { for raw in popupTargets(handler) { add(raw, .popup) } }
                }
            }
            i = tag.end
        }
        if let anchor = openAnchor { addNavigation(anchor.href, text: anchor.title) }
        return found

        func addNavigation(_ href: String, text: String) {
            let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("javascript:") {
                for raw in popupTargets(trimmed) { add(raw, .popup, text) }
                return
            }
            add(trimmed, .navigation, text)
        }
    }

    /// Addresses in a CSS text: `url(...)` and `@import "..."`.
    public static func cssURLs(_ css: String) -> [String] {
        var out: [String] = []
        var rest = css[...]
        while let r = rest.range(of: "url(", options: .caseInsensitive) {
            guard let close = rest[r.upperBound...].firstIndex(of: ")") else { break }
            let raw = rest[r.upperBound..<close].trimmingCharacters(in: CharacterSet(charactersIn: " \t\n'\""))
            if !raw.isEmpty, !raw.lowercased().hasPrefix("data:") { out.append(raw) }
            rest = rest[close...]
        }
        rest = css[...]
        while let r = rest.range(of: "@import", options: .caseInsensitive) {
            let after = rest[r.upperBound...].drop(while: { $0 == " " })
            if let q = after.first, q == "\"" || q == "'", let end = after.dropFirst().firstIndex(of: q) {
                out.append(String(after[after.index(after: after.startIndex)..<end]))
            }
            rest = rest[r.upperBound...]
        }
        return out
    }

    /// Text inside `window.open(...)`/`open(...)` calls.
    static func popupTargets(_ script: String) -> [String] {
        var out: [String] = []
        var rest = script[...]
        while let r = rest.range(of: "open(") {
            let before = rest[..<r.lowerBound].last
            if before == nil || !(before!.isLetter || before!.isNumber || before! == "_") || rest[..<r.lowerBound].hasSuffix("window.") {
                let after = rest[r.upperBound...].drop(while: { $0 == " " })
                if let q = after.first, q == "\"" || q == "'", let end = after.dropFirst().firstIndex(of: q) {
                    let value = String(after[after.index(after: after.startIndex)..<end])
                    if !value.isEmpty { out.append(value) }
                }
            }
            rest = rest[r.upperBound...]
        }
        return out
    }

    /// Quoted strings in script text that look like addresses: absolute (`http://`, `//`), rooted (`/x`),
    /// or a relative path ending in a known page or file extension.
    static func quotedAddresses(_ script: String) -> [String] {
        var out: [String] = []
        let chars = Array(script)
        var i = 0
        while i < chars.count {
            let q = chars[i]
            guard q == "\"" || q == "'" else { i += 1; continue }
            var j = i + 1
            while j < chars.count, chars[j] != q, chars[j] != "\n" {
                if chars[j] == "\\" { j += 1 }
                j += 1
            }
            guard j < chars.count, chars[j] == q else { i = j; continue }
            let value = String(chars[(i + 1)..<j])
            if looksLikeAddress(value) { out.append(value) }
            i = j + 1
        }
        return out
    }

    private static func looksLikeAddress(_ s: String) -> Bool {
        guard s.count >= 2, s.count < 2048, !s.contains(" "), !s.contains("<"), !s.contains("{") else { return false }
        let lower = s.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("ftp://") { return true }
        if lower.hasPrefix("//") { return lower.count > 3 && lower.dropFirst(2).contains(".") }
        let path = lower.split(separator: "?", maxSplits: 1).first.map(String.init) ?? lower
        let ext = (path as NSString).pathExtension
        guard !ext.isEmpty, ext.count <= 5, ext.allSatisfy({ $0.isLetter || $0.isNumber }) else { return false }
        return FileKinds.pageExtensions.contains(ext) || FileKinds.knownFileExtensions.contains(ext)
    }

    private static func srcset(_ value: String) -> [String] {
        value.split(separator: ",").compactMap { $0.split(separator: " ", omittingEmptySubsequences: true).first.map(String.init) }
    }

    private static func eventHandlers(_ a: [String: String]) -> [String] {
        a.filter { $0.key.hasPrefix("on") }.map(\.value)
    }

    /// Resolves an address from a page; nil for in-page anchors and non-web schemes.
    public static func resolve(_ raw: String, against base: URL) -> URL? {
        let trimmed = decodeEntities(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        let lower = trimmed.lowercased()
        for scheme in ["javascript:", "mailto:", "tel:", "data:", "about:", "sms:", "callto:", "blob:"] where lower.hasPrefix(scheme) { return nil }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed.union(CharacterSet(charactersIn: "%#")))
            ?? trimmed
        guard let url = URL(string: encoded, relativeTo: base)?.absoluteURL,
              let scheme = url.scheme?.lowercased(), ["http", "https", "ftp"].contains(scheme), url.host != nil else { return nil }
        return normalized(url)
    }

    /// Without the fragment, with a lower-case scheme and host, without a default port, and with "/" for an empty path.
    public static func normalized(_ url: URL) -> URL {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return url }
        c.fragment = nil
        c.scheme = c.scheme?.lowercased()
        c.host = c.host?.lowercased()
        if (c.scheme == "http" && c.port == 80) || (c.scheme == "https" && c.port == 443) || (c.scheme == "ftp" && c.port == 21) { c.port = nil }
        if c.path.isEmpty { c.path = "/" }
        return c.url ?? url
    }

    // MARK: - Tag reading

    struct Span { var range: Range<Int>; var quoted: Bool }
    struct Tag {
        var name: String
        var attributes: [String: String]
        var end: Int
        var selfClosing: Bool
        /// Where each attribute's value sits in the text (inside its quotes, if any).
        var spans: [String: Span] = [:]
    }

    static func readTag(_ s: [Unicode.Scalar], _ start: Int) -> Tag? {
        var i = start + 1
        guard i < s.count else { return nil }
        var name = ""
        if s[i] == "/" { name = "/"; i += 1 }
        while i < s.count, s[i].properties.isAlphabetic || ("0"..."9").contains(s[i]) || s[i] == "-" {
            name.unicodeScalars.append(s[i]); i += 1
        }
        guard name.count > (name.hasPrefix("/") ? 1 : 0) else { return nil }
        var attributes: [String: String] = [:]
        var spans: [String: Span] = [:]
        var selfClosing = false
        while i < s.count {
            while i < s.count, s[i].properties.isWhitespace { i += 1 }
            guard i < s.count else { break }
            if s[i] == ">" { i += 1; return Tag(name: name.lowercased(), attributes: attributes, end: i, selfClosing: selfClosing, spans: spans) }
            if s[i] == "/" { selfClosing = true; i += 1; continue }
            var key = ""
            while i < s.count, !s[i].properties.isWhitespace, s[i] != "=", s[i] != ">", s[i] != "/" {
                key.unicodeScalars.append(s[i]); i += 1
            }
            if key.isEmpty { i += 1; continue }
            while i < s.count, s[i].properties.isWhitespace { i += 1 }
            var value = ""
            var span: Span?
            if i < s.count, s[i] == "=" {
                i += 1
                while i < s.count, s[i].properties.isWhitespace { i += 1 }
                if i < s.count, s[i] == "\"" || s[i] == "'" {
                    let q = s[i]; i += 1
                    let from = i
                    while i < s.count, s[i] != q { value.unicodeScalars.append(s[i]); i += 1 }
                    span = Span(range: from..<min(i, s.count), quoted: true)
                    i += 1
                } else {
                    let from = i
                    while i < s.count, !s[i].properties.isWhitespace, s[i] != ">" { value.unicodeScalars.append(s[i]); i += 1 }
                    span = Span(range: from..<i, quoted: false)
                }
            }
            selfClosing = false
            let lowerKey = key.lowercased()
            if attributes[lowerKey] == nil {
                attributes[lowerKey] = value
                spans[lowerKey] = span
            }
        }
        return nil
    }

    private static func match(_ s: [Unicode.Scalar], _ at: Int, _ text: String) -> Bool {
        var i = at
        for c in text.unicodeScalars {
            guard i < s.count, s[i] == c else { return false }
            i += 1
        }
        return true
    }

    private static func find(_ s: [Unicode.Scalar], from: Int, _ text: String, caseInsensitive: Bool = false) -> Int? {
        let needle = Array((caseInsensitive ? text.lowercased() : text).unicodeScalars)
        guard !needle.isEmpty, from <= s.count - needle.count else { return nil }
        var i = from
        while i <= s.count - needle.count {
            var ok = true
            for k in 0..<needle.count {
                var c = s[i + k]
                if caseInsensitive, ("A"..."Z").contains(c) { c = Unicode.Scalar(c.value + 32)! }
                if c != needle[k] { ok = false; break }
            }
            if ok { return i }
            i += 1
        }
        return nil
    }

    /// Visible text of an HTML fragment: tags removed, entities decoded, white space collapsed.
    static func plainText(_ html: String) -> String {
        var out = ""
        var inTag = false
        for c in html {
            if c == "<" { inTag = true } else if c == ">" { inTag = false; out.append(" ") } else if !inTag { out.append(c) }
        }
        return decodeEntities(out).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = s
        for (entity, value) in [("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " ")] {
            out = out.replacingOccurrences(of: entity, with: value, options: .caseInsensitive)
        }
        // Numeric entities.
        while let r = out.range(of: "&#[xX]?[0-9a-fA-F]+;", options: .regularExpression) {
            let body = out[r].dropFirst(2).dropLast()
            let value = body.first == "x" || body.first == "X" ? UInt32(body.dropFirst(), radix: 16) : UInt32(body)
            out.replaceSubrange(r, with: value.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? "")
        }
        return out
    }
}
