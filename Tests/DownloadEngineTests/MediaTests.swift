@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import DownloadEngine

// MARK: - Reading sources

struct HLSTests {
    let base = URL(string: "https://cdn.example/path/master.m3u8")!

    @Test func masterWithSeparateAudio() throws {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="audio/en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,AVERAGE-BANDWIDTH=1800000,RESOLUTION=1280x720,CODECS="avc1.4d401f,mp4a.40.2",AUDIO="aud"
        v720/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aud"
        https://other.example/v360.m3u8
        """
        guard case .master(let master) = try HLS.parse(text, url: base) else { Issue.record("not a master"); return }
        #expect(master.variants.count == 2)
        #expect(master.variants[0].url.absoluteString == "https://cdn.example/path/v720/index.m3u8")
        #expect(master.variants[0].height == 720)
        let tracks = HLS.tracks(master: master, headers: ["Referer": "https://site.example/"])
        #expect(tracks.filter { $0.kind == .video }.count == 2)
        let audio = try #require(tracks.first { $0.kind == .audio })
        #expect(audio.language == "en")
        #expect(audio.headers["Referer"] == "https://site.example/")
        let options = MediaOption.build(from: tracks, canUseFFmpeg: false)
        #expect(options.first?.label == "720p")
        #expect(options.first?.trackIDs.count == 2)
    }

    @Test func mediaPlaylistWithRangesKeysAndMap() throws {
        let text = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:10
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="700@0"
        #EXT-X-KEY:METHOD=AES-128,URI="https://keys.example/k1",IV=0x000102030405060708090a0b0c0d0e0f
        #EXTINF:6.0,
        #EXT-X-BYTERANGE:1000@700
        media.mp4
        #EXTINF:6.0,
        #EXT-X-BYTERANGE:1500
        media.mp4
        #EXT-X-KEY:METHOD=AES-128,URI="k2"
        #EXTINF:3.5,
        last.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let media) = try HLS.parse(text, url: base) else { Issue.record("not media"); return }
        #expect(!media.isLive)
        #expect(media.container == "mp4")
        #expect(media.initSegment?.byteRange == 0...699)
        #expect(media.segments.count == 3)
        #expect(media.segments[0].byteRange == 700...1699)
        #expect(media.segments[1].byteRange == 1700...3199) // continues after the previous range
        #expect(media.segments[0].key?.iv == Data((0..<16).map(UInt8.init)))
        #expect(media.segments[2].key?.url.absoluteString == "https://cdn.example/path/k2")
        #expect(media.segments[2].key?.effectiveIV == Data([UInt8](repeating: 0, count: 15) + [12]))
        #expect(abs(media.duration - 15.5) < 0.001)
    }

    @Test func protectedAndLiveStreamsAreRefused() throws {
        let drm = "#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://key\",KEYFORMAT=\"com.apple.streamingkeydelivery\"\n#EXTINF:6,\na.ts\n#EXT-X-ENDLIST"
        #expect(throws: MediaError.drmProtected) { try HLS.parse(drm, url: base) }
        let widevine = "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"data:x\",KEYFORMAT=\"urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed\"\n#EXTINF:6,\na.ts\n#EXT-X-ENDLIST"
        #expect(throws: MediaError.drmProtected) { try HLS.parse(widevine, url: base) }
        guard case .media(let live) = try HLS.parse("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\na.ts\n", url: base) else { return }
        #expect(live.isLive)
        guard case .media(let vod) = try HLS.parse("#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:4,\na.ts\n", url: base) else { return }
        #expect(!vod.isLive)
        #expect(vod.container == "ts")
    }
}

struct DASHTests {
    let url = URL(string: "https://cdn.example/v/manifest.mpd")!

    @Test func templatesTimelinesAndBaseURLs() throws {
        let xml = """
        <?xml version="1.0"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT7S">
          <BaseURL>media/</BaseURL>
          <Period duration="PT7S">
            <AdaptationSet contentType="video" mimeType="video/mp4">
              <SegmentTemplate timescale="1000" initialization="$RepresentationID$/init.mp4" media="$RepresentationID$/t$Time$.m4s">
                <SegmentTimeline><S t="0" d="2000" r="2"/><S d="1000"/></SegmentTimeline>
              </SegmentTemplate>
              <Representation id="v1080" bandwidth="5000000" width="1920" height="1080" codecs="avc1.640028"/>
              <Representation id="v480" bandwidth="1000000" width="854" height="480" codecs="avc1.4d401e"/>
            </AdaptationSet>
            <AdaptationSet contentType="audio" mimeType="audio/mp4" lang="en">
              <Representation id="a1" bandwidth="128000" codecs="mp4a.40.2">
                <SegmentTemplate initialization="a-init.mp4" media="a-$Number%03d$.m4s" startNumber="1" duration="2" timescale="1"/>
              </Representation>
            </AdaptationSet>
            <AdaptationSet mimeType="audio/mp4">
              <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/>
              <Representation id="secret" bandwidth="1"/>
            </AdaptationSet>
            <AdaptationSet contentType="video" mimeType="video/webm">
              <Representation id="vp9" bandwidth="900000" height="480" codecs="vp9">
                <BaseURL>https://other.example/vp9.webm</BaseURL>
                <SegmentBase indexRange="0-100"/>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        let tracks = try DASH.tracks(Data(xml.utf8), url: url, headers: [:])
        #expect(tracks.map(\.id).sorted() == ["dash-a1", "dash-v1080", "dash-v480", "dash-vp9"])
        let v = try #require(tracks.first { $0.id == "dash-v1080" })
        guard case .segments(let initSegment, let segments) = v.delivery else { Issue.record("no segments"); return }
        #expect(initSegment?.url.absoluteString == "https://cdn.example/v/media/v1080/init.mp4")
        #expect(segments.map(\.url.lastPathComponent) == ["t0.m4s", "t2000.m4s", "t4000.m4s", "t6000.m4s"])
        let a = try #require(tracks.first { $0.id == "dash-a1" })
        #expect(a.container == "m4a")
        #expect(a.language == "en")
        guard case .segments(_, let audioSegments) = a.delivery else { return }
        #expect(audioSegments.map(\.url.lastPathComponent) == ["a-001.m4s", "a-002.m4s", "a-003.m4s", "a-004.m4s"])
        let vp9 = try #require(tracks.first { $0.id == "dash-vp9" })
        #expect(vp9.container == "webm")
        #expect(vp9.delivery == .file(URL(string: "https://other.example/vp9.webm")!))

        let options = MediaOption.build(from: tracks, canUseFFmpeg: false)
        #expect(options.first?.trackIDs == ["dash-v1080", "dash-a1"])
        #expect(options.first(where: { $0.trackIDs.first == "dash-vp9" })?.isUsable == false)
        #expect(options.last?.audioOnly == true)
    }

    @Test func liveAndProtectedManifestsAreRefused() throws {
        #expect(throws: MediaError.live) {
            try DASH.tracks(Data("<MPD type=\"dynamic\"><Period/></MPD>".utf8), url: url, headers: [:])
        }
        let protected = """
        <MPD type="static" mediaPresentationDuration="PT4S"><Period><AdaptationSet contentType="video" mimeType="video/mp4">
        <ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011" value="cenc"/>
        <Representation id="v" bandwidth="1"><BaseURL>v.mp4</BaseURL></Representation></AdaptationSet></Period></MPD>
        """
        #expect(throws: MediaError.drmProtected) { try DASH.tracks(Data(protected.utf8), url: url, headers: [:]) }
        #expect(throws: (any Error).self) { try DASH.tracks(Data("<html></html>".utf8), url: url, headers: [:]) }
    }
}

/// Shaped like `yt-dlp -J` output for a YouTube video (fields trimmed to what we read).
func extractorFixture(base: URL, videoChunk: Int = 10_485_760, sizes: (video: Int, audio: Int) = (4_000_000, 1_000_000)) -> Data {
    let b = base.absoluteString
    let json = """
    {"id":"abc123","title":"Test: Clip / One","_type":"video","live_status":"not_live","formats":[
     {"format_id":"sb0","format_note":"storyboard","ext":"mhtml","protocol":"mhtml","url":"https://i.ytimg.example/sb","vcodec":"none","acodec":"none"},
     {"format_id":"140","ext":"m4a","protocol":"https","url":"\(b)/a.m4a?expire=1","vcodec":"none","acodec":"mp4a.40.2","abr":129.5,"filesize":\(sizes.audio),
      "http_headers":{"User-Agent":"TestAgent/1.0","Accept":"*/*"},"downloader_options":{"http_chunk_size":10485760}},
     {"format_id":"251","ext":"webm","protocol":"https","url":"\(b)/a.webm","vcodec":"none","acodec":"opus","abr":140.1},
     {"format_id":"137","ext":"mp4","protocol":"https","url":"\(b)/v.mp4?expire=1","vcodec":"avc1.640028","acodec":"none","width":1920,"height":1080,"tbr":4000.5,
      "filesize":\(sizes.video),"http_headers":{"User-Agent":"TestAgent/1.0"},"downloader_options":{"http_chunk_size":\(videoChunk)}},
     {"format_id":"248","ext":"webm","protocol":"https","url":"\(b)/v.webm","vcodec":"vp9","acodec":"none","width":1920,"height":1080,"tbr":2500},
     {"format_id":"18","ext":"mp4","protocol":"https","url":"\(b)/m.mp4","vcodec":"avc1.42001E","acodec":"mp4a.40.2","width":640,"height":360,"tbr":500},
     {"format_id":"hls-720","ext":"mp4","protocol":"m3u8_native","url":"\(b)/x.m3u8","vcodec":"avc1.4d401f","acodec":"mp4a.40.2","height":720,"tbr":2000},
     {"format_id":"secret","ext":"mp4","protocol":"https","url":"\(b)/d.mp4","has_drm":true,"vcodec":"avc1","acodec":"none","height":2160}
    ],
    "subtitles":{"en":[{"ext":"json3","url":"\(b)/sub-en.json"},{"ext":"vtt","url":"\(b)/sub-en.vtt","name":"English"}],
                 "live_chat":[{"ext":"json","url":"\(b)/chat"}]},
    "automatic_captions":{"en":[{"ext":"vtt","url":"\(b)/auto-en.vtt"}],"de":[{"ext":"srt","url":"\(b)/auto-de.srt","name":"German"}]}}
    """
    return Data(json.utf8)
}

struct ExtractorTests {
    @Test func youtubeShapedOutputBecomesChoices() throws {
        let catalog = try ExtractorOutput.catalog(extractorFixture(base: URL(string: "https://rr1.example")!), canUseFFmpeg: false)
        #expect(catalog.title == "Test: Clip / One")
        #expect(!catalog.tracks.contains { $0.id == "sb0" || $0.id == "secret" })
        let best = try #require(catalog.options.first)
        #expect(best.trackIDs == ["137", "140"])
        #expect(best.isUsable)
        #expect(best.outputExtension == "mp4")
        #expect(best.estimatedBytes == 5_000_000)
        let vp9 = try #require(catalog.options.first { $0.trackIDs.first == "248" })
        #expect(vp9.trackIDs == ["248", "251"])
        #expect(!vp9.isUsable)
        #expect(vp9.detail.contains("ffmpeg"))
        #expect(catalog.options.contains { $0.trackIDs == ["hls-720"] && $0.height == 720 })
        #expect(catalog.options.contains { $0.trackIDs == ["18"] })
        let audio = try #require(catalog.options.last)
        #expect(audio.audioOnly && audio.trackIDs == ["140"] && audio.outputExtension == "m4a")
        let video = try #require(catalog.tracks.first { $0.id == "137" })
        #expect(video.requestChunk == 10_485_760)
        #expect(video.headers["User-Agent"] == "TestAgent/1.0")

        let withFFmpeg = try ExtractorOutput.catalog(extractorFixture(base: URL(string: "https://rr1.example")!), canUseFFmpeg: true)
        #expect(withFFmpeg.options.first { $0.trackIDs.first == "248" }?.outputExtension == "mkv")
        #expect(withFFmpeg.options.first { $0.trackIDs.first == "248" }?.isUsable == true)
    }

    @Test func subtitlesArePickedByLanguage() throws {
        let catalog = try ExtractorOutput.catalog(extractorFixture(base: URL(string: "https://rr1.example")!), canUseFFmpeg: false)
        #expect(catalog.subtitles.count == 3, "live chat and json-only entries are left out")
        let en = catalog.subtitles(for: ["en"])
        #expect(en.count == 1 && en[0].automatic == false && en[0].ext == "vtt" && en[0].name == "English")
        let de = catalog.subtitles(for: ["de-DE"])
        #expect(de.first?.automatic == true && de.first?.ext == "srt", "only automatic German, in SRT")
        #expect(catalog.subtitles(for: ["fr"]).isEmpty)
    }

    @Test func choicesSurviveChangedFormats() throws {
        let catalog = try ExtractorOutput.catalog(extractorFixture(base: URL(string: "https://rr1.example")!), canUseFFmpeg: false)
        #expect(catalog.tracks(for: .best).map(\.id) == ["137", "140"])
        // Ids no longer offered: nearest height at or below.
        let old = MediaChoice(trackIDs: ["299", "140"], height: 800, audioOnly: false, label: "800p")
        #expect(catalog.tracks(for: old).first?.height == 720)
        #expect(catalog.tracks(for: MediaChoice(trackIDs: [], height: nil, audioOnly: true, label: "")).map(\.id) == ["140"])
    }

    @Test func liveAndErrors() throws {
        #expect(throws: MediaError.live) {
            try ExtractorOutput.catalog(Data(#"{"title":"x","is_live":true,"formats":[]}"#.utf8), canUseFFmpeg: false)
        }
        #expect(throws: MediaError.drmProtected) {
            try ExtractorOutput.catalog(Data(#"{"title":"x","formats":[{"format_id":"1","url":"https://a/b","has_drm":true}]}"#.utf8), canUseFFmpeg: false)
        }
        let stderr = "WARNING: [youtube] something\nERROR: [youtube] KSXkNKyE6yI: Sign in to confirm you're not a bot. Use --cookies.\n"
        #expect(ExtractorOutput.errorMessage(stderr) == "Sign in to confirm you're not a bot. Use --cookies.")
        #expect(ExtractorOutput.errorMessage("ERROR: Unsupported URL: https://example.com/") == "Unsupported URL: https://example.com/")
    }

    @Test func checksumFiles() throws {
        let a = String(repeating: "a", count: 64), b = String(repeating: "B", count: 64)
        let sums = "\(a)  yt-dlp\n\(b)  yt-dlp_macos\n\(a)  yt-dlp_macos.zip\n"
        #expect(MediaTools.parseChecksum(sums, for: "yt-dlp_macos") == b.lowercased())
        #expect(MediaTools.parseChecksum("\(a) *deno-aarch64-apple-darwin.zip\n", for: "deno-aarch64-apple-darwin.zip") == a)
        #expect(MediaTools.parseChecksum(a + "\n", for: "anything") == a)
        #expect(MediaTools.parseChecksum("\(a)  other\n\(b)  more", for: "yt-dlp_macos") == nil)
        let jar = try #require(MediaTools.cookieFile("SID=abc; HSID=x=y; bad\u{7}=1; =empty", for: URL(string: "https://www.youtube.com/watch?v=1")!,
                                                     now: Date(timeIntervalSince1970: 1_000_000)))
        #expect(jar == "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t1086400\tSID\tabc\n.youtube.com\tTRUE\t/\tTRUE\t1086400\tHSID\tx=y\n")
        #expect(MediaTools.cookieFile("", for: URL(string: "https://a.example")!) == nil)
        #expect(ExtractorOutput.isSiteRefusal("Sign in to confirm you’re not a bot. Use --cookies"))
        #expect(!ExtractorOutput.isSiteRefusal("Signature extraction failed"))
        #expect(ExtractorOutput.explain("Sign in to confirm you’re not a bot.").contains("Send the site's cookies with each link"))
        #expect(MediaResolver.source(for: URL(string: "https://x/y/master.m3u8?t=1")!) == .hls)
        #expect(MediaResolver.source(for: URL(string: "https://x/manifest.mpd")!) == .dash)
        #expect(MediaResolver.source(for: URL(string: "https://www.youtube.com/watch?v=x")!) == .extractor)
    }
}

// MARK: - Downloading streams

final class FakeTools: MediaToolProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Result<Data, MediaError>]
    private(set) var updates = 0
    private(set) var extractions = 0
    let updateHelps: Bool

    init(_ answers: [Result<Data, MediaError>], updateHelps: Bool = true) {
        self.answers = answers
        self.updateHelps = updateHelps
    }

    var ffmpegURL: URL? { nil }
    var canExtract: Bool { true }

    func extract(_ page: URL, headers: [String: String]) async throws -> Data {
        let answer: Result<Data, MediaError> = lock.withLock {
            extractions += 1
            return answers.count > 1 ? answers.removeFirst() : answers[0]
        }
        return try answer.get()
    }

    func listPlaylist(_ page: URL, headers: [String: String]) async throws -> Data { try await extract(page, headers: headers) }

    func updateAfterFailure() async -> Bool {
        lock.withLock { updates += 1 }
        return updateHelps
    }
}

enum TestMedia {
    /// A short H.264 video with no audio.
    static func video(_ url: URL, frames: Int = 30) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
                                                                           AVVideoWidthKey: 160, AVVideoHeightKey: 96])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 96])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { usleep(1000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            memset(CVPixelBufferGetBaseAddress(buffer!), Int32(frame * 8 % 255), CVPixelBufferGetDataSize(buffer!))
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw writer.error ?? MediaError.noFormats }
    }

    /// A short AAC tone in an .m4a.
    static func audio(_ url: URL, seconds: Double = 1) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100,
                                                                           AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        var asbd = AudioStreamBasicDescription(mSampleRate: 44100, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                               mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
                                               mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let frames = 1024
        for chunk in 0..<Int(44100 * seconds) / frames {
            let samples = (0..<frames).map { i in Int16(sin(Double(chunk * frames + i) * 2 * .pi * 440 / 44100) * 8000) }
            let bytes = frames * 2
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                               customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &block)
            samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes) }
            var sample: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format!,
                                                                 sampleCount: frames, presentationTimeStamp: CMTime(value: CMTimeValue(chunk * frames), timescale: 44100),
                                                                 packetDescriptions: nil, sampleBufferOut: &sample)
            while !input.isReadyForMoreMediaData { usleep(1000) }
            input.append(sample!)
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw writer.error ?? MediaError.noFormats }
    }

    static func trackCounts(_ url: URL) async throws -> (video: Int, audio: Int) {
        let asset = AVURLAsset(url: url)
        return (try await asset.loadTracks(withMediaType: .video).count, try await asset.loadTracks(withMediaType: .audio).count)
    }
}

@MainActor
@Suite(.serialized)
struct MediaDownloadTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("media-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func waitFor(_ center: DownloadCenter, _ id: UUID, timeout: TimeInterval = 30) async throws -> DownloadItem {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let item = center.item(id), item.status == .completed || item.status == .failed { return item }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("timed out; last state: \(String(describing: center.item(id)?.status)) \(center.item(id)?.media?.phase ?? "")")
        return try #require(center.item(id))
    }

    func hiddenParts() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(".") }
    }

    @Test func requestsAreCappedToTheChunkSize() async throws {
        let body = testBytes(1_000_000, seed: 21)
        let server = try TestServer(.init(body: body))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.defaultConnections = 2
        let id = center.add(url: base.appendingPathComponent("big.bin"), start: false)
        center.update(id) { $0.maxRequestBytes = 100_000 }
        center.resume([id])
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, center.item(id)?.status != .completed, center.item(id)?.status != .failed {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let item = try #require(center.item(id))
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(try Data(contentsOf: item.destination) == body)
        let spans = server.requests.compactMap(\.range).compactMap { r -> Int? in
            let parts = r.dropFirst(6).split(separator: "-").compactMap { Int($0) }
            return parts.count == 2 ? parts[1] - parts[0] + 1 : nil
        }
        #expect(spans.count >= 10)
        #expect(spans.allSatisfy { $0 <= 100_000 })
    }

    @Test func encryptedHLSStreamDownloadsAndJoins() async throws {
        let key = testBytes(16, seed: 99)
        let pieces = (0..<4).map { testBytes(150_000 + $0 * 1000, seed: UInt8(30 + $0)) }
        var routes: [String: Data] = ["/key.bin": key]
        var playlist = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:5\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"\n"
        for (i, piece) in pieces.enumerated() {
            let iv = SegmentKey(url: URL(string: "x:")!, iv: nil, sequence: 5 + i).effectiveIV
            routes["/hd/s\(i).ts"] = encryptForTesting(piece, key: key, iv: iv)
            playlist += "#EXTINF:4.0,\nhd/s\(i).ts\n"
        }
        playlist += "#EXT-X-ENDLIST\n"
        routes["/high.m3u8"] = Data(playlist.replacingOccurrences(of: "\"key.bin\"", with: "\"/key.bin\"").utf8)
        routes["/low.m3u8"] = Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nlow0.ts\n#EXT-X-ENDLIST\n".utf8)
        routes["/master.m3u8"] = Data("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2"
        low.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720,CODECS="avc1.4d401f,mp4a.40.2"
        high.m3u8
        """.utf8)
        let server = try TestServer(.init(body: Data(), routes: routes))
        let base = try await server.start()
        defer { server.stop() }

        let master = base.appendingPathComponent("master.m3u8")
        let catalog = try await MediaResolver(tools: nil).catalog(.hls, master, headers: [:])
        #expect(catalog.options.map(\.label) == ["720p", "360p"])
        #expect(catalog.options.first?.outputExtension == "ts")

        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.addMedia(MediaPlan(source: .hls, address: master, choice: .best, title: "Stream test"))
        let item = try await waitFor(center, id)
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(item.fileName == "Stream test.ts")
        #expect(try Data(contentsOf: item.destination) == pieces.reduce(Data(), +))
        #expect(!server.requests.contains { $0.path.contains("low0") })
        #expect(hiddenParts().isEmpty)
    }

    @Test func dashStreamDownloadsAndJoins() async throws {
        let initData = testBytes(2_000, seed: 40)
        let pieces = (1...3).map { testBytes(80_000, seed: UInt8(40 + $0)) }
        var routes: [String: Data] = ["/m/init-v1.mp4": initData]
        for (i, p) in pieces.enumerated() { routes[String(format: "/m/seg-v1-%03d.m4s", i + 1)] = p }
        routes["/m/manifest.mpd"] = Data("""
        <MPD type="static" mediaPresentationDuration="PT6S"><Period>
        <AdaptationSet contentType="video" mimeType="video/mp4">
        <SegmentTemplate initialization="init-$RepresentationID$.mp4" media="seg-$RepresentationID$-$Number%03d$.m4s" duration="2" timescale="1"/>
        <Representation id="v1" bandwidth="300000" width="640" height="360" codecs="avc1.4d401e"/>
        </AdaptationSet></Period></MPD>
        """.utf8)
        let server = try TestServer(.init(body: Data(), routes: routes))
        let base = try await server.start()
        defer { server.stop() }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.addMedia(MediaPlan(source: .dash, address: base.appendingPathComponent("m/manifest.mpd"), choice: .best),
                                 fileName: "clip")
        let item = try await waitFor(center, id)
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(try Data(contentsOf: item.destination) == pieces.reduce(initData, +))
        #expect(hiddenParts().isEmpty)
    }

    @Test func aVideosPartsWaitInTheUnfinishedFolder() async throws {
        let initData = testBytes(2_000, seed: 50)
        let pieces = (1...2).map { testBytes(60_000, seed: UInt8(50 + $0)) }
        var routes: [String: Data] = ["/m/init-v1.mp4": initData]
        for (i, p) in pieces.enumerated() { routes[String(format: "/m/seg-v1-%03d.m4s", i + 1)] = p }
        routes["/m/manifest.mpd"] = Data("""
        <MPD type="static" mediaPresentationDuration="PT4S"><Period>
        <AdaptationSet contentType="video" mimeType="video/mp4">
        <SegmentTemplate initialization="init-$RepresentationID$.mp4" media="seg-$RepresentationID$-$Number%03d$.m4s" duration="2" timescale="1"/>
        <Representation id="v1" bandwidth="300000" width="640" height="360" codecs="avc1.4d401e"/>
        </AdaptationSet></Period></MPD>
        """.utf8)
        let server = try TestServer(.init(body: Data(), routes: routes))
        let base = try await server.start()
        defer { server.stop() }
        let unfinished = folder.appendingPathComponent("Unfinished", isDirectory: true)
        let target = folder.appendingPathComponent("Not yet made", isDirectory: true)
        let center = DownloadCenter(stateURL: nil, defaultFolder: target)
        center.unfinishedFolder = unfinished
        let id = center.addMedia(MediaPlan(source: .dash, address: base.appendingPathComponent("m/manifest.mpd"), choice: .best),
                                 fileName: "clip")
        let item = try await waitFor(center, id)
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(item.unfinishedFolder == unfinished)
        #expect(item.destination.deletingLastPathComponent().standardizedFileURL == target.standardizedFileURL)
        #expect(try Data(contentsOf: item.destination) == pieces.reduce(initData, +))
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: unfinished.path)) ?? []).isEmpty, "its parts folder is gone")
    }

    @Test func macOSCombinesVideoAndAudio() async throws {
        let video = folder.appendingPathComponent("v.mp4"), audio = folder.appendingPathComponent("a.m4a")
        try TestMedia.video(video)
        try TestMedia.audio(audio)
        #expect(try await TestMedia.trackCounts(video) == (1, 0))
        let out = folder.appendingPathComponent("out.mp4")
        try await Muxer.combineWithAVFoundation(video: video, audio: audio, into: out)
        #expect(try await TestMedia.trackCounts(out) == (1, 1))
    }

    @Test func siteVideoFoundByTheExtractorIsDownloadedAndCombined() async throws {
        let video = folder.appendingPathComponent("src-v.mp4"), audio = folder.appendingPathComponent("src-a.m4a")
        try TestMedia.video(video, frames: 60)
        try TestMedia.audio(audio, seconds: 2)
        let videoData = try Data(contentsOf: video), audioData = try Data(contentsOf: audio)
        let server = try TestServer(.init(body: Data(), routes: ["/v.mp4": videoData, "/a.m4a": audioData,
                                                                 "/sub-en.vtt": Data("WEBVTT\n\n00:00.000 --> 00:01.000\nHello\n".utf8)]))
        let base = try await server.start()
        defer { server.stop() }

        // The first try fails like an outdated extractor; after an update the second works.
        let json = extractorFixture(base: base, videoChunk: 8_000, sizes: (videoData.count, audioData.count))
        let tools = FakeTools([.failure(.extractor("Signature extraction failed")), .success(json)])
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.mediaTools = tools
        let page = URL(string: "https://www.youtube.com/watch?v=abc123")!
        var choice = MediaChoice.best
        choice.subtitleLanguages = ["en", "fr"]   // no French: left out
        let id = center.addMedia(MediaPlan(source: .extractor, address: page, choice: choice))
        let item = try await waitFor(center, id)
        #expect(item.status == .completed, "\(item.errorMessage ?? "")")
        #expect(tools.updates == 1 && tools.extractions == 2)
        let subtitle = item.destination.deletingPathExtension().appendingPathExtension("en.vtt")
        #expect(try String(contentsOf: subtitle, encoding: .utf8).hasPrefix("WEBVTT"), "the written English subtitles, next to the video")
        #expect(item.fileName.hasSuffix(".mp4") && item.fileName.hasPrefix("Test"))
        #expect(try await TestMedia.trackCounts(item.destination) == (1, 1))
        #expect(item.media?.parts.isEmpty == true)
        #expect(hiddenParts().isEmpty)
        // The video came in pieces of at most the extractor's chunk size, with its headers.
        let videoRanges = server.requests.filter { $0.path.hasPrefix("/v.mp4") }.compactMap(\.range)
        #expect(videoRanges.count >= videoData.count / 8_000)
    }

    @Test func extractorFailureIsReported() async throws {
        let tools = FakeTools([.failure(.extractor("Video unavailable"))], updateHelps: false)
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        center.mediaTools = tools
        let id = center.addMedia(MediaPlan(source: .extractor, address: URL(string: "https://www.youtube.com/watch?v=gone")!, choice: .best))
        let item = try await waitFor(center, id)
        #expect(item.status == .failed)
        #expect(item.errorMessage == "Video unavailable")
        #expect(tools.extractions == 1)

        let none = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id2 = none.addMedia(MediaPlan(source: .extractor, address: URL(string: "https://www.youtube.com/watch?v=x")!, choice: .best))
        let item2 = try await waitFor(none, id2)
        #expect(item2.errorMessage == MediaError.toolsMissing.errorDescription)
    }
}
