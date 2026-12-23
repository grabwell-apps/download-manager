import Foundation
import Testing
@testable import DownloadEngine

@MainActor
struct CategoryTests {
    @Test func sitesWinOverFileTypes() {
        var lectures = Category.new(name: "Lectures")
        lectures.sites = ["courses.example.edu", "*.media.example.org/talks/*"]
        let all = [lectures] + Category.defaults
        func cat(_ s: String) -> String? {
            let url = URL(string: s)!
            return Category.match(fileName: url.lastPathComponent, url: url, in: all)?.name
        }
        #expect(cat("https://courses.example.edu/week1/intro.mp4") == "Lectures")
        #expect(cat("https://cdn.courses.example.edu/notes.pdf") == "Lectures", "subdomains too")
        #expect(cat("https://eu.media.example.org/talks/a.mp3") == "Lectures")
        #expect(cat("https://eu.media.example.org/music/a.mp3") == "Music")
        #expect(cat("https://notcourses.example.edu/x.zip") == "Archives", "not a subdomain")
        #expect(Category.match(fileName: "x.zip", in: all)?.name == "Archives", "no address: by type only")
    }

    @Test func addRemoveAndRestore() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("category-tests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let center = DownloadCenter(stateURL: nil, defaultFolder: folder)
        let id = center.addCategory(named: "Books")
        #expect(center.addCategory(named: "books") != id)
        #expect(center.categories.map(\.name).suffix(2) == ["Books", "books 2"])
        let i = try #require(center.categories.firstIndex { $0.id == id })
        center.categories[i].extensions = ["epub", "pdf"]
        center.categories.insert(center.categories.remove(at: i), at: 0)   // ahead of Documents for .pdf

        let pdf = center.add(url: URL(string: "http://127.0.0.1:9/a.pdf")!, start: false)
        let zip = center.add(url: URL(string: "http://127.0.0.1:9/a.zip")!, start: false)
        #expect(center.item(pdf)?.categoryID == id)
        center.removeCategory(id)
        #expect(center.item(pdf)?.categoryID == "documents", "sorted again by what's left")
        #expect(center.item(zip)?.categoryID == "archives")

        center.removeCategory("archives")
        #expect(center.item(zip)?.categoryID == nil)
        center.restoreDefaultCategories()
        #expect(center.categories == Category.defaults)
        #expect(center.item(zip)?.categoryID == "archives")
    }
}

@Suite struct BatchRenameTests {
    @Test func numbersArePaddedAndExtensionsKept() {
        #expect(BatchRename.name("Holiday *", number: 3, count: 12, original: "IMG_9.JPG") == "Holiday 03.JPG")
        #expect(BatchRename.name("part", number: 1, count: 2, original: "a.zip") == "part 1.zip")
        #expect(BatchRename.name("*.txt", number: 7, count: 9, original: "x.html") == "7.txt")
        #expect(BatchRename.name("  ", number: 1, count: 1, original: "keep.pdf") == "keep.pdf")
        #expect(BatchRename.name("a/b *", number: 1, count: 1, original: "f.mp3").hasSuffix(".mp3"))
    }
}
