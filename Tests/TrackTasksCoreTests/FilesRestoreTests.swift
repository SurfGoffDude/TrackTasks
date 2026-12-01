import Darwin
import Foundation
import Testing
@testable import TrackTasksCore

@Suite("FilesRestore")
struct FilesRestoreTests {
    /// a — changed, b — deleted, n — new.
    func changed() throws -> (FilesBox, String) {
        let b = try FilesBox()
        try b.put("a", "было")
        try b.put("b", "удалят")
        let run = try b.backup.create(folder: b.dir)
        try b.put("a", "Claude")
        try b.rm("b")
        try b.put("n", "новое")
        _ = try b.backup.finish(run)
        return (b, run.id)
    }

    func isConflict(_ o: FilesRestored.Outcome?) -> Bool { if case .conflict = o { true } else { false } }
    func isFailed(_ o: FilesRestored.Outcome?) -> Bool { if case .failed = o { true } else { false } }

    @Test func onlyOne() throws {
        let (b, id) = try changed()
        #expect(try b.backup.restore(id, paths: ["b"]).outcomes == ["b": .restored])
        #expect(b.read("b") == "удалят" && b.read("a") == "Claude" && b.read("n") == "новое")
        #expect(isFailed(try b.backup.restore(id, paths: ["zzz"]).outcomes["zzz"]))
    }

    @Test func lateEditsAreAsked() throws {
        let (b, id) = try changed()
        try b.put("a", "человек")
        try b.put("b", "человек заново")
        try b.put("n", "человек дописал")
        var r = try b.backup.restore(id)
        #expect(Set(r.conflicts.keys) == ["a", "b", "n"])
        #expect(r.rescue == nil)
        #expect(b.read("a") == "человек" && b.read("b") == "человек заново" && b.read("n") == "человек дописал")

        // Edited once more between the question and the answer.
        try b.put("a", "человек ещё раз")
        r = try b.backup.restore(id, confirmed: r.conflicts)
        #expect(Set(r.conflicts.keys) == ["a"])
        #expect(b.read("a") == "человек ещё раз" && b.read("b") == "удалят" && !b.exists("n"))
        #expect(b.read("n", in: b.trash) == "человек дописал")
        let saved = try #require(r.rescue)
        #expect(b.read("\(saved)/files/b", in: b.backup.store) == "человек заново")
        #expect(b.read("\(saved)/files/n", in: b.backup.store) == "человек дописал")

        r = try b.backup.restore(id, confirmed: r.conflicts)
        #expect(b.read("a") == "было")
        let again = try #require(r.rescue)
        #expect(b.read("\(again)/files/a", in: b.backup.store) == "человек ещё раз")
        // The rescue copy can be restored too, after a question.
        let back = try b.backup.restore(again)
        #expect(Array(back.conflicts.keys) == ["a"])
        _ = try b.backup.restore(again, confirmed: back.conflicts)
        #expect(b.read("a") == "человек ещё раз" && b.exists("b"))
    }

    @Test func unfinishedRunAsksAboutEverything() throws {
        let b = try FilesBox()
        try b.put("a", "было")
        try b.put("b", "удалят")
        let run = try b.backup.create(folder: b.dir)
        try b.put("a", "стало")
        try b.rm("b")
        try b.put("n", "новое")
        // The app crashed: the lock is gone, nothing recorded.
        run.release()
        let r = try b.backup.restore(run.id)
        #expect(Set(r.conflicts.keys) == ["a", "b", "n"])
        #expect(b.read("a") == "стало" && !b.exists("b") && b.exists("n"))
        let done = try b.backup.restore(run.id, confirmed: r.conflicts)
        #expect(done.outcomes.values.allSatisfy { $0 == .restored }, "\(done)")
        #expect(b.read("a") == "было" && b.read("b") == "удалят" && !b.exists("n"))
    }

    @Test func parentBecameLink() throws {
        let b = try FilesBox()
        try b.put("sub/a", "было")
        try b.put("sub/d", "удалят")
        let run = try b.backup.create(folder: b.dir)
        try b.put("sub/a", "стало")
        try b.rm("sub/d")
        _ = try b.backup.finish(run)
        try b.rm("sub")
        try b.put("a", "чужое", in: b.outside)
        try b.link("sub", "../outside")
        let r = try b.backup.restore(run.id)
        #expect(isFailed(r.outcomes["sub/a"]) && isFailed(r.outcomes["sub/d"]), "\(r)")
        #expect(b.read("a", in: b.outside) == "чужое")
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.outside.path) == ["a"])
    }

    @Test func newLinkGoesAsLink() throws {
        let b = try FilesBox()
        try b.put("x", "чужое", in: b.outside)
        let run = try b.backup.create(folder: b.dir)
        try b.link("new", "../outside")
        #expect(try b.backup.finish(run).new.map(\.path) == ["new"])
        #expect(try b.backup.restore(run.id).outcomes == ["new": .restored])
        #expect(!b.exists("new") && b.read("x", in: b.outside) == "чужое")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: b.trash.appendingPathComponent("new").path) == "../outside")
    }

    @Test func folderItselfBecameLink() throws {
        let (b, id) = try changed()
        try FileManager.default.moveItem(at: b.dir, to: b.root.appendingPathComponent("moved"))
        try FileManager.default.createSymbolicLink(at: b.dir, withDestinationURL: b.outside)
        #expect(throws: FilesBackup.Refusal.self) { try b.backup.restore(id) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.outside.path) == [])
    }

    @Test func kindsSwapped() throws {
        let b = try FilesBox()
        try b.put("file", "файл")
        try b.put("dir/x", "внутри")
        try b.link("link", "file")
        let run = try b.backup.create(folder: b.dir)
        try b.rm("file")
        try b.put("file/y", "новое")
        try b.rm("dir")
        try b.put("dir", "теперь файл")
        try b.rm("link")
        try b.link("link", "dir")
        let c = try b.backup.finish(run)
        #expect(c.changed.map(\.path) == ["dir", "file", "link"])
        let r = try b.backup.restore(run.id)
        #expect(r.outcomes.values.allSatisfy { $0 == .restored }, "\(r)")
        #expect(b.read("file") == "файл" && b.read("dir/x") == "внутри" && b.target("link") == "file")
    }

    @Test func caseRename() throws {
        let b = try FilesBox()
        try b.put("A.txt", "текст")
        let run = try b.backup.create(folder: b.dir)
        rename(b.url("A.txt").path, b.url("a.txt").path)
        _ = try b.backup.finish(run)
        let r = try b.backup.restore(run.id)
        #expect(r.outcomes["A.txt"] == .restored, "\(r)")
        #expect(b.read("A.txt") == "текст")
    }

    @Test func newFolderWithForeignFileStays() throws {
        let b = try FilesBox()
        let run = try b.backup.create(folder: b.dir)
        try b.put("out/n", "новое")
        _ = try b.backup.finish(run)
        try b.put("out/mine", "моё")
        let r = try b.backup.restore(run.id)
        #expect(isFailed(r.outcomes["out"]) && r.outcomes["out/n"] == .restored)
        #expect(b.read("out/mine") == "моё" && !b.exists("out/n"))
    }

    @Test func noTrashNoRemoval() throws {
        let (b, id) = try changed()
        b.backup.env.trash = { _ in throw CocoaError(.featureUnsupported) }
        let r = try b.backup.restore(id)
        #expect(isFailed(r.outcomes["n"]) && r.outcomes["a"] == .restored && r.outcomes["b"] == .restored)
        #expect(b.read("n") == "новое" && b.read("a") == "было")
    }

    @Test func notRescuedNotTouched() throws {
        let (b, id) = try changed()
        b.backup.env.clone = { _, _, _ in ENOSPC }
        let r = try b.backup.restore(id)
        #expect(isFailed(r.outcomes["a"]) && isFailed(r.outcomes["b"]), "\(r)")
        #expect(b.read("a") == "Claude" && !b.exists("b"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.dir.path) == ["a"])
    }

    @Test(arguments: [true, false]) func editInTheLastMoment(_ swap: Bool) throws {
        let (b, id) = try changed()
        let u = b.url("a"), real = b.backup.env.rename
        let once = Once()
        b.backup.env.rename = { d, f, t, flags in
            if !swap, flags == UInt32(RENAME_SWAP) { return ENOTSUP }
            if once.first() { try? Data("в последний момент".utf8).write(to: u) }
            return real(d, f, t, flags)
        }
        let r = try b.backup.restore(id, paths: ["a"])
        #expect(isConflict(r.outcomes["a"]), "\(r)")
        #expect(b.read("a") == "в последний момент")
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.dir.path).sorted() == ["a", "n"])
    }

    @Test func withoutSwap() throws {
        let (b, id) = try changed()
        let real = b.backup.env.rename
        b.backup.env.rename = { d, f, t, flags in flags == UInt32(RENAME_SWAP) ? ENOTSUP : real(d, f, t, flags) }
        #expect(try b.backup.restore(id, paths: ["a"]).outcomes == ["a": .restored])
        #expect(b.read("a") == "было")
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.dir.path).sorted() == ["a", "n"])
    }

    /// exFAT: neither an exchange nor an exclusive rename.
    @Test func plainRenameOnly() throws {
        let (b, id) = try changed()
        let real = b.backup.env.rename
        b.backup.env.rename = { d, f, t, flags in flags != 0 ? ENOTSUP : real(d, f, t, flags) }
        #expect(try b.backup.restore(id).outcomes == ["a": .restored, "b": .restored, "n": .restored])
        #expect(b.read("a") == "было" && b.read("b") == "удалят")
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.dir.path).sorted() == ["a", "b"])
        // Someone takes the name first.
        try b.rm("b")
        let u = b.url("b")
        b.backup.env.rename = { d, f, t, flags in
            if flags != 0 { try? Data("человек".utf8).write(to: u) }
            return flags != 0 ? ENOTSUP : real(d, f, t, flags)
        }
        #expect(isConflict(try b.backup.restore(id, paths: ["b"]).outcomes["b"]))
        #expect(b.read("b") == "человек")
    }

    @Test func runningRefuses() throws {
        let (b, id) = try changed()
        for u in [b.dir, b.url("inner"), b.root] {
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            let run = try b.backup.create(folder: u)
            #expect(throws: FilesBackup.Refusal.running) { try b.backup.restore(id) }
            run.release()
        }
        #expect(b.read("a") == "Claude")
        let other = try b.backup.create(folder: b.outside)
        #expect(try b.backup.restore(id, paths: ["a"]).outcomes == ["a": .restored])
        other.release()
    }

    @Test func evilManifest() throws {
        let (b, id) = try changed()
        try b.put("victim", "цело", in: b.root)
        let u = b.backup.store.appendingPathComponent(id + "/manifest.json")
        let s = try String(contentsOf: u, encoding: .utf8)
        try Data(s.replacingOccurrences(of: "\"path\":\"n\"", with: "\"path\":\"../victim\"").utf8).write(to: u)
        #expect(isFailed(try b.backup.restore(id).outcomes["../victim"]))
        #expect(b.read("victim", in: b.root) == "цело")
        #expect(throws: FilesBackup.Refusal.missing) { try b.backup.restore("../../x") }
    }

    @Test func locksComeBack() throws {
        let b = try FilesBox()
        try b.put("a", "было")
        lchflags(b.url("a").path, UInt32(UF_IMMUTABLE))
        let run = try b.backup.create(folder: b.dir)
        lchflags(b.url("a").path, 0)
        try b.rm("a")
        _ = try b.backup.finish(run)
        _ = try b.backup.restore(run.id)
        var st = stat()
        lstat(b.url("a").path, &st)
        #expect(st.st_flags & UInt32(UF_IMMUTABLE) != 0 && b.read("a") == "было")
    }
}

final class Once: @unchecked Sendable {
    private var used = false
    func first() -> Bool { defer { used = true }; return !used }
}
