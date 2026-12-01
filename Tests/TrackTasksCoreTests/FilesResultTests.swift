import Foundation
import Testing
@testable import TrackTasksCore

@Suite("FilesResult")
struct FilesResultTests {
    private func change(_ path: String, _ kind: FilesChange.Kind, folder: Bool = false) -> FilesChange {
        FilesChange(path: path, kind: kind, isFolder: folder, restorable: true, after: "")
    }

    private func result(_ items: [FilesChange], backup: String? = "k/run-1") -> FilesResult {
        FilesResult(backup: backup, changes: FilesChanges(all: items))
    }

    @Test func changedSourceIsSeparateFromNewResults() {
        let r = result([change("Отчёт.docx", .changed), change("Результаты/свод.xlsx", .new), change("Результаты", .new, folder: true),
                        change("x/y.txt", .new), change("Результаты/старый.txt", .changed), change("b.txt", .deleted)])
        #expect(r.groups.map(\.group) == [.source, .newResult, .newOther, .changedResult, .deleted])
        #expect(r.groups[0].items.map(\.path) == ["Отчёт.docx"] && r.groups[1].items.count == 2)
        // In words, not only in colour.
        #expect(FilesResult.Group.source.badge != FilesResult.Group.newResult.badge)
        #expect(FilesResult.Group.source.title.contains("исходные"))
        #expect(!FilesResult.inResults("Результатыx/a") && FilesResult.inResults("Результаты/a"))
    }

    @Test func summaryCountsEachKind() {
        let r = result([change("a", .changed), change("Результаты/b", .new), change("c", .deleted), change("Результаты/d", .changed)])
        #expect(r.summary == "Файлы: изменено исходных: 1, изменено: 1, новых: 1, удалено: 1")
        #expect(result([]).summary == "Файлы: без изменений")
    }

    @Test func longListIsCutButTheCountIsKept() throws {
        let r = result((0..<(FilesResult.kept + 25)).map { change(String(format: "f%04d", $0), .new) })
        #expect(r.changes.all.count == FilesResult.kept && r.omitted == 25 && r.summary.contains("ещё 25"))
        let back = try JSONDecoder().decode(FilesResult.self, from: JSONEncoder().encode(r))
        #expect(back == r)
        // Saved without the field.
        let old = try JSONDecoder().decode(FilesResult.self, from: Data(#"{"changes":{"all":[],"unverified":[]}}"#.utf8))
        #expect(old.omitted == nil && old.backup == nil)
    }

    @Test func restoreBlockNamesTheReason() {
        let r = result([change("a", .changed)])
        #expect(r.restoreBlock(copyExists: true) == nil)
        #expect(r.restoreBlock(copyExists: false)?.contains("Копия уже убрана") == true)
        #expect(result([change("a", .changed)], backup: nil).restoreBlock(copyExists: true)?.contains("без копии") == true)
    }

    @Test func openingStaysInsideTheFolder() throws {
        let fm = FileManager.default
        let d = fm.temporaryDirectory.appendingPathComponent("tt-fres-" + UUID().uuidString)
        let outside = d.appendingPathComponent("outside"), folder = d.appendingPathComponent("p")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "x".write(to: folder.appendingPathComponent("sub/a.txt"), atomically: true, encoding: .utf8)
        try "s".write(to: outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("link.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        try fm.createSymbolicLink(at: folder.appendingPathComponent("dir"), withDestinationURL: outside)
        #expect(FilesResult.openable(folder: folder, path: "sub/a.txt")?.lastPathComponent == "a.txt")
        #expect(FilesResult.openable(folder: folder, path: "link.txt") == nil)
        #expect(FilesResult.openable(folder: folder, path: "dir/secret.txt") == nil)
        #expect(FilesResult.openable(folder: folder, path: "../outside/secret.txt") == nil)
        #expect(FilesResult.openable(folder: folder, path: "нет.txt") == nil)
        #expect(FilesResult.openable(folder: folder, path: "") == nil)
    }

    @Test func programsAreNotOpened() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-runs-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func make(_ name: String, _ mode: Int = 0o644) throws -> URL {
            let u = dir.appendingPathComponent(name)
            try Data("x".utf8).write(to: u)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: u.path)
            return u
        }
        #expect(try !FilesResult.runs(make("отчёт.docx")) && !FilesResult.runs(make("a.csv")) && !FilesResult.runs(dir))
        #expect(try FilesResult.runs(make("a.COMMAND")) && FilesResult.runs(make("a.webloc")) && FilesResult.runs(make("tool", 0o755)))
    }
}
