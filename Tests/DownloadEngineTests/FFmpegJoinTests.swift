import AVFoundation
import Foundation
import Testing
@testable import DownloadEngine

/// Copying AAC out of a transport stream (always), and the app's own ffmpeg joining real WebM/VP9/Opus parts and
/// turning a real HLS TS segment into MP4 (opt-in with LIVE_SOAK=1; needs build/tools/ffmpeg from scripts/build-ffmpeg.sh).
struct FFmpegJoinTests {
    // MARK: - A transport stream made by hand

    static func packet(pid: Int, start: Bool, _ payload: [UInt8]) -> [UInt8] {
        precondition(payload.count <= 184)
        var p: [UInt8] = [0x47, UInt8((start ? 0x40 : 0) | (pid >> 8)), UInt8(pid & 0xFF), 0x10]
        let stuffing = 184 - payload.count
        if stuffing > 0 {
            p[3] = 0x30
            p.append(UInt8(stuffing - 1))
            if stuffing > 1 { p.append(0); p += [UInt8](repeating: 0xFF, count: stuffing - 2) }
        }
        return p + payload
    }

    static func pes(streamID: UInt8, pts: UInt64, _ data: [UInt8]) -> [UInt8] {
        let ptsBytes: [UInt8] = [0x21 | UInt8((pts >> 29) & 0x0E), UInt8((pts >> 22) & 0xFF), 0x01 | UInt8((pts >> 14) & 0xFE),
                                 UInt8((pts >> 7) & 0xFF), 0x01 | UInt8((pts << 1) & 0xFE)]
        let length = 3 + 5 + data.count
        return [0, 0, 1, streamID, UInt8(length >> 8), UInt8(length & 0xFF), 0x80, 0x80, 5] + ptsBytes + data
    }

    static func transportStream(audio: [UInt8], audioPTS: UInt64, videoPTS: UInt64) -> Data {
        let crc: [UInt8] = [0, 0, 0, 0]
        let pat: [UInt8] = [0, 0x00, 0xB0, 13, 0x00, 0x01, 0xC1, 0, 0, 0x00, 0x01, 0xF0, 0x00] + crc
        let pmt: [UInt8] = [0, 0x02, 0xB0, 23, 0x00, 0x01, 0xC1, 0, 0, 0xE1, 0x00, 0xF0, 0x00,
                            0x1B, 0xE1, 0x00, 0xF0, 0x00,
                            0x0F, 0xE1, 0x01, 0xF0, 0x00] + crc
        var out: [UInt8] = []
        out += packet(pid: 0, start: true, pat)
        out += packet(pid: 0x1000, start: true, pmt)
        out += packet(pid: 0x100, start: true, pes(streamID: 0xE0, pts: videoPTS, [0, 0, 0, 1, 0x09, 0xF0]))
        let audioPES = pes(streamID: 0xC0, pts: audioPTS, audio)
        var rest = audioPES[...]
        var first = true
        while !rest.isEmpty {
            let piece = Array(rest.prefix(184))
            out += packet(pid: 0x101, start: first, piece)
            rest = rest.dropFirst(piece.count)
            first = false
        }
        return Data(out)
    }

    @Test func aacIsCopiedOutOfATransportStreamUnchanged() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tsaudio-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Two fake ADTS frames, longer than one packet.
        let audio = (0..<400).map { UInt8(truncatingIfNeeded: $0 * 7) }
        let ts = folder.appendingPathComponent("in.ts"), aac = folder.appendingPathComponent("out.aac")
        try Self.transportStream(audio: audio, audioPTS: 891_000, videoPTS: 900_000).write(to: ts)
        let result = try TSAudio.extractAAC(from: ts, to: aac)
        #expect(try Data(contentsOf: aac) == Data(audio))
        #expect(result.bytes == audio.count)
        #expect(abs(result.audioStartsAfterVideo - -0.1) < 0.0001)
    }

    @Test func aFileThatIsNoTransportStreamIsRefused() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tsaudio-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("in.ts")
        try Data(repeating: 0x20, count: 188 * 3).write(to: file)
        #expect(throws: TSAudio.Failure.self) { try TSAudio.extractAAC(from: file, to: folder.appendingPathComponent("out.aac")) }
    }

    // MARK: - The app's ffmpeg on real files

    static let ffmpeg = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("build/tools/ffmpeg")

    static var live: Bool {
        ProcessInfo.processInfo.environment["LIVE_SOAK"] != nil && FileManager.default.isExecutableFile(atPath: ffmpeg.path)
    }

    static func fetch(_ address: String, to file: URL) async throws {
        var request = URLRequest(url: URL(string: address)!)
        request.setValue("Mozilla/5.0 (Macintosh)", forHTTPHeaderField: "User-Agent")
        let (temp, response) = try await URLSession.shared.download(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200, "\(address)")
        try FileManager.default.moveItem(at: temp, to: file)
    }

    static func ffmpeg(_ args: [String]) async throws -> String {
        let r = try await ProcessRunner.run(ffmpeg, ["-hide_banner"] + args, timeout: 600)
        return String(decoding: r.errors, as: UTF8.self)
    }

    @Test(.enabled(if: live)) func webmVideoAndOpusAudioAreJoinedIntoMKV() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ffmpeg-live-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Wikimedia Commons' 240p VP9 + Opus transcode of Big Buck Bunny, split into the separate parts video sites send.
        let source = folder.appendingPathComponent("bbb.webm")
        try await Self.fetch("https://upload.wikimedia.org/wikipedia/commons/transcoded/c/c0/Big_Buck_Bunny_4K.webm/Big_Buck_Bunny_4K.webm.240p.vp9.webm", to: source)
        let v = folder.appendingPathComponent("v.webm"), a = folder.appendingPathComponent("a.webm")
        _ = try await Self.ffmpeg(["-loglevel", "error", "-i", source.path, "-map", "0:v", "-c", "copy", v.path])
        _ = try await Self.ffmpeg(["-loglevel", "error", "-i", source.path, "-map", "0:a", "-c", "copy", a.path])

        let video = MediaTrack(id: "v", kind: .video, container: "webm", codecs: "vp9", delivery: .file(v.absoluteURL))
        let audio = MediaTrack(id: "a", kind: .audio, container: "webm", codecs: "opus", delivery: .file(a.absoluteURL))
        let out = try await Muxer.combine([(video, v), (audio, a)], into: folder.appendingPathComponent("Big Buck Bunny.mkv"), ffmpeg: Self.ffmpeg)
        #expect(out.pathExtension == "mkv")
        let info = try await Self.ffmpeg(["-i", out.path])
        #expect(info.contains("Video: vp9"))
        #expect(info.contains("Audio: opus"))
        #expect(info.contains("Duration: 00:10:34"))

        // Asked for MP4, VP9 from WebM would come out unreadable: the join notices and saves MKV instead.
        let mp4 = try await Muxer.combine([(video, v), (audio, a)], into: folder.appendingPathComponent("again.mp4"), ffmpeg: Self.ffmpeg)
        #expect(mp4.pathExtension == "mkv")
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("again.mp4").path))
    }

    @Test(.enabled(if: live)) func anHLSTransportStreamBecomesAnMP4ThatMacOSPlays() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ffmpeg-live-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Apple's public HLS example: H.264 + AAC in MPEG-TS, three segments joined as the app saves them.
        var stream = Data()
        for i in 0..<3 {
            let part = folder.appendingPathComponent("seg\(i).ts")
            try await Self.fetch("https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_4x3/gear1/fileSequence\(i).ts", to: part)
            stream.append(try Data(contentsOf: part))
        }
        let ts = folder.appendingPathComponent("stream.ts")
        try stream.write(to: ts)
        let track = MediaTrack(id: "t", kind: .muxed, container: "ts", delivery: .file(ts.absoluteURL))
        let out = try await Muxer.combine([(track, ts)], into: folder.appendingPathComponent("bipbop.mp4"), ffmpeg: Self.ffmpeg)
        #expect(out.pathExtension == "mp4")
        let asset = AVURLAsset(url: out)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
        let seconds = try await asset.load(.duration).seconds
        #expect(seconds > 29 && seconds < 31, "duration \(seconds)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix("ts-parts-") })
    }
}
