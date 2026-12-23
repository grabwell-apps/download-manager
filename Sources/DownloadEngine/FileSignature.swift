import Foundation

/// What a file is, from its first bytes: for when the server's type says nothing useful ("application/octet-stream")
/// and the name has no extension, or a script's (download.php). Like the original, which checks the start of the
/// file for the start window and the link list. Only clear signatures count; anything unsure gives nil.
public enum FileSignature {
    /// How many bytes from the start of a file are enough to tell.
    public static let headLength = 64

    /// Server types that don't say what the file is.
    static let vagueTypes: Set<String> = ["application/octet-stream", "binary/octet-stream", "application/x-download",
                                          "application/force-download", "application/download", "application/unknown",
                                          "application/binary", "application/x-msdownload-unknown"]

    /// Extensions of pages and scripts that hand out files, which say nothing about the file itself.
    static let scriptExtensions: Set<String> = ["php", "php3", "php4", "php5", "asp", "aspx", "ashx", "jsp", "jspx", "cgi",
                                                "pl", "py", "do", "action", "cfm"]

    public static func isVague(_ mimeType: String?) -> Bool {
        guard let type = mimeType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased(),
              !type.isEmpty else { return true }
        return vagueTypes.contains(type)
    }

    /// Whether this name, with this server type, would gain from a look at the file's first bytes.
    public static func wouldHelp(name: String, mimeType: String?) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return isVague(mimeType) && (ext.isEmpty || scriptExtensions.contains(ext))
    }

    /// The usual extension for a file that starts with `bytes`, or nil when the start isn't a clear signature.
    public static func fileExtension(for bytes: [UInt8]) -> String? {
        func starts(_ prefix: [UInt8], at offset: Int = 0) -> Bool {
            bytes.count >= offset + prefix.count && Array(bytes[offset..<offset + prefix.count]) == prefix
        }
        func text(_ s: String, at offset: Int = 0) -> Bool { starts(Array(s.utf8), at: offset) }
        func contains(_ s: String) -> Bool {
            let needle = Array(s.utf8)
            guard bytes.count >= needle.count else { return false }
            return (0...(bytes.count - needle.count)).contains { Array(bytes[$0..<$0 + needle.count]) == needle }
        }

        if text("%PDF-") { return "pdf" }
        if starts([0x50, 0x4B, 0x03, 0x04]) { return text("mimetypeapplication/epub+zip", at: 30) ? "epub" : "zip" }
        if text("Rar!") && starts([0x1A, 0x07], at: 4) { return "rar" }
        if starts([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return "7z" }
        if starts([0x1F, 0x8B]) { return "gz" }
        if text("BZh") && bytes.count > 3 && (0x31...0x39).contains(bytes[3]) { return "bz2" }
        if starts([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return "xz" }
        if text("xar!") { return "pkg" }
        if starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
        if starts([0xFF, 0xD8, 0xFF]) { return "jpg" }
        if text("GIF87a") || text("GIF89a") { return "gif" }
        if text("RIFF") {
            if text("WEBP", at: 8) { return "webp" }
            if text("WAVE", at: 8) { return "wav" }
            if text("AVI ", at: 8) { return "avi" }
            return nil
        }
        if starts([0x1A, 0x45, 0xDF, 0xA3]) { return contains("webm") ? "webm" : "mkv" }
        if text("ftyp", at: 4), bytes.count >= 12 {
            let brand = String(decoding: bytes[8..<12], as: UTF8.self)
            switch brand {
            case "qt  ": return "mov"
            case "M4A ", "M4B ": return "m4a"
            case "heic", "heix", "mif1": return "heic"
            default: return "mp4"
            }
        }
        if text("ID3") { return "mp3" }
        if bytes.count >= 2, bytes[0] == 0xFF, [0xFB, 0xF3, 0xF2, 0xFA].contains(bytes[1]) { return "mp3" }
        if bytes.count >= 2, bytes[0] == 0xFF, [0xF1, 0xF9].contains(bytes[1]) { return "aac" }
        if text("OggS") { return "ogg" }
        if text("fLaC") { return "flac" }
        if starts([0x00, 0x00, 0x01, 0xBA]) { return "mpg" }
        if text("{\\rtf") { return "rtf" }
        if text("d8:announce") { return "torrent" }
        if text("MZ") { return "exe" }
        return nil
    }
}
