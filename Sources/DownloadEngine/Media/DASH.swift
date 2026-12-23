import Foundation

/// Reads static (on-demand) MPEG-DASH manifests into tracks. Live manifests and protected
/// (ContentProtection) content are refused.
public enum DASH {
    /// A parsed XML element: just what the reader needs.
    final class Node {
        let name: String
        let attributes: [String: String]
        var children: [Node] = []
        var text = ""
        weak var parent: Node?

        init(name: String, attributes: [String: String], parent: Node?) {
            self.name = name
            self.attributes = attributes
            self.parent = parent
        }

        func child(_ name: String) -> Node? { children.first { $0.name == name } }
        func all(_ name: String) -> [Node] { children.filter { $0.name == name } }
        subscript(_ key: String) -> String? { attributes[key] }
    }

    private final class TreeBuilder: NSObject, XMLParserDelegate {
        var root: Node?
        private var current: Node?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            let local = name.split(separator: ":").last.map(String.init) ?? name
            let node = Node(name: local, attributes: attributes, parent: current)
            if let current { current.children.append(node) } else { root = node }
            current = node
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { current?.text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            current?.text = current?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            current = current?.parent
        }
    }

    static func tree(_ data: Data) throws -> Node {
        let builder = TreeBuilder()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = builder
        guard parser.parse(), let root = builder.root, root.name == "MPD" else {
            throw MediaError.notMedia(String(localized: "That address isn't a DASH manifest."))
        }
        return root
    }

    public static func tracks(_ data: Data, url: URL, headers: [String: String]) throws -> [MediaTrack] {
        let mpd = try tree(data)
        if mpd["type"] == "dynamic" { throw MediaError.live }
        let periods = mpd.all("Period")
        // Several periods (e.g. ads spliced in) aren't joined: the longest one is the programme.
        guard let period = periods.max(by: { (duration($0["duration"]) ?? 0) < (duration($1["duration"]) ?? 0) }) else {
            throw MediaError.noFormats
        }
        let periodDuration = duration(period["duration"]) ?? duration(mpd["mediaPresentationDuration"]) ?? 0
        var base = url
        for node in [mpd, period] { base = baseURL(of: node, relativeTo: base) }

        var tracks: [MediaTrack] = []
        var sawProtected = false
        for set in period.all("AdaptationSet") {
            if set.child("ContentProtection") != nil { sawProtected = true; continue }
            let setBase = baseURL(of: set, relativeTo: base)
            for rep in set.all("Representation") {
                if rep.child("ContentProtection") != nil { sawProtected = true; continue }
                let mime = rep["mimeType"] ?? set["mimeType"] ?? ""
                let contentType = set["contentType"] ?? String(mime.split(separator: "/").first ?? "")
                guard contentType == "video" || contentType == "audio" else { continue }
                let codecs = rep["codecs"] ?? set["codecs"]
                let id = rep["id"] ?? UUID().uuidString
                let bandwidth = Int(rep["bandwidth"] ?? "")
                let repBase = baseURL(of: rep, relativeTo: setBase)
                guard let delivery = segments(rep: rep, set: set, period: period, base: repBase,
                                              periodDuration: periodDuration, bandwidth: bandwidth) else { continue }
                let container: String
                switch mime {
                case let m where m.hasSuffix("webm"): container = "webm"
                case let m where m.hasPrefix("audio/mp4"): container = "m4a"
                default: container = "mp4"
                }
                let estimate = bandwidth.map { Int64(Double($0) / 8 * periodDuration) }
                tracks.append(MediaTrack(id: "dash-\(id)", kind: contentType == "video" ? .video : .audio, container: container,
                                         codecs: codecs, width: Int(rep["width"] ?? set["width"] ?? ""),
                                         height: Int(rep["height"] ?? set["height"] ?? ""), bitrate: bandwidth,
                                         estimatedBytes: estimate.flatMap { $0 > 0 ? $0 : nil }, delivery: delivery,
                                         headers: headers, language: set["lang"]))
            }
        }
        if tracks.isEmpty { throw sawProtected ? MediaError.drmProtected : MediaError.noFormats }
        return tracks
    }

    // MARK: - Segments

    static func segments(rep: Node, set: Node, period: Node, base: URL, periodDuration: Double, bandwidth: Int?) -> MediaTrack.Delivery? {
        if rep.child("SegmentTemplate") ?? set.child("SegmentTemplate") ?? period.child("SegmentTemplate") != nil {
            // Attributes can be split between levels; the nearest wins.
            let outer = [period.child("SegmentTemplate"), set.child("SegmentTemplate"), rep.child("SegmentTemplate")].compactMap { $0 }
            func attr(_ key: String) -> String? { outer.reversed().lazy.compactMap { $0[key] }.first }
            guard let media = attr("media") else { return nil }
            let vars = ["RepresentationID": rep["id"] ?? "", "Bandwidth": bandwidth.map(String.init) ?? ""]
            let initSegment = attr("initialization").flatMap { URL(string: fill($0, vars, number: nil, time: nil), relativeTo: base)?.absoluteURL }
                .map { MediaSegment(url: $0) }
            let timescale = Double(attr("timescale") ?? "") ?? 1
            let startNumber = Int(attr("startNumber") ?? "") ?? 1
            var list: [MediaSegment] = []
            let timeline = outer.reversed().lazy.compactMap { $0.child("SegmentTimeline") }.first
            if let timeline {
                var number = startNumber
                var time: Int64 = 0
                for s in timeline.all("S") {
                    if let t = Int64(s["t"] ?? "") { time = t }
                    guard let d = Int64(s["d"] ?? ""), d > 0 else { continue }
                    var repeats = Int(s["r"] ?? "") ?? 0
                    if repeats < 0 {
                        // Repeat until the end of the period.
                        let end = Int64(periodDuration * timescale)
                        repeats = max(0, Int((end - time + d - 1) / d) - 1)
                    }
                    for _ in 0...repeats {
                        if let url = URL(string: fill(media, vars, number: number, time: time), relativeTo: base)?.absoluteURL {
                            list.append(MediaSegment(url: url))
                        }
                        number += 1
                        time += d
                    }
                }
            } else if let d = Double(attr("duration") ?? ""), d > 0, periodDuration > 0 {
                let count = Int((periodDuration * timescale / d).rounded(.up))
                for i in 0..<min(count, 200_000) {
                    if let url = URL(string: fill(media, vars, number: startNumber + i, time: Int64(Double(i) * d)), relativeTo: base)?.absoluteURL {
                        list.append(MediaSegment(url: url))
                    }
                }
            }
            return list.isEmpty ? nil : .segments(initSegment: initSegment, list)
        }
        if let segmentList = rep.child("SegmentList") ?? set.child("SegmentList") {
            let initNode = segmentList.child("Initialization")
            let initSegment = initNode.flatMap { node -> MediaSegment? in
                let url = node["sourceURL"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } ?? base
                return MediaSegment(url: url, byteRange: node["range"].flatMap(range))
            }
            let list = segmentList.all("SegmentURL").compactMap { s -> MediaSegment? in
                let url = s["media"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } ?? base
                return MediaSegment(url: url, byteRange: s["mediaRange"].flatMap(range))
            }
            return list.isEmpty ? nil : .segments(initSegment: initSegment, list)
        }
        // SegmentBase or nothing: the BaseURL is the whole file.
        return .file(base)
    }

    /// Fills `$RepresentationID$`, `$Bandwidth$`, `$Number%05d$`, `$Time$` and `$$`.
    static func fill(_ template: String, _ vars: [String: String], number: Int?, time: Int64?) -> String {
        var out = ""
        var rest = Substring(template)
        while let start = rest.firstIndex(of: "$") {
            out += rest[..<start]
            let after = rest.index(after: start)
            guard let end = rest[after...].firstIndex(of: "$") else { out += rest[start...]; return out }
            let token = String(rest[after..<end])
            if token.isEmpty {
                out += "$"
            } else {
                let parts = token.split(separator: "%", maxSplits: 1)
                let name = String(parts[0])
                var value: String?
                switch name {
                case "Number": value = number.map(String.init)
                case "Time": value = time.map(String.init)
                default: value = vars[name]
                }
                if var v = value, parts.count == 2, let width = Int(parts[1].filter(\.isNumber)) {
                    while v.count < width { v = "0" + v }
                    value = v
                }
                out += value ?? "$\(token)$"
            }
            rest = rest[rest.index(after: end)...]
        }
        out += rest
        return out
    }

    static func baseURL(of node: Node, relativeTo base: URL) -> URL {
        guard let text = node.child("BaseURL")?.text, !text.isEmpty else { return base }
        return URL(string: text, relativeTo: base)?.absoluteURL ?? base
    }

    static func range(_ text: String) -> ClosedRange<Int64>? {
        let parts = text.split(separator: "-").compactMap { Int64($0) }
        return parts.count == 2 && parts[0] <= parts[1] ? parts[0]...parts[1] : nil
    }

    /// ISO 8601 duration ("PT1H2M3.5S", "P1DT2H") in seconds.
    static func duration(_ text: String?) -> Double? {
        guard var s = text?.uppercased(), s.hasPrefix("P") else { return nil }
        s.removeFirst()
        var total = 0.0
        var number = ""
        var inTime = false
        for ch in s {
            switch ch {
            case "T": inTime = true
            case "0"..."9", ".": number.append(ch)
            default:
                let n = Double(number) ?? 0
                number = ""
                switch (ch, inTime) {
                case ("Y", false): total += n * 365 * 86400
                case ("M", false): total += n * 30 * 86400
                case ("W", false): total += n * 7 * 86400
                case ("D", false): total += n * 86400
                case ("H", true): total += n * 3600
                case ("M", true): total += n * 60
                case ("S", true): total += n
                default: return nil
                }
            }
        }
        return total
    }
}
