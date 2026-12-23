import Foundation

/// Reads a source (HLS playlist, DASH manifest, or a page through yt-dlp) into a catalog of tracks.
/// Used by the quality picker and again each time a media download starts (addresses expire).
public struct MediaResolver: Sendable {
    public var tools: MediaToolProvider?
    public var session: URLSession

    public init(tools: MediaToolProvider?, session: URLSession = .inMemory) {
        self.tools = tools
        self.session = session
    }

    public var canUseFFmpeg: Bool { tools?.ffmpegURL != nil }

    /// Guesses the kind of source from an address: playlists and manifests by their ending, else a page.
    public static func source(for url: URL, mimeType: String? = nil) -> MediaPlan.Source {
        let ext = url.pathExtension.lowercased()
        let mime = mimeType?.lowercased() ?? ""
        if ext == "m3u8" || ext == "m3u" || mime.contains("mpegurl") { return .hls }
        if ext == "mpd" || mime.contains("dash+xml") { return .dash }
        return .extractor
    }

    /// Catalogs read in the last few minutes. The quality picker reads a source, then the download
    /// starts right after: this saves running yt-dlp twice. Stream addresses stay valid far longer.
    private static let recentLock = NSLock()
    nonisolated(unsafe) private static var recent: [String: (date: Date, catalog: MediaCatalog)] = [:]
    static let recentLifetime: TimeInterval = 5 * 60

    public func catalog(_ source: MediaPlan.Source, _ address: URL, headers: [String: String]) async throws -> MediaCatalog {
        let key = source.rawValue + " " + address.absoluteString
        let cached: MediaCatalog? = Self.recentLock.withLock {
            Self.recent = Self.recent.filter { Date().timeIntervalSince($0.value.date) < Self.recentLifetime }
            return Self.recent[key]?.catalog
        }
        if let cached { return cached }
        let catalog = try await read(source, address, headers: headers)
        Self.recentLock.withLock { Self.recent[key] = (Date(), catalog) }
        return catalog
    }

    /// Forgets a cached catalog, e.g. when a download from it failed (its addresses may have expired).
    public static func forget(_ source: MediaPlan.Source, _ address: URL) {
        _ = recentLock.withLock { recent.removeValue(forKey: source.rawValue + " " + address.absoluteString) }
    }

    func read(_ source: MediaPlan.Source, _ address: URL, headers: [String: String]) async throws -> MediaCatalog {
        switch source {
        case .hls: return try await hls(address, headers: headers)
        case .dash:
            let (data, _) = try await fetch(address, headers: headers)
            return MediaCatalog(title: nil, tracks: try DASH.tracks(data, url: address, headers: headers), canUseFFmpeg: canUseFFmpeg)
        case .extractor:
            return try await extract(address, headers: headers)
        }
    }

    // MARK: - HLS

    func hls(_ url: URL, headers: [String: String]) async throws -> MediaCatalog {
        let (data, final) = try await fetch(url, headers: headers)
        let text = String(decoding: data, as: UTF8.self)
        guard text.hasPrefix("#EXTM3U") || text.contains("#EXTINF") || text.contains("#EXT-X-STREAM-INF") else {
            throw MediaError.notMedia(String(localized: "This address isn't an HLS playlist."))
        }
        switch try HLS.parse(text, url: final) {
        case .media(let media):
            if media.isLive { throw MediaError.live }
            let track = MediaTrack(id: "hls-stream", kind: .muxed, container: media.container, delivery: .playlist(final), headers: headers)
            return MediaCatalog(title: nil, tracks: [track], canUseFFmpeg: canUseFFmpeg)
        case .master(let master):
            var tracks = HLS.tracks(master: master, headers: headers)
            guard !tracks.isEmpty else { throw MediaError.noFormats }
            // Variants only say what they are once their own playlist is read. Read the first video and
            // the first audio playlist: their container (TS or fragmented MP4), length, protection and
            // whether they are live apply to the whole stream.
            for kind in [MediaTrack.Kind.video, .muxed, .audio] {
                guard let sample = tracks.first(where: { $0.kind == kind }), case .playlist(let p) = sample.delivery else { continue }
                let (d, f) = try await fetch(p, headers: headers)
                guard case .media(let media) = try HLS.parse(String(decoding: d, as: UTF8.self), url: f) else { continue }
                if media.isLive { throw MediaError.live }
                for i in tracks.indices where tracks[i].kind == kind {
                    tracks[i].container = kind == .audio && media.container == "mp4" ? "m4a" : media.container
                    // Audio renditions don't state a bitrate; 128 kbps is typical, good enough for an estimate.
                    if let bitrate = tracks[i].bitrate ?? (kind == .audio ? 128_000 : nil), media.duration > 0 {
                        tracks[i].estimatedBytes = Int64(Double(bitrate) / 8 * media.duration)
                    }
                }
            }
            return MediaCatalog(title: nil, tracks: tracks, canUseFFmpeg: canUseFFmpeg)
        }
    }

    // MARK: - yt-dlp

    func extract(_ page: URL, headers: [String: String]) async throws -> MediaCatalog {
        guard let tools, tools.canExtract else { throw MediaError.toolsMissing }
        do {
            return try ExtractorOutput.catalog(try await tools.extract(page, headers: headers), canUseFFmpeg: canUseFFmpeg)
        } catch MediaError.extractor(let message) {
            // Sites change; yt-dlp releases follow within days. Get the newest one and try once more —
            // unless the site refused this video or visitor, which no update changes.
            guard !ExtractorOutput.isSiteRefusal(message), await tools.updateAfterFailure() else {
                throw MediaError.extractor(ExtractorOutput.explain(message))
            }
            do {
                return try ExtractorOutput.catalog(try await tools.extract(page, headers: headers), canUseFFmpeg: canUseFFmpeg)
            } catch MediaError.extractor(let message) {
                throw MediaError.extractor(ExtractorOutput.explain(message))
            }
        }
    }

    /// The videos of a playlist (yt-dlp), with the same update-and-retry as for one video.
    public func playlist(_ page: URL, headers: [String: String]) async throws -> PlaylistListing {
        guard let tools, tools.canExtract else { throw MediaError.toolsMissing }
        do {
            return try ExtractorOutput.playlist(try await tools.listPlaylist(page, headers: headers))
        } catch MediaError.extractor(let message) {
            guard !ExtractorOutput.isSiteRefusal(message), await tools.updateAfterFailure() else {
                throw MediaError.extractor(ExtractorOutput.explain(message))
            }
            do {
                return try ExtractorOutput.playlist(try await tools.listPlaylist(page, headers: headers))
            } catch MediaError.extractor(let message) {
                throw MediaError.extractor(ExtractorOutput.explain(message))
            }
        }
    }

    // MARK: - Fetching

    func fetch(_ url: URL, headers: [String: String]) async throws -> (Data, URL) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw MediaError.notMedia(String(localized: "The server answered HTTP \(http.statusCode) for \(url.lastPathComponent)."))
        }
        return (data, response.url ?? url)
    }
}
