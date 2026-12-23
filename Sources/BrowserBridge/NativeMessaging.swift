import Foundation

/// Chrome/Firefox native messaging: each message is a 32-bit length in native byte order
/// (little-endian on every Mac) followed by that many bytes of UTF-8 JSON.
public enum NativeMessaging {
    /// Largest message we accept from a browser. A page's full link list fits easily.
    public static let maxIncoming = 8 << 20
    /// Browsers refuse messages from a host larger than 1 MB.
    public static let maxOutgoing = 1 << 20

    public enum Failure: Error, Equatable {
        case tooLarge(Int)
        case truncated
    }

    /// Wraps JSON in a length prefix.
    public static func frame(_ json: Data) -> Data {
        var length = UInt32(json.count).littleEndian
        return Data(bytes: &length, count: 4) + json
    }

    /// Reads one message from a stream. Nil at a clean end of input.
    public static func readMessage(_ read: (Int) -> Data) throws -> Data? {
        let header = readExactly(4, read)
        if header.isEmpty { return nil }
        guard header.count == 4 else { throw Failure.truncated }
        let length = Int(header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
        guard length <= maxIncoming else { throw Failure.tooLarge(length) }
        let body = readExactly(length, read)
        guard body.count == length else { throw Failure.truncated }
        return body
    }

    /// Splits a buffer holding whole messages (used by tests and by `readMessage`'s callers).
    public static func messages(in buffer: Data) throws -> [Data] {
        var offset = buffer.startIndex
        var out: [Data] = []
        while let message = try readMessage({ n in
            let end = min(buffer.endIndex, offset + n)
            defer { offset = end }
            return buffer[offset..<end]
        }) { out.append(Data(message)) }
        return out
    }

    private static func readExactly(_ count: Int, _ read: (Int) -> Data) -> Data {
        var data = Data()
        while data.count < count {
            let chunk = read(count - data.count)
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        return data
    }
}
