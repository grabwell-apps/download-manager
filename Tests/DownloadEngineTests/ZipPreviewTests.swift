import Foundation
import Testing
@testable import DownloadEngine

/// Builds a small "stored" (uncompressed) zip; the CRCs are zero because the preview never reads them.
private func makeZip(_ files: [(String, Data)], comment: Data = Data()) -> Data {
    func u16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
    func u32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
    func join(_ parts: [Data]) -> Data { parts.reduce(Data(), +) }
    var out = Data(), directory = Data()
    for (name, body) in files {
        let offset = out.count, nameBytes = Data(name.utf8)
        let sizes: [Data] = [u32(0), u32(body.count), u32(body.count), u16(nameBytes.count)]
        // Local header: signature, version, flags (UTF-8), method 0, time, date, CRC, sizes, name length, extra length.
        out += join([u32(0x0403_4b50), u16(10), u16(0x0800), u16(0), u16(0), u16(0)] + sizes + [u16(0), nameBytes, body])
        // Central entry: adds version made by, comment length, disk, attributes and the local header's offset.
        directory += join([u32(0x0201_4b50), u16(20), u16(10), u16(0x0800), u16(0), u16(0), u16(0)] + sizes
            + [u16(0), u16(0), u16(0), u16(0), u32(0), u32(offset), nameBytes])
    }
    let directoryOffset = out.count
    out += directory
    out += join([u32(0x0605_4b50), u16(0), u16(0), u16(files.count), u16(files.count),
                 u32(directory.count), u32(directoryOffset), u16(comment.count), comment])
    return out
}

@Suite struct ZipPreviewTests {
    let files: [(String, Data)] = [
        ("docs/", Data()),
        ("docs/readme.txt", Data(repeating: 65, count: 1200)),
        ("photos/été.jpg", Data(repeating: 1, count: 300_000)),
    ]

    @Test func listsAnArchiveFromItsLastBytes() async throws {
        let server = try TestServer(.init(body: makeZip(files), contentType: "application/zip"))
        let base = try await server.start()
        defer { server.stop() }
        let entries = try await ZipPreview.entries(of: base.appendingPathComponent("a.zip"))
        #expect(entries.map(\.name) == ["docs/", "docs/readme.txt", "photos/été.jpg"])
        #expect(entries.map(\.size) == [0, 1200, 300_000])
        #expect(entries[0].isFolder && !entries[1].isFolder)
        // One request: the whole table of contents was in the archive's tail.
        #expect(server.requests.map(\.range) == ["bytes=-65557"])
    }

    @Test func fetchesTheTableOfContentsSeparatelyWhenALongCommentHidesIt() async throws {
        let zip = makeZip(files, comment: Data(repeating: 32, count: 65_535))
        let server = try TestServer(.init(body: zip))
        let base = try await server.start()
        defer { server.stop() }
        let entries = try await ZipPreview.entries(of: base.appendingPathComponent("a.zip"))
        #expect(entries.count == 3)
        #expect(server.requests.count == 2)
    }

    @Test func refusesServersWithoutRangesAndFilesThatAreNotZips() async throws {
        let plain = try TestServer(.init(body: makeZip(files), supportsRanges: false))
        let url = try await plain.start()
        defer { plain.stop() }
        await #expect(throws: ZipPreview.Failure.noRanges) { try await ZipPreview.entries(of: url.appendingPathComponent("a.zip")) }

        let other = try TestServer(.init(body: Data(repeating: 7, count: 5000)))
        let otherURL = try await other.start()
        defer { other.stop() }
        await #expect(throws: ZipPreview.Failure.notZip) { try await ZipPreview.entries(of: otherURL.appendingPathComponent("a.zip")) }
    }

    @Test func readsARealZipMadeByTheSystemTool() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("zp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("in/sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(repeating: 9, count: 4096).write(to: folder.appendingPathComponent("in/sub/a.bin"))
        try Data("hello".utf8).write(to: folder.appendingPathComponent("in/b.txt"))
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = folder
        zip.arguments = ["-qr", "out.zip", "in"]
        try zip.run()
        zip.waitUntilExit()
        let server = try TestServer(.init(body: try Data(contentsOf: folder.appendingPathComponent("out.zip"))))
        let base = try await server.start()
        defer { server.stop() }
        let entries = try await ZipPreview.entries(of: base.appendingPathComponent("out.zip"))
        #expect(Set(entries.map(\.name)) == ["in/", "in/sub/", "in/sub/a.bin", "in/b.txt"])
        #expect(entries.first { $0.name == "in/sub/a.bin" }?.size == 4096)
    }
}
