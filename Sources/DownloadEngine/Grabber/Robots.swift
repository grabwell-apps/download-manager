import Foundation

/// A site's robots.txt rules for one crawler: the group naming it, else the `*` group. The longest
/// matching rule wins and Allow wins a tie; `*` and a trailing `$` work as usual.
public struct RobotsRules: Sendable, Equatable {
    struct Rule: Sendable, Equatable { var allow: Bool; var pattern: String }
    var rules: [Rule]
    /// Seconds the site asks crawlers to wait between requests, if it says.
    public var crawlDelay: Double?

    public static let allowAll = RobotsRules(rules: [], crawlDelay: nil)

    public init(_ text: String, agent: String) {
        self = Self.parse(text, agent: agent.lowercased())
    }

    init(rules: [Rule], crawlDelay: Double?) { self.rules = rules; self.crawlDelay = crawlDelay }

    private static func parse(_ text: String, agent: String) -> RobotsRules {
        struct Group { var agents: [String] = []; var rules: [Rule] = []; var delay: Double? }
        var groups: [Group] = []
        var current = Group()
        var lastWasAgent = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "user-agent":
                if !lastWasAgent, !current.agents.isEmpty { groups.append(current); current = Group() }
                current.agents.append(value.lowercased())
                lastWasAgent = true
                continue
            case "allow", "disallow":
                // An empty Disallow allows everything; an empty Allow says nothing.
                if !value.isEmpty { current.rules.append(Rule(allow: key == "allow", pattern: value)) }
            case "crawl-delay":
                current.delay = Double(value)
            default: break
            }
            lastWasAgent = false
        }
        if !current.agents.isEmpty { groups.append(current) }
        let named = groups.filter { $0.agents.contains { $0 != "*" && agent.contains($0) } }
        let chosen = named.isEmpty ? groups.filter { $0.agents.contains("*") } : named
        return RobotsRules(rules: chosen.flatMap(\.rules), crawlDelay: chosen.compactMap(\.delay).first)
    }

    /// Whether the crawler may fetch this address (its path and query).
    public func allows(_ url: URL) -> Bool {
        var target = url.path.isEmpty ? "/" : url.path
        if let query = url.query { target += "?" + query }
        target = target.removingPercentEncoding ?? target
        var best: Rule?
        for rule in rules where Self.matches(rule.pattern.removingPercentEncoding ?? rule.pattern, target) {
            if best == nil || rule.pattern.count > best!.pattern.count || (rule.pattern.count == best!.pattern.count && rule.allow) {
                best = rule
            }
        }
        return best?.allow ?? true
    }

    static func matches(_ pattern: String, _ path: String) -> Bool {
        var p = pattern
        let anchored = p.hasSuffix("$")
        if anchored { p.removeLast() }
        // A prefix match, with `*` matching anything.
        let pieces = p.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        var rest = path[...]
        for (n, piece) in pieces.enumerated() {
            if n == 0 {
                guard rest.hasPrefix(piece) else { return false }
                rest = rest.dropFirst(piece.count)
            } else if piece.isEmpty {
                continue
            } else if n == pieces.count - 1 && anchored {
                return rest.hasSuffix(piece)
            } else {
                guard let r = rest.range(of: piece) else { return false }
                rest = rest[r.upperBound...]
            }
        }
        return !anchored || rest.isEmpty || pieces.last == ""
    }
}
