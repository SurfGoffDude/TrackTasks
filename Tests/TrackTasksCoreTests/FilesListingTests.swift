import Foundation
import Testing
@testable import TrackTasksCore

@Suite struct FilesListingTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("fl-\(UUID().uuidString)").path

    private func dir(_ name: String) throws -> String {
        let path = (base as NSString).appendingPathComponent(name)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
    private func file(_ name: String, _ text: String = "x") throws {
        let path = (base as NSString).appendingPathComponent(name)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }
    private func cleanUp() { try? FileManager.default.removeItem(atPath: base) }

    @Test func skipsHiddenAndPackagesAndLinks() throws {
        defer { cleanUp() }
        let root = try dir("root"), outside = try dir("outside")
        try file("outside/secret.txt")
        try file("root/a.txt"); try file("root/.hidden.txt"); try file("root/.git/config")
        try file("root/sub/b.txt"); try file("root/Some.app/Contents/Info.plist")
        try file("root/Deck.key/Index/x.iwa")
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: outside)
        try FileManager.default.createSymbolicLink(atPath: root + "/sub/file-link", withDestinationPath: outside + "/secret.txt")
        let l = FilesListings.walk(root)
        #expect(l.problem == nil && !l.truncated && l.unreadable.isEmpty && l.notice == nil)
        #expect(Set(l.items.map(\.rel)) == ["a.txt", "sub", "sub/b.txt", "Some.app", "Deck.key"])
        #expect(l.items.first { $0.rel == "Some.app" }?.isPackage == true)
        #expect(l.items.first { $0.rel == "Deck.key" }?.isPackage == true)
        #expect(l.items.first { $0.rel == "sub" }?.isPackage == false)
        #expect(l.items.first { $0.rel == "a.txt" }.map { !$0.isFolder && $0.size == 1 && $0.kind.contains("текст") || $0.kind.lowercased().contains("text") } == true)
    }

    @Test func limitIsVisibleAndLevelsGoFirst() throws {
        defer { cleanUp() }
        let root = try dir("root")
        for f in ["a", "b", "c"] { for i in 1...4 { try file("root/\(f)/\(i).txt") } }
        let l = FilesListings.walk(root, limit: 6)
        #expect(l.items.count == 6 && l.truncated)
        #expect(l.items.filter { $0.parent.isEmpty }.count == 3)
        #expect(l.notice?.contains("не всё") == true)
        #expect(FilesListings.walk(root, limit: 15).truncated == false)
        let deep = try dir("root2/1/2/3")
        try file("root2/1/2/3/f.txt")
        let d = FilesListings.walk((deep as NSString).deletingLastPathComponent.replacingOccurrences(of: "/1/2", with: ""), depth: 2)
        #expect(d.truncated && d.items.map(\.rel) == ["1", "1/2"])
    }

    @Test func unreadableSubfolderDoesNotStopTheRest() throws {
        defer { cleanUp() }
        let root = try dir("root"), closed = try dir("root/closed")
        try file("root/ok/a.txt"); try file("root/closed/x.txt")
        chmod(closed, 0)
        defer { chmod(closed, 0o755) }
        let l = FilesListings.walk(root)
        #expect(l.unreadable == ["closed"])
        #expect(l.items.map(\.rel).contains("ok/a.txt"))
        #expect(!l.items.map(\.rel).contains("closed/x.txt"))
        #expect(l.notice?.contains("closed") == true)
    }

    @Test func problemFolderGivesReason() {
        let l = FilesListings.walk(base + "/nope")
        #expect(l.problem == .missing && l.items.isEmpty)
    }

    @Test func iCloudPlaceholderIsMarkedAndNotRead() throws {
        defer { cleanUp() }
        let root = try dir("root")
        try file("root/.Report.pdf.icloud", "stub")
        let l = FilesListings.walk(root)
        #expect(l.items.count == 1)
        #expect(l.items[0].name == "Report.pdf" && l.items[0].inCloud)
    }

    private func item(_ rel: String, folder: Bool = false, size: Int64 = 0, date: Double = 0, kind: String = "Файл") -> FilesItem {
        FilesItem(path: "/p/" + rel, rel: rel, isFolder: folder, isPackage: false, size: size,
                  modified: Date(timeIntervalSince1970: date), kind: kind, inCloud: false)
    }

    @Test func sortsKeepFoldersFirst() {
        let items = [item("b.txt", size: 5, date: 30, kind: "Текст"), item("a.pdf", size: 50, date: 10, kind: "PDF"),
                     item("c2.txt", size: 1, date: 20, kind: "Текст"), item("c10.txt", size: 1, date: 20, kind: "Текст"),
                     item("zdir", folder: true)]
        func names(_ s: FilesSort, _ asc: Bool = true) -> [String] { FilesListings.sorted(items, by: s, ascending: asc).map(\.rel) }
        #expect(names(.name) == ["zdir", "a.pdf", "b.txt", "c2.txt", "c10.txt"])
        #expect(names(.name, false) == ["zdir", "c10.txt", "c2.txt", "b.txt", "a.pdf"])
        #expect(names(.size) == ["zdir", "c2.txt", "c10.txt", "b.txt", "a.pdf"])
        #expect(names(.date, false) == ["zdir", "b.txt", "c2.txt", "c10.txt", "a.pdf"])
        #expect(names(.kind) == ["zdir", "a.pdf", "b.txt", "c2.txt", "c10.txt"])
    }

    @Test func searchByNameAcrossFoldersAndFolderView() {
        let items = [item("Отчёт.docx"), item("docs", folder: true), item("docs/Report.PDF"), item("docs/notes.txt"), item("docs/deep", folder: true), item("docs/deep/report2.txt")]
        #expect(FilesListings.visible(items, in: "", query: "", sort: .name).map(\.rel) == ["docs", "Отчёт.docx"])
        #expect(FilesListings.visible(items, in: "docs", query: "  ", sort: .name).map(\.rel) == ["docs/deep", "docs/notes.txt", "docs/Report.PDF"])
        #expect(FilesListings.visible(items, in: "", query: "report", sort: .name).map(\.rel) == ["docs/Report.PDF", "docs/deep/report2.txt"])
        #expect(FilesListings.visible(items, in: "", query: "отчет", sort: .name).map(\.rel) == ["Отчёт.docx"])
        #expect(FilesListings.visible(items, in: "", query: "zzz", sort: .name).isEmpty)
    }
}
