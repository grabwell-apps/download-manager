import Foundation

/// A video/audio download built from separate parts: an HLS or DASH stream, or a page whose formats
/// yt-dlp finds. Saved with the download; the parts' addresses are looked up again each time it starts
/// (stream and site addresses expire).
public struct MediaPlan: Codable, Hashable, Sendable {
    public enum Source: String, Codable, Sendable {
        /// An HLS playlist (.m3u8).
        case hls
        /// A DASH manifest (.mpd).
        case dash
        /// A web page; yt-dlp finds the formats (YouTube and many other sites).
        case extractor
    }

    public var source: Source
    /// The playlist/manifest address, or the page address for `.extractor`.
    public var address: URL
    public var choice: MediaChoice
    public var title: String?
    /// What the download is doing now, shown in the list ("Finding the video", "Combining video and audio").
    public var phase: String?
    /// Parts that are single files, downloaded with the normal engine. Kept so they resume.
    public var parts: [String: DownloadItem] = [:]

    public init(source: Source, address: URL, choice: MediaChoice, title: String? = nil) {
        self.source = source
        self.address = address
        self.choice = choice
        self.title = title
    }
}

/// The quality the user picked.
public struct MediaChoice: Codable, Hashable, Sendable {
    /// Track ids from the catalog (yt-dlp format ids, or ids made from HLS/DASH attributes).
    public var trackIDs: [String]
    /// Used to pick the nearest tracks if those ids are gone when the source is read again.
    public var height: Int?
    public var audioOnly: Bool
    public var label: String
    /// Subtitle languages to save next to the video ("en", "pt-BR"), when the source has them.
    public var subtitleLanguages: [String]?

    public init(trackIDs: [String], height: Int?, audioOnly: Bool, label: String) {
        self.trackIDs = trackIDs
        self.height = height
        self.audioOnly = audioOnly
        self.label = label
    }

    /// "Best available": the top option of whatever the source offers.
    public static let best = MediaChoice(trackIDs: [], height: nil, audioOnly: false, label: String(localized: "Best quality"))
}

/// One piece of a segmented stream.
public struct MediaSegment: Hashable, Sendable {
    public var url: URL
    public var byteRange: ClosedRange<Int64>?
    /// AES-128 key for this segment, if the stream uses plain HLS encryption.
    public var key: SegmentKey?

    public init(url: URL, byteRange: ClosedRange<Int64>? = nil, key: SegmentKey? = nil) {
        self.url = url
        self.byteRange = byteRange
        self.key = key
    }
}

/// HLS "AES-128" encryption: whole segments in AES-CBC with a key fetched from a URL. Not DRM.
public struct SegmentKey: Hashable, Sendable {
    public var url: URL
    /// 16 bytes, or nil to use the segment's sequence number.
    public var iv: Data?
    public var sequence: Int

    public var effectiveIV: Data {
        if let iv { return iv }
        var bytes = [UInt8](repeating: 0, count: 16)
        var n = UInt64(max(0, sequence))
        for i in (8..<16).reversed() { bytes[i] = UInt8(n & 0xFF); n >>= 8 }
        return Data(bytes)
    }
}

/// A video, audio or combined stream a source offers.
public struct MediaTrack: Hashable, Sendable, Identifiable {
    public enum Kind: String, Sendable { case video, audio, muxed }

    public enum Delivery: Hashable, Sendable {
        /// One file, downloaded with byte ranges.
        case file(URL)
        /// Pieces fetched one by one and joined (DASH, yt-dlp fragments).
        case segments(initSegment: MediaSegment?, [MediaSegment])
        /// An HLS media playlist, read when the download starts.
        case playlist(URL)
    }

    public var id: String
    public var kind: Kind
    /// File extension of the track on its own: mp4, m4a, ts, aac, webm, mp3…
    public var container: String
    public var codecs: String?
    public var width: Int?
    public var height: Int?
    /// Bits per second, if known.
    public var bitrate: Int?
    public var estimatedBytes: Int64?
    public var delivery: Delivery
    public var headers: [String: String]
    /// HLS: the audio group that goes with this video.
    public var audioGroup: String?
    public var language: String?
    /// Largest range one request should ask for (some video CDNs slow down bigger ones).
    public var requestChunk: Int64?

    public init(id: String, kind: Kind, container: String, codecs: String? = nil, width: Int? = nil, height: Int? = nil,
                bitrate: Int? = nil, estimatedBytes: Int64? = nil, delivery: Delivery, headers: [String: String] = [:],
                audioGroup: String? = nil, language: String? = nil, requestChunk: Int64? = nil) {
        self.id = id
        self.kind = kind
        self.container = container
        self.codecs = codecs
        self.width = width
        self.height = height
        self.bitrate = bitrate
        self.estimatedBytes = estimatedBytes
        self.delivery = delivery
        self.headers = headers
        self.audioGroup = audioGroup
        self.language = language
        self.requestChunk = requestChunk
    }

    /// "H.264", "AV1", "AAC"… from an RFC 6381 codecs string.
    public var codecName: String? {
        guard let codecs = codecs?.lowercased(), !codecs.isEmpty else { return nil }
        let first = kind == .audio ? codecs : (codecs.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.hasPrefix("mp4a") && !$0.hasPrefix("opus") && !$0.hasPrefix("ac-3") && !$0.hasPrefix("ec-3") } ?? codecs)
        switch true {
        case first.hasPrefix("avc"): return "H.264"
        case first.hasPrefix("hvc"), first.hasPrefix("hev"): return "HEVC"
        case first.hasPrefix("av01"): return "AV1"
        case first.hasPrefix("vp09"), first.hasPrefix("vp9"): return "VP9"
        case first.hasPrefix("vp8"): return "VP8"
        case first.hasPrefix("mp4a"): return "AAC"
        case first.hasPrefix("opus"): return "Opus"
        case first.hasPrefix("ac-3"): return "AC-3"
        case first.hasPrefix("ec-3"): return "E-AC-3"
        case first.hasPrefix("mp3"): return "MP3"
        default: return nil
        }
    }
}

/// Everything a source offers, with the choices to show the user.
public struct MediaCatalog: Sendable {
    public var title: String?
    public var tracks: [MediaTrack]
    public var options: [MediaOption]
    /// Subtitle files the source offers (sites read with yt-dlp).
    public var subtitles: [MediaSubtitle] = []

    public init(title: String?, tracks: [MediaTrack], canUseFFmpeg: Bool) {
        self.title = title
        self.tracks = tracks
        options = MediaOption.build(from: tracks, canUseFFmpeg: canUseFFmpeg)
    }

    /// The subtitle files for these languages: written ones before automatic captions; "en" also matches "en-US".
    public func subtitles(for languages: [String]) -> [MediaSubtitle] {
        var out: [MediaSubtitle] = []
        for wanted in languages.map({ $0.lowercased() }) {
            let matches = subtitles.filter { s in
                let lang = s.language.lowercased()
                return lang == wanted || lang.hasPrefix(wanted + "-") || wanted.hasPrefix(lang + "-")
            }
            if let pick = matches.first(where: { !$0.automatic && $0.language.lowercased() == wanted })
                ?? matches.first(where: { !$0.automatic }) ?? matches.first(where: { $0.language.lowercased() == wanted }) ?? matches.first,
               !out.contains(pick) {
                out.append(pick)
            }
        }
        return out
    }

    /// The tracks for a choice: by id first, else the nearest option (the source may have changed).
    public func tracks(for choice: MediaChoice) -> [MediaTrack] {
        let byID = choice.trackIDs.compactMap { id in tracks.first { $0.id == id } }
        if !choice.trackIDs.isEmpty, byID.count == choice.trackIDs.count { return byID }
        let candidates = options.filter { $0.audioOnly == choice.audioOnly && $0.isUsable }
        let pick: MediaOption?
        if let height = choice.height {
            pick = candidates.filter { ($0.height ?? 0) <= height }.first ?? candidates.last
        } else {
            pick = candidates.first
        }
        return (pick ?? options.first(where: \.isUsable))?.trackIDs.compactMap { id in tracks.first { $0.id == id } } ?? []
    }
}

/// One line in the quality list.
public struct MediaOption: Identifiable, Hashable, Sendable {
    public var id: String { trackIDs.joined(separator: "+") }
    public var trackIDs: [String]
    public var label: String
    public var detail: String
    public var height: Int?
    public var audioOnly: Bool
    public var estimatedBytes: Int64?
    /// Extension of the finished file.
    public var outputExtension: String
    /// False when the parts can't be combined here (e.g. WebM without ffmpeg).
    public var isUsable: Bool

    public var choice: MediaChoice {
        MediaChoice(trackIDs: trackIDs, height: height, audioOnly: audioOnly, label: label)
    }

    static let mp4Video: Set<String> = ["mp4", "m4v", "mov"]
    static let mp4Audio: Set<String> = ["m4a", "mp4", "aac"]

    /// Video-and-audio choices from best to worst, then audio only.
    static func build(from tracks: [MediaTrack], canUseFFmpeg: Bool) -> [MediaOption] {
        let audio = tracks.filter { $0.kind == .audio }
        func bestAudio(for video: MediaTrack) -> MediaTrack? {
            var pool = audio
            if let group = video.audioGroup {
                let inGroup = audio.filter { $0.audioGroup == group }
                if !inGroup.isEmpty { pool = inGroup }
            }
            // Prefer audio that can join this video without ffmpeg.
            let joinable = pool.filter { canJoin(video, $0, ffmpeg: false) }
            return (joinable.isEmpty ? pool : joinable).max { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) }
        }

        var options: [MediaOption] = []
        for track in tracks where track.kind != .audio {
            var parts = [track]
            if track.kind == .video {
                if let a = bestAudio(for: track) {
                    parts.append(a)
                } else if !audio.isEmpty {
                    continue
                } // A stream with no audio at all: the video on its own.
            }
            let joinedNatively = parts.count == 1 || canJoin(parts[0], parts[1], ffmpeg: false)
            let usable = joinedNatively || canUseFFmpeg
            let output: String
            if parts.count == 1 {
                output = track.container == "ts" && canUseFFmpeg ? "mp4" : track.container
            } else {
                output = joinedNatively ? "mp4" : (mp4Video.contains(track.container) ? "mp4" : "mkv")
            }
            let size = parts.compactMap(\.estimatedBytes).count == parts.count ? parts.compactMap(\.estimatedBytes).reduce(0, +) : nil
            let label = track.height.map { "\($0)p" } ?? (track.bitrate.map { String(localized: "\($0 / 1000) kbps") } ?? String(localized: "Video"))
            var detail = [track.codecName, output.uppercased()].compactMap { $0 }
            if !usable { detail.append(String(localized: "needs ffmpeg to combine")) }
            options.append(MediaOption(trackIDs: parts.map(\.id), label: label, detail: detail.joined(separator: " · "),
                                       height: track.height, audioOnly: false, estimatedBytes: size,
                                       outputExtension: output, isUsable: usable))
        }
        // Best first: height, then usable, then compatibility (H.264 > HEVC > AV1 > others), then bitrate.
        func rank(_ o: MediaOption) -> Int {
            guard let first = tracks.first(where: { $0.id == o.trackIDs[0] }) else { return 0 }
            switch first.codecName { case "H.264": return 3; case "HEVC": return 2; case "AV1": return 1; default: return 0 }
        }
        func bitrate(_ o: MediaOption) -> Int { tracks.first { $0.id == o.trackIDs[0] }?.bitrate ?? 0 }
        options.sort {
            if ($0.height ?? 0) != ($1.height ?? 0) { return ($0.height ?? 0) > ($1.height ?? 0) }
            if $0.isUsable != $1.isUsable { return $0.isUsable }
            if rank($0) != rank($1) { return rank($0) > rank($1) }
            return bitrate($0) > bitrate($1)
        }
        // One line per height and codec.
        var seen = Set<String>()
        options = options.filter { seen.insert("\($0.label)|\($0.detail)").inserted }

        if let a = audio.filter({ mp4Audio.contains($0.container) }).max(by: { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) })
            ?? audio.max(by: { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) }) {
            let kbps = a.bitrate.map { " · " + String(localized: "\($0 / 1000) kbps") } ?? ""
            options.append(MediaOption(trackIDs: [a.id], label: String(localized: "Audio only"),
                                       detail: "\(a.codecName ?? a.container.uppercased())\(kbps)", height: nil, audioOnly: true,
                                       estimatedBytes: a.estimatedBytes, outputExtension: a.container == "mp4" ? "m4a" : a.container,
                                       isUsable: true))
        }
        return options
    }

    static func canJoin(_ video: MediaTrack, _ audio: MediaTrack, ffmpeg: Bool) -> Bool {
        if ffmpeg { return true }
        return mp4Video.contains(video.container) && mp4Audio.contains(audio.container)
    }
}

public enum MediaError: Error, LocalizedError, Equatable, Sendable {
    case drmProtected
    case live
    case noFormats
    case notMedia(String)
    case toolsMissing
    case extractor(String)
    case combine(String)
    /// The page is a list of videos, not one video.
    case playlist

    public var errorDescription: String? {
        switch self {
        case .drmProtected: return String(localized: "This video is protected (DRM), so it can't be downloaded.")
        case .live: return String(localized: "Live streams can't be downloaded yet.")
        case .noFormats: return String(localized: "No downloadable video or audio was found.")
        case .notMedia(let why): return why
        case .toolsMissing: return String(localized: "Finding videos on this site needs the helper tools (Settings › Video).")
        case .extractor(let message): return message
        case .combine(let message): return message
        case .playlist: return String(localized: "This page is a playlist. Download it as a playlist, or open one video and try again.")
        }
    }
}

/// A subtitle file for a video, saved next to it as "<video name>.<language>.<ext>".
public struct MediaSubtitle: Hashable, Sendable {
    public var language: String
    /// The language's name as the site gives it ("English", "English (auto-generated)").
    public var name: String?
    public var url: URL
    /// "vtt" or "srt".
    public var ext: String
    /// Captions the site made automatically (speech recognition), not written ones.
    public var automatic: Bool

    public init(language: String, name: String?, url: URL, ext: String, automatic: Bool) {
        self.language = language
        self.name = name
        self.url = url
        self.ext = ext
        self.automatic = automatic
    }
}
