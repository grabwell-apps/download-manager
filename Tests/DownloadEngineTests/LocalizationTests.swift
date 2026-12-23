import Foundation
import Testing

/// The plural rules in Localization/*.lproj/Localizable.stringsdict, read by Foundation the way the app reads them.
struct LocalizationTests {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Localization")

    /// A throwaway bundle holding one language's files, so Foundation applies that language's rules.
    static func bundle(_ lang: String) throws -> (Bundle, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("l10n-" + UUID().uuidString + ".bundle")
        let lproj = root.appendingPathComponent("\(lang).lproj")
        try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
        for name in ["Localizable.strings", "Localizable.stringsdict"] {
            let file = folder.appendingPathComponent("\(lang).lproj/\(name)")
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.copyItem(at: file, to: lproj.appendingPathComponent(name))
            }
        }
        return (try #require(Bundle(url: root)), root)
    }

    static func format(_ bundle: Bundle, _ key: String, _ args: CVarArg...) -> String {
        let format = bundle.localizedString(forKey: key, value: key, table: nil)
        return String(format: format, locale: Locale(identifier: "en"), arguments: args)
    }

    @Test func englishPluralsPickTheRightNumber() throws {
        let (bundle, root) = try Self.bundle("en")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(Self.format(bundle, "%lld files", 1) == "1 file")
        #expect(Self.format(bundle, "%lld files", 3) == "3 files")
        #expect(Self.format(bundle, "%lld of %lld files", 3, 1) == "3 of 1 file")
        #expect(Self.format(bundle, "%lld of %lld files", 1, 4) == "1 of 4 files")
        #expect(Self.format(bundle, "%@: %lld of %lld videos", "Mix", 2, 1) == "Mix: 2 of 1 video")
        #expect(Self.format(bundle, "Remove the playlist “%@” (%lld videos) from the list?", "Mix", 1)
                == "Remove the playlist “Mix” (1 video) from the list?")
        #expect(Self.format(bundle, "%lld downloads aren't finished. What they downloaded so far is deleted.", 1)
                == "One download isn't finished. What they downloaded so far is deleted.")
        #expect(Self.format(bundle, "%lld links · level %lld", 1, 3) == "1 link · level 3")
    }

    @Test func everyLanguageHasEveryPlural() throws {
        let english = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: Self.folder.appendingPathComponent("en.lproj/Localizable.stringsdict")), format: nil) as? [String: Any]
        let keys = Set(try #require(english).keys)
        let languages = try FileManager.default.contentsOfDirectory(atPath: Self.folder.path)
            .filter { $0.hasSuffix(".lproj") && $0 != "en.lproj" }
        for lang in languages {
            let file = Self.folder.appendingPathComponent("\(lang)/Localizable.stringsdict")
            let rules = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any]
            #expect(Set(rules?.keys.map { $0 } ?? []) == keys, "\(lang)")
            // Each language's own rules give a result with the number in it for a large count.
            let (bundle, root) = try Self.bundle(String(lang.dropLast(6)))
            defer { try? FileManager.default.removeItem(at: root) }
            let text = Self.format(bundle, "%lld files", 25)
            #expect(text.contains("25") && text != "25 files" || lang.hasPrefix("en"), "\(lang): \(text)")
        }
    }
}
