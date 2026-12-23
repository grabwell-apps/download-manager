@preconcurrency import AVFoundation
import Foundation

/// Puts downloaded tracks into the finished file. Video + audio in MP4 are combined by macOS itself
/// (AVFoundation, no re-encoding). Other pairs (WebM, VP9, Opus, TS audio) are joined by ffmpeg, which ships in the app.
enum Muxer {
    /// Returns the finished file: `output`, or the same name ending in .ts when a TS stream stays as it is.
    @discardableResult
    static func combine(_ parts: [(track: MediaTrack, file: URL)], into output: URL, ffmpeg: URL?) async throws -> URL {
        let fm = FileManager.default
        try? fm.removeItem(at: output)
        if parts.count == 1 {
            let part = parts[0]
            if part.track.container == "ts", output.pathExtension.lowercased() == "mp4", let ffmpeg {
                if (try? await runFFmpeg(ffmpeg, ["-i", part.file.path, "-map", "0", "-c", "copy", "-f", "mp4", output.path])) != nil,
                   await canOpen(output, ffmpeg: ffmpeg) {
                    return output
                }
                try? fm.removeItem(at: output)
                // The app's ffmpeg can't repackage AAC audio (it would need a decoder): it repackages the video,
                // the audio is copied out as it is, and macOS joins the two.
                if (try? await joinTransportStream(part.file, into: output, ffmpeg: ffmpeg)) != nil {
                    return output
                }
                // Neither worked: the stream as it came is still a playable file.
                try? fm.removeItem(at: output)
                let ts = output.deletingPathExtension().appendingPathExtension("ts")
                try? fm.removeItem(at: ts)
                try fm.moveItem(at: part.file, to: ts)
                return ts
            }
            try fm.moveItem(at: part.file, to: output)
            return output
        }
        let native = parts.count == 2 && MediaOption.canJoin(parts[0].track, parts[1].track, ffmpeg: false)
        if native {
            do {
                try await combineWithAVFoundation(video: parts[0].file, audio: parts[1].file, into: output)
                return output
            } catch {
                try? fm.removeItem(at: output)
                guard ffmpeg != nil else { throw error }
            }
        }
        guard let ffmpeg else {
            throw MediaError.combine(String(localized: "These video and audio parts need ffmpeg to be combined, and this copy of the app doesn’t include it. Pick an MP4 quality, or put ffmpeg in the app’s Tools folder."))
        }
        var args: [String] = []
        for p in parts { args += ["-i", p.file.path] }
        for i in parts.indices { args += ["-map", "\(i)"] }
        args += ["-c", "copy"]
        try await runFFmpeg(ffmpeg, args + [output.path])
        // ffmpeg can finish without complaint yet leave an MP4 nothing opens (e.g. VP9 from WebM); MKV holds anything.
        if output.pathExtension.lowercased() != "mkv", !(await canOpen(output, ffmpeg: ffmpeg)) {
            try? fm.removeItem(at: output)
            let mkv = output.deletingPathExtension().appendingPathExtension("mkv")
            try? fm.removeItem(at: mkv)
            try await runFFmpeg(ffmpeg, args + [mkv.path])
            return mkv
        }
        return output
    }

    /// True when ffmpeg can read the file back.
    static func canOpen(_ file: URL, ffmpeg: URL) async -> Bool {
        let result = try? await ProcessRunner.run(ffmpeg, ["-hide_banner", "-loglevel", "error", "-i", file.path,
                                                           "-map", "0", "-c", "copy", "-t", "1", "-f", "matroska", "-y", "/dev/null"], timeout: 120)
        return result?.status == 0
    }

    /// TS (H.264/HEVC + AAC) to MP4 without decoding anything: ffmpeg repackages the video, TSAudio copies the AAC
    /// frames out, AVFoundation puts both in the MP4.
    static func joinTransportStream(_ ts: URL, into output: URL, ffmpeg: URL) async throws {
        let fm = FileManager.default
        let work = ts.deletingLastPathComponent().appendingPathComponent("ts-parts-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let video = work.appendingPathComponent("video.mp4"), audio = work.appendingPathComponent("audio.aac")
        try await runFFmpeg(ffmpeg, ["-i", ts.path, "-map", "0:v:0", "-c", "copy", "-f", "mp4", video.path])
        let info = try TSAudio.extractAAC(from: ts, to: audio)
        // ffmpeg keeps the video's delay from the earliest stream; audio that starts later is placed later.
        try await combineWithAVFoundation(video: video, audio: audio, into: output, audioDelay: max(0, info.audioStartsAfterVideo))
    }

    static func combineWithAVFoundation(video: URL, audio: URL, into output: URL, audioDelay: Double = 0) async throws {
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)
        let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
        let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
        guard let v = videoTracks.first, let a = audioTracks.first else {
            throw MediaError.combine(String(localized: "The downloaded parts don't contain video and audio."))
        }
        let videoDuration = try await videoAsset.load(.duration)
        let audioDuration = try await audioAsset.load(.duration)
        let duration = CMTimeMinimum(videoDuration, audioDuration).seconds > 0 ? CMTimeMaximum(videoDuration, audioDuration) : videoDuration
        guard let cv = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let ca = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw MediaError.combine(String(localized: "Couldn't prepare the combined file."))
        }
        try cv.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(videoDuration, duration)), of: v, at: .zero)
        let delay = CMTime(seconds: audioDelay, preferredTimescale: 90_000)
        try ca.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(audioDuration, duration)), of: a, at: delay)
        cv.preferredTransform = try await v.load(.preferredTransform)

        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw MediaError.combine(String(localized: "macOS can't combine these parts without re-encoding."))
        }
        let type: AVFileType = output.pathExtension.lowercased() == "mov" ? .mov : .mp4
        export.outputURL = output
        export.outputFileType = type
        export.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously { c.resume() }
        }
        guard export.status == .completed else {
            throw MediaError.combine(String(localized: "Combining video and audio failed: \(export.error?.localizedDescription ?? "unknown error")."))
        }
    }

    static func runFFmpeg(_ ffmpeg: URL, _ args: [String]) async throws {
        let result = try await ProcessRunner.run(ffmpeg, ["-hide_banner", "-loglevel", "error", "-y"] + args, timeout: 3600)
        guard result.status == 0 else {
            let message = String(decoding: result.errors, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init) ?? "unknown error"
            throw MediaError.combine(String(localized: "ffmpeg couldn't combine the parts: \(message)"))
        }
    }
}
