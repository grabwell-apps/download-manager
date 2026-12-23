import Foundation

/// Reads HLS playlists (RFC 8216): master playlists (the quality list) and media playlists (the segments).
public enum HLS {
    public struct Variant: Hashable, Sendable {
        public var url: URL
        public var bandwidth: Int
        public var averageBandwidth: Int?
        public var width: Int?
        public var height: Int?
        public var codecs: String?
        public var audioGroup: String?
    }

    public struct Rendition: Hashable, Sendable {
        public var type: String
        public var groupID: String
        public var name: String
        public var language: String?
        public var isDefault: Bool
        public var url: URL?
    }

    public struct Master: Sendable {
        public var variants: [Variant]
        public var renditions: [Rendition]
    }

    public struct Media: Sendable {
        public var initSegment: MediaSegment?
        public var segments: [MediaSegment]
        public var duration: Double
        public var isLive: Bool
        /// Extension the joined segments get: "mp4" for fMP4 (EXT-X-MAP), else from the segment names.
        public var container: String
    }

    public enum Playlist: Sendable {
        case master(Master)
        case media(Media)
    }

    public static func parse(_ text: String, url base: URL) throws -> Playlist {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first?.hasPrefix("#EXTM3U") == true else { throw MediaError.notMedia(String(localized: "That address isn't an HLS playlist.")) }
        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) {
            return .master(parseMaster(lines, base: base))
        }
        return .media(try parseMedia(lines, base: base))
    }

    // MARK: - Master

    static func parseMaster(_ lines: [String], base: URL) -> Master {
        var variants: [Variant] = []
        var renditions: [Rendition] = []
        var pending: [String: String]?
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pending = attributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                let a = attributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))
                guard let type = a["TYPE"], let group = a["GROUP-ID"] else { continue }
                renditions.append(Rendition(type: type, groupID: group, name: a["NAME"] ?? group, language: a["LANGUAGE"],
                                            isDefault: a["DEFAULT"] == "YES", url: a["URI"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }))
            } else if let a = pending, !line.isEmpty, !line.hasPrefix("#") {
                pending = nil
                guard let url = URL(string: line, relativeTo: base)?.absoluteURL else { continue }
                let resolution = a["RESOLUTION"]?.lowercased().split(separator: "x").compactMap { Int($0) }
                variants.append(Variant(url: url, bandwidth: Int(a["BANDWIDTH"] ?? "") ?? 0,
                                        averageBandwidth: Int(a["AVERAGE-BANDWIDTH"] ?? ""),
                                        width: resolution?.count == 2 ? resolution?[0] : nil,
                                        height: resolution?.count == 2 ? resolution?[1] : nil,
                                        codecs: a["CODECS"], audioGroup: a["AUDIO"]))
            }
        }
        return Master(variants: variants, renditions: renditions)
    }

    // MARK: - Media

    static func parseMedia(_ lines: [String], base: URL) throws -> Media {
        var sequence = 0
        var segments: [MediaSegment] = []
        var initSegment: MediaSegment?
        var key: SegmentKey?
        var duration = 0.0
        var ended = false
        var vod = false
        var pendingRange: (length: Int64, offset: Int64?)?
        var lastRangeEnd: [URL: Int64] = [:]
        var segmentDuration = 0.0

        for line in lines {
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                sequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
            } else if line.hasPrefix("#EXTINF:") {
                segmentDuration = Double(line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? "") ?? 0
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pendingRange = byteRange(String(line.dropFirst("#EXT-X-BYTERANGE:".count)))
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let a = attributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = (a["METHOD"] ?? "NONE").uppercased()
                let format = a["KEYFORMAT"]?.lowercased() ?? "identity"
                switch method {
                case "NONE":
                    key = nil
                case "AES-128" where format == "identity":
                    guard let uri = a["URI"], let url = URL(string: uri, relativeTo: base)?.absoluteURL else {
                        throw MediaError.notMedia(String(localized: "The stream's key address is missing."))
                    }
                    key = SegmentKey(url: url, iv: a["IV"].flatMap(hexData), sequence: 0)
                default:
                    // SAMPLE-AES, FairPlay, Widevine…: protected content.
                    throw MediaError.drmProtected
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let a = attributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uri = a["URI"], let url = URL(string: uri, relativeTo: base)?.absoluteURL {
                    let range = a["BYTERANGE"].flatMap(byteRange).map { r in (r.offset ?? 0)...((r.offset ?? 0) + r.length - 1) }
                    initSegment = MediaSegment(url: url, byteRange: range, key: nil)
                }
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                ended = true
            } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                vod = line.hasSuffix("VOD")
            } else if !line.isEmpty, !line.hasPrefix("#") {
                guard let url = URL(string: line, relativeTo: base)?.absoluteURL else { continue }
                var range: ClosedRange<Int64>?
                if let r = pendingRange {
                    let start = r.offset ?? lastRangeEnd[url] ?? 0
                    range = start...(start + r.length - 1)
                    lastRangeEnd[url] = start + r.length
                    pendingRange = nil
                }
                var segmentKey = key
                segmentKey?.sequence = sequence + segments.count
                segments.append(MediaSegment(url: url, byteRange: range, key: segmentKey))
                duration += segmentDuration
                segmentDuration = 0
            }
        }
        let ext = segments.first.map { $0.url.pathExtension.lowercased() } ?? ""
        let container = initSegment != nil ? "mp4" : (["aac", "mp3", "ts", "mp4", "m4s"].contains(ext) ? (ext == "m4s" ? "mp4" : ext) : "ts")
        return Media(initSegment: initSegment, segments: segments, duration: duration, isLive: !ended && !vod, container: container)
    }

    // MARK: - Catalog

    /// Tracks for a master playlist. Video variants with a separate audio group become video tracks;
    /// the rest are combined (muxed) tracks.
    public static func tracks(master: Master, headers: [String: String]) -> [MediaTrack] {
        var tracks: [MediaTrack] = []
        let audio = master.renditions.filter { $0.type == "AUDIO" && $0.url != nil }
        let groupsWithAudio = Set(audio.map(\.groupID))
        for v in master.variants {
            let separateAudio = v.audioGroup.map { groupsWithAudio.contains($0) } ?? false
            let id = "hls-\(v.height.map { "\($0)p-" } ?? "")\(v.bandwidth)"
            tracks.append(MediaTrack(id: id, kind: separateAudio ? .video : .muxed, container: "ts", codecs: v.codecs,
                                     width: v.width, height: v.height, bitrate: v.averageBandwidth ?? v.bandwidth,
                                     delivery: .playlist(v.url), headers: headers, audioGroup: separateAudio ? v.audioGroup : nil))
        }
        for r in audio {
            tracks.append(MediaTrack(id: "hls-audio-\(r.groupID)-\(r.name)", kind: .audio, container: "ts", codecs: "mp4a",
                                     delivery: .playlist(r.url!), headers: headers, audioGroup: r.groupID, language: r.language))
        }
        // Several variants can share a quality and bandwidth (different CDNs): keep the first.
        var seen = Set<String>()
        return tracks.filter { seen.insert($0.id).inserted }
    }

    // MARK: - Helpers

    /// `KEY=value,KEY2="quoted, value"` → dictionary.
    static func attributes(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var key = ""
        var value = ""
        var inKey = true
        var quoted = false
        func commit() {
            let k = key.trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { result[k.uppercased()] = value }
            key = ""; value = ""; inKey = true
        }
        for ch in text {
            if inKey {
                if ch == "=" { inKey = false } else if ch == "," { commit() } else { key.append(ch) }
            } else if ch == "\"" {
                quoted.toggle()
            } else if ch == "," && !quoted {
                commit()
            } else {
                value.append(ch)
            }
        }
        commit()
        return result
    }

    static func byteRange(_ text: String) -> (length: Int64, offset: Int64?)? {
        let parts = text.split(separator: "@")
        guard let length = Int64(parts.first ?? ""), length > 0 else { return nil }
        return (length, parts.count > 1 ? Int64(parts[1]) : nil)
    }

    static func hexData(_ text: String) -> Data? {
        var hex = text.lowercased()
        if hex.hasPrefix("0x") { hex.removeFirst(2) }
        guard hex.count == 32 else { return nil }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}
