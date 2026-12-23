import Foundation

/// Turns yt-dlp's JSON (`yt-dlp -J`) into tracks. yt-dlp only finds the formats; downloading, joining
/// and combining are done here, with the normal engine.
public enum ExtractorOutput {
    public static func catalog(_ data: Data, canUseFFmpeg: Bool) throws -> MediaCatalog {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaError.extractor(String(localized: "yt-dlp gave an answer that couldn't be read."))
        }
        var info = root
        if root["_type"] as? String == "playlist" {
            guard let first = (root["entries"] as? [[String: Any]])?.first, first["formats"] != nil else {
                throw MediaError.playlist
            }
            info = first
        }
        if info["is_live"] as? Bool == true || info["live_status"] as? String == "is_live" || info["live_status"] as? String == "is_upcoming" {
            throw MediaError.live
        }
        let formats = info["formats"] as? [[String: Any]] ?? (info["url"] != nil ? [info] : [])
        var tracks: [MediaTrack] = []
        var sawDRM = false
        for f in formats {
            if f["has_drm"] as? Bool == true { sawDRM = true; continue }
            guard let track = track(from: f) else { continue }
            tracks.append(track)
        }
        if tracks.isEmpty { throw sawDRM ? MediaError.drmProtected : MediaError.noFormats }
        var catalog = MediaCatalog(title: info["title"] as? String, tracks: tracks, canUseFFmpeg: canUseFFmpeg)
        catalog.subtitles = subtitles(info["subtitles"], automatic: false) + subtitles(info["automatic_captions"], automatic: true)
        return catalog
    }

    /// yt-dlp's {"en": [{"ext": "vtt", "url": …, "name": "English"}, …], …}: one plain-text file per language (WebVTT, else SRT).
    static func subtitles(_ value: Any?, automatic: Bool) -> [MediaSubtitle] {
        guard let byLanguage = value as? [String: Any] else { return [] }
        return byLanguage.keys.sorted().compactMap { language -> MediaSubtitle? in
            guard language != "live_chat", let files = byLanguage[language] as? [[String: Any]] else { return nil }
            for ext in ["vtt", "srt"] {
                if let file = files.first(where: { ($0["ext"] as? String) == ext && ($0["protocol"] as? String).map { !$0.hasPrefix("m3u8") } ?? true }),
                   let url = (file["url"] as? String).flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme ?? "") {
                    return MediaSubtitle(language: language, name: file["name"] as? String, url: url, ext: ext, automatic: automatic)
                }
            }
            return nil
        }
    }

    static func track(from f: [String: Any]) -> MediaTrack? {
        guard let id = (f["format_id"] as? String) ?? (f["format_id"] as? Int).map(String.init),
              let urlString = f["url"] as? String, let url = URL(string: urlString) else { return nil }
        let proto = (f["protocol"] as? String ?? "https").lowercased()
        let vcodec = (f["vcodec"] as? String)?.lowercased()
        let acodec = (f["acodec"] as? String)?.lowercased()
        let ext = (f["ext"] as? String ?? "mp4").lowercased()
        if ext == "mhtml" || (f["format_note"] as? String)?.lowercased().contains("storyboard") == true { return nil }
        let hasVideo = vcodec.map { $0 != "none" } ?? true
        let hasAudio = acodec.map { $0 != "none" } ?? true
        guard hasVideo || hasAudio else { return nil }
        let kind: MediaTrack.Kind = hasVideo && hasAudio ? .muxed : (hasVideo ? .video : .audio)

        let delivery: MediaTrack.Delivery
        switch proto {
        case "http", "https":
            delivery = .file(url)
        case "m3u8", "m3u8_native":
            delivery = .playlist(url)
        case "http_dash_segments", "http_dash_segments_generator":
            let base = (f["fragment_base_url"] as? String).flatMap(URL.init(string:))
            let fragments = (f["fragments"] as? [[String: Any]] ?? []).compactMap { frag -> MediaSegment? in
                if let u = frag["url"] as? String { return URL(string: u).map { MediaSegment(url: $0) } }
                if let p = frag["path"] as? String, let base { return URL(string: p, relativeTo: base).map { MediaSegment(url: $0.absoluteURL) } }
                return nil
            }
            guard !fragments.isEmpty else { return nil }
            delivery = .segments(initSegment: nil, fragments)
        default:
            return nil
        }
        let headers = (f["http_headers"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
        let codecs = [vcodec, acodec].compactMap { $0 }.filter { $0 != "none" }.joined(separator: ", ")
        let size = (f["filesize"] as? NSNumber)?.int64Value ?? (f["filesize_approx"] as? NSNumber)?.int64Value
        let tbr = (f["tbr"] as? NSNumber)?.doubleValue ?? (f["abr"] as? NSNumber)?.doubleValue ?? (f["vbr"] as? NSNumber)?.doubleValue
        let chunk = ((f["downloader_options"] as? [String: Any])?["http_chunk_size"] as? NSNumber)?.int64Value
        let container = kind == .audio && ext == "mp4" ? "m4a" : ext
        return MediaTrack(id: id, kind: kind, container: container, codecs: codecs.isEmpty ? nil : codecs,
                          width: (f["width"] as? NSNumber)?.intValue, height: (f["height"] as? NSNumber)?.intValue,
                          bitrate: tbr.map { Int($0 * 1000) }, estimatedBytes: size, delivery: delivery, headers: headers,
                          language: f["language"] as? String, requestChunk: chunk)
    }

    /// Errors that are about this video or this visitor, not about yt-dlp being out of date: no update helps.
    public static func isSiteRefusal(_ message: String) -> Bool {
        let m = message.lowercased().replacingOccurrences(of: "’", with: "'")
        return ["not a bot", "sign in to confirm", "video unavailable", "private video", "members-only", "members only",
                "has been removed", "not available in your country", "premieres in", "this live event", "unsupported url",
                "copyright"].contains { m.contains($0) }
    }

    /// Friendlier words for the refusals people meet most.
    public static func explain(_ message: String) -> String {
        let m = message.lowercased().replacingOccurrences(of: "’", with: "'")
        if m.contains("not a bot") {
            return String(localized: "YouTube asked to confirm you're not a bot. Open the video in your browser while signed in to YouTube, make sure “Send the site's cookies with each link” is on in the extension's options, and use the download button there.")
        }
        if m.contains("sign in to confirm your age") {
            return String(localized: "This video is age-restricted. Sign in to YouTube in your browser and download it from there, with “Send the site's cookies with each link” on.")
        }
        return message
    }

    /// The useful part of yt-dlp's error output ("ERROR: [youtube] abc: Video unavailable" → "Video unavailable").
    public static func errorMessage(_ stderr: String) -> String {
        let lines = stderr.split(whereSeparator: \.isNewline).map(String.init)
        guard var line = lines.last(where: { $0.hasPrefix("ERROR:") }) ?? lines.last(where: { !$0.isEmpty }) else {
            return String(localized: "yt-dlp couldn't find a video on this page.")
        }
        if line.hasPrefix("ERROR:") { line = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        if line.hasPrefix("["), let close = line.firstIndex(of: "]") {
            line = String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            if let colon = line.firstIndex(of: ":"), line[..<colon].count <= 20, !line[..<colon].contains(" ") {
                line = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return line.isEmpty ? String(localized: "yt-dlp couldn't find a video on this page.") : line
    }
}
