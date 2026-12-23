import Foundation

/// Copies the AAC audio out of an MPEG transport stream (.ts) as an ADTS .aac file, byte for byte. The app's own
/// ffmpeg has no decoders, so it can't learn the AAC track's sample rate and refuses to repackage it; macOS reads the
/// .aac file directly and joins it with the video (Muxer). Only stream type 0x0F (AAC in ADTS frames) is handled.
enum TSAudio {
    struct Result: Equatable {
        /// Seconds from the first video picture to the first audio frame (negative: the audio starts first).
        var audioStartsAfterVideo: Double
        var bytes: Int
    }

    enum Failure: Error { case notTransportStream, noAACTrack }

    static func extractAAC(from ts: URL, to output: URL) throws -> Result {
        guard let input = try? FileHandle(forReadingFrom: ts) else { throw Failure.notTransportStream }
        defer { try? input.close() }
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let out = try FileHandle(forWritingTo: output)
        defer { try? out.close() }

        var pmtPIDs = Set<Int>()
        var audioPID: Int?
        var videoPID: Int?
        var audioPTS: UInt64?
        var videoPTS: UInt64?
        var pending = Data()   // audio PES payload waiting to be written
        var written = 0
        var carry = Data()
        var checkedSync = false

        func flush() throws {
            if !pending.isEmpty { try out.write(contentsOf: pending); written += pending.count; pending.removeAll(keepingCapacity: true) }
        }

        while true {
            let chunk = try input.read(upToCount: 188 * 4096) ?? Data()
            if chunk.isEmpty { break }
            carry.append(chunk)
            let usable = carry.count - carry.count % 188
            try carry.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let b = raw.bindMemory(to: UInt8.self)
                var p = 0
                while p + 188 <= usable {
                    defer { p += 188 }
                    guard b[p] == 0x47 else {
                        if !checkedSync { throw Failure.notTransportStream }
                        continue
                    }
                    checkedSync = true
                    let start = b[p + 1] & 0x40 != 0
                    let pid = Int(b[p + 1] & 0x1F) << 8 | Int(b[p + 2])
                    let control = (b[p + 3] >> 4) & 3
                    guard control & 1 != 0 else { continue }   // no payload
                    var o = p + 4
                    if control & 2 != 0 { o += 1 + Int(b[p + 4]) }
                    guard o < p + 188 else { continue }
                    let end = p + 188

                    if pid == 0 || pmtPIDs.contains(pid) {
                        guard start else { continue }
                        o += 1 + Int(b[o])   // pointer field
                        guard o + 8 < end else { continue }
                        let sectionEnd = min(end, o + 3 + (Int(b[o + 1] & 0x0F) << 8 | Int(b[o + 2])) - 4)
                        if pid == 0 {
                            var q = o + 8
                            while q + 4 <= sectionEnd {
                                let program = Int(b[q]) << 8 | Int(b[q + 1])
                                if program != 0 { pmtPIDs.insert(Int(b[q + 2] & 0x1F) << 8 | Int(b[q + 3])) }
                                q += 4
                            }
                        } else if b[o] == 0x02, o + 12 < end {
                            var q = o + 12 + (Int(b[o + 10] & 0x0F) << 8 | Int(b[o + 11]))
                            while q + 5 <= sectionEnd {
                                let type = b[q]
                                let es = Int(b[q + 1] & 0x1F) << 8 | Int(b[q + 2])
                                if type == 0x0F, audioPID == nil { audioPID = es }
                                if [0x1B, 0x24, 0x02].contains(type), videoPID == nil { videoPID = es }
                                q += 5 + (Int(b[q + 3] & 0x0F) << 8 | Int(b[q + 4]))
                            }
                        }
                        continue
                    }

                    guard pid == audioPID || pid == videoPID else { continue }
                    if start {
                        // PES header: 00 00 01, stream id, length, flags, header length, optional PTS.
                        guard o + 9 <= end, b[o] == 0, b[o + 1] == 0, b[o + 2] == 1 else { continue }
                        let headerLength = Int(b[o + 8])
                        if b[o + 7] & 0x80 != 0, o + 14 <= end {
                            let pts = UInt64(b[o + 9] & 0x0E) << 29 | UInt64(b[o + 10]) << 22 | UInt64(b[o + 11] & 0xFE) << 14
                                | UInt64(b[o + 12]) << 7 | UInt64(b[o + 13]) >> 1
                            if pid == audioPID, audioPTS == nil { audioPTS = pts }
                            if pid == videoPID, videoPTS == nil { videoPTS = pts }
                        }
                        o += 9 + headerLength
                        guard o <= end else { continue }
                    }
                    if pid == audioPID, o < end {
                        pending.append(UnsafeBufferPointer(rebasing: b[o..<end]))
                    }
                }
            }
            carry.removeFirst(usable)
            try flush()
        }
        try flush()
        guard audioPID != nil, written > 0 else {
            try? FileManager.default.removeItem(at: output)
            throw Failure.noAACTrack
        }
        var offset = 0.0
        if let a = audioPTS, let v = videoPTS {
            // PTS counts 90 kHz ticks in 33 bits and may wrap between the two.
            var d = Int64(a) - Int64(v)
            if d > 1 << 32 { d -= 1 << 33 } else if d < -(1 << 32) { d += 1 << 33 }
            offset = Double(d) / 90_000
        }
        return Result(audioStartsAfterVideo: offset, bytes: written)
    }
}
