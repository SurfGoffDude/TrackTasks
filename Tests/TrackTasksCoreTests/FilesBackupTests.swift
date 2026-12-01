import Darwin
import Foundation
import Testing
@testable import TrackTasksCore

/// A temporary user folder, storage and Trash.
final class FilesBox: @unchecked Sendable {
    let root: URL, dir: URL, outside: URL, trash: URL
    var backup: FilesBackup

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("files-\(UUID().uuidString)")
        dir = root.appendingPathComponent("user")
        outside = root.appendingPathComponent("outside")
        trash = root.appendingPathComponent("trash")
        for u in [dir, outside, trash] { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
        backup = FilesBackup(store: root.appendingPathComponent("store"))
        backup.env.freeSpace = { _ in 1 << 40 }
        let t = trash
        backup.env.trash = { try FileManager.default.moveItem(at: $0, to: t.appendingPathComponent($0.lastPathComponent)) }
    }
    deinit {
        Self.unlock(root)
        try? FileManager.default.removeItem(at: root)
    }
    static func unlock(_ u: URL) {
        for case let f as URL in FileManager.default.enumerator(at: u, includingPropertiesForKeys: nil)! {
            lchflags(f.path, 0)
            _ = fchmodat(AT_FDCWD, f.path, 0o700, AT_SYMLINK_NOFOLLOW)
        }
    }

    func url(_ p: String) -> URL { dir.appendingPathComponent(p) }
    func put(_ p: String, _ s: String, in base: URL? = nil) throws {
        let u = (base ?? dir).appendingPathComponent(p)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        // In place: the inode and the modes stay.
        if FileManager.default.fileExists(atPath: u.path) {
            let h = try FileHandle(forWritingTo: u)
            try h.truncate(atOffset: 0)
            try h.write(contentsOf: Data(s.utf8))
            try h.close()
        } else {
            try Data(s.utf8).write(to: u)
        }
    }
    func read(_ p: String, in base: URL? = nil) -> String? { try? String(contentsOf: (base ?? dir).appendingPathComponent(p), encoding: .utf8) }
    func rm(_ p: String) throws { try FileManager.default.removeItem(at: url(p)) }
    func link(_ p: String, _ target: String) throws { try FileManager.default.createSymbolicLink(atPath: url(p).path, withDestinationPath: target) }
    func target(_ p: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: url(p).path) }
    func exists(_ p: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url(p).path)) != nil }

    /// Everything in the folder with times, without reading contents of unreadable items.
    func snapshot() throws -> [String: String] {
        var out: [String: String] = [:]
        for case let p as String in FileManager.default.enumerator(atPath: dir.path)! {
            var st = stat()
            lstat(url(p).path, &st)
            out[p] = "\(st.st_mode) \(st.st_size) \(st.st_ino) \(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec) \(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec) \(st.st_flags) \(read(p) ?? "")"
        }
        return out
    }
    /// Copies and leftovers of all folders.
    func stored() -> [String] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: backup.store.path)) ?? []).flatMap { k in
            ((try? fm.contentsOfDirectory(atPath: backup.store.appendingPathComponent(k).path)) ?? [])
        }.sorted()
    }
    /// Refuses and leaves no trace.
    func refuses(_ r: FilesBackup.Refusal, _ loc: SourceLocation = #_sourceLocation) throws {
        let before = try snapshot()
        #expect(throws: r, sourceLocation: loc) { try backup.create(folder: dir) }
        #expect(try snapshot() == before, sourceLocation: loc)
        #expect(stored() == [], sourceLocation: loc)
    }
}

@Suite("FilesBackup")
struct FilesBackupTests {
    @Test func findsAndRestores() throws {
        let b = try FilesBox()
        try b.put("a.txt", "было")
        try b.put("same.txt", "то же")
        try b.put("дом/b.txt", "удалят")
        try b.put(".hidden", "x")
        try FileManager.default.createDirectory(at: b.url("empty"), withIntermediateDirectories: true)
        let run = try b.backup.create(folder: b.dir)
        try b.put("a.txt", "СТАЛ")
        try b.rm("дом")
        try b.rm("empty")
        try b.put("Результаты/new.txt", "новое")
        let c = try b.backup.finish(run)
        #expect(c.changed.map(\.path) == ["a.txt"])
        #expect(Set(c.deleted.map(\.path)) == ["empty", "дом", "дом/b.txt"])
        #expect(c.new.map(\.path) == ["Результаты", "Результаты/new.txt"])
        #expect(c.unverified == [])

        let r = try b.backup.restore(run.id)
        #expect(r.outcomes.values.allSatisfy { $0 == .restored }, "\(r)")
        #expect(b.read("a.txt") == "было")
        #expect(b.read("дом/b.txt") == "удалят")
        #expect(b.exists("empty"))
        #expect(!b.exists("Результаты"))
        #expect(b.read("Результаты/new.txt", in: b.trash) == "новое")
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.dir.path).sorted() == [".hidden", "a.txt", "empty", "same.txt", "дом"])
        // What has been replaced is kept.
        let rescue = try #require(r.rescue)
        #expect(b.read("\(rescue)/files/a.txt", in: b.backup.store) == "СТАЛ")
        // Again: nothing to do.
        #expect(try b.backup.restore(run.id).outcomes.values.allSatisfy { $0 == .same })
    }

    @Test func noFalseChanges() throws {
        let b = try FilesBox()
        try b.put("a", "1")
        let run = try b.backup.create(folder: b.dir)
        // Finder and Quick Look do that; also a rewrite with the same bytes.
        setxattr(b.url("a").path, "test", "1", 1, 0, 0)
        chmod(b.url("a").path, 0o600)
        try b.put("a", "1")
        #expect(try b.backup.finish(run).isEmpty)
    }

    @Test func copyingVolume() throws {
        let b = try FilesBox()
        b.backup.env.clone = { _, _, _ in EXDEV }
        b.backup.env.canClone = { _, _ in false }
        try b.put("a", "было")
        let run = try b.backup.create(folder: b.dir)
        // The same size and restored time: found by bytes.
        var st = stat()
        lstat(b.url("a").path, &st)
        try b.put("a", "стал")
        utimensat(AT_FDCWD, b.url("a").path, [st.st_atimespec, st.st_mtimespec], 0)
        #expect(try b.backup.finish(run).changed.map(\.path) == ["a"])
        #expect(try b.backup.restore(run.id).outcomes == ["a": .restored])
        #expect(b.read("a") == "было")
    }

    @Test func linksAreNotFollowed() throws {
        let b = try FilesBox()
        try b.put("secret", "снаружи", in: b.outside)
        chmod(b.outside.appendingPathComponent("secret").path, 0o000)
        try b.link("f", "../outside/secret")
        try b.link("d", "../outside")
        let run = try b.backup.create(folder: b.dir)
        #expect(Set(b.stored()) == [run.id.split(separator: "/").last.map(String.init)!])
        let m = b.backup.store.appendingPathComponent(run.id).appendingPathComponent("files")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: m.appendingPathComponent("f").path) == "../outside/secret")
        #expect(try FileManager.default.contentsOfDirectory(atPath: m.path).sorted() == ["d", "f"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: m.appendingPathComponent("d").path) == "../outside")
        try b.rm("f")
        try b.put("f", "файл вместо ссылки")
        #expect(try b.backup.finish(run).changed.map(\.path) == ["f"])
        _ = try b.backup.restore(run.id)
        #expect(b.target("f") == "../outside/secret")
        chmod(b.outside.appendingPathComponent("secret").path, 0o600)
        #expect(b.read("secret", in: b.outside) == "снаружи")
    }

    @Test func refusesUnreadable() throws {
        let b = try FilesBox()
        try b.put("a", "1")
        try b.put("sub/x", "2")
        chmod(b.url("sub/x").path, 0)
        try b.refuses(.unreadable("sub/x"))
        chmod(b.url("sub/x").path, 0o600)
        chmod(b.url("sub").path, 0)
        try b.refuses(.unreadable("sub"))
        #expect(FilesBackup.Refusal.unreadable("sub").canRunWithoutBackup)
    }

    @Test func refusesOverLimits() throws {
        let b = try FilesBox()
        try b.put("a", "12345")
        try b.put("b", "12345")
        b.backup.limits.items = 1
        try b.refuses(.tooMany(1))
        b.backup.limits.items = 2
        b.backup.limits.copied = 9
        b.backup.env.canClone = { _, _ in false }
        try b.refuses(.tooBig(9))
        // Another volume mounted inside the folder.
        b.backup.env.canClone = { _, _ in true }
        b.backup.env.clone = { _, _, _ in ENOTSUP }
        try b.refuses(.tooBig(9))
        b.backup.limits.copied = 10
        b.backup.env.freeSpace = { _ in 5 }
        try b.refuses(.noSpace)
        b.backup.env.canClone = { _, _ in false }
        try b.refuses(.noSpace)
    }

    @Test func refusesHalfway() throws {
        let b = try FilesBox()
        for n in ["a", "b", "c"] { try b.put(n, n) }
        let clone = b.backup.env.clone
        b.backup.env.clone = { f, d, n in n == "c" ? ENOSPC : clone(f, d, n) }
        try b.refuses(.noSpace)
        b.backup.env.clone = { f, d, n in n == "c" ? EIO : clone(f, d, n) }
        try b.refuses(.unreadable("c"))
        b.backup.env.clone = { f, d, n in n == "c" ? EROFS : clone(f, d, n) }
        try b.refuses(.storage(FilesTree.text(EROFS)))
        b.backup.env.clone = { f, d, n in EXDEV }
        b.backup.env.copy = { _, _ in ENOSPC }
        try b.refuses(.noSpace)
    }

    @Test func refusesFileThatKeepsChanging() throws {
        let b = try FilesBox()
        try b.put("a", "1")
        let u = b.url("a"), clone = b.backup.env.clone
        b.backup.env.clone = { f, d, n in
            let r = clone(f, d, n)
            if let h = try? FileHandle(forWritingTo: u) { _ = try? h.seekToEnd(); try? h.write(contentsOf: Data("x".utf8)); try? h.close() }
            return r
        }
        #expect(throws: FilesBackup.Refusal.changing("a")) { try b.backup.create(folder: b.dir) }
        #expect(b.stored() == [])
    }

    @Test func refusesCancelledAndOwnStorage() throws {
        let b = try FilesBox()
        try b.put("a", "1")
        #expect(throws: FilesBackup.Refusal.cancelled) { try b.backup.create(folder: b.dir) { true } }
        #expect(b.stored() == [])
        #expect(throws: FilesBackup.Refusal.folder("это хранилище копий")) { try b.backup.create(folder: b.backup.store) }
        #expect(throws: FilesBackup.Refusal.self) { try b.backup.create(folder: b.url("no")) }
        // The folder around the storage: the storage is left out.
        let run = try b.backup.create(folder: b.root)
        let files = b.backup.store.appendingPathComponent(run.id + "/files")
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.path).sorted() == ["outside", "trash", "user"])
        #expect(try b.backup.finish(run).isEmpty)
    }

    @Test func notDownloadedIsSkipped() throws {
        let b = try FilesBox()
        try b.put("a", "1")
        try b.put("cloud.txt", "облако")
        try b.put("far/x", "внутри")
        // Opening either would fail the copy.
        chmod(b.url("cloud.txt").path, 0)
        chmod(b.url("far").path, 0)
        b.backup.env.notDownloaded = { _, p in p == "cloud.txt" || p == "far" }
        mkfifo(b.url("pipe").path, 0o600)
        let run = try b.backup.create(folder: b.dir)
        #expect(Set(run.skipped.map(\.path)) == ["cloud.txt", "far", "pipe"])
        #expect(run.skipped.first { $0.path == "pipe" }?.reason == .special)
        // Downloaded meanwhile: its contents are not new.
        chmod(b.url("cloud.txt").path, 0o600)
        chmod(b.url("far").path, 0o700)
        b.backup.env.notDownloaded = { _, p in p == "a" }
        let c = try b.backup.finish(run)
        #expect(c.isEmpty, "\(c)")
        #expect(c.unverified == ["far"])
    }

    @Test func skippedCantBeRestored() throws {
        let b = try FilesBox()
        try b.put("cloud", "облако")
        b.backup.env.notDownloaded = { _, p in p == "cloud" }
        let run = try b.backup.create(folder: b.dir)
        try b.rm("cloud")
        let c = try b.backup.finish(run)
        #expect(c.deleted.map(\.restorable) == [false])
        if case .failed = try b.backup.restore(run.id).outcomes["cloud"] {} else { Issue.record("not refused") }
    }

    @Test func unreadableLaterIsNotDeleted() throws {
        let b = try FilesBox()
        try b.put("sub/x", "1")
        let run = try b.backup.create(folder: b.dir)
        chmod(b.url("sub").path, 0)
        let c = try b.backup.finish(run)
        #expect(c.isEmpty && c.unverified == ["sub"])
    }

    @Test func cleansUp() throws {
        let b = try FilesBox()
        b.backup.limits.kept = 2
        try b.put("a", "1")
        // Locks of the user's files don't stop the clean-up.
        lchflags(b.url("a").path, UInt32(UF_IMMUTABLE))
        let held = try b.backup.create(folder: b.dir)
        var done: [String] = []
        for _ in 0..<4 {
            let r = try b.backup.create(folder: b.dir)
            _ = try b.backup.finish(r)
            done.append(r.id)
        }
        #expect(b.backup.exists(held.id))
        #expect(!b.backup.exists(done[0]) && b.backup.exists(done[3]))
        #expect(b.stored().count == 2, "\(b.stored())")
        #expect(throws: FilesBackup.Refusal.missing) { try b.backup.restore(done[0]) }
        _ = try b.backup.finish(held)
        // Left by a crash.
        let key = held.id.prefix(64)
        try FileManager.default.createDirectory(at: b.backup.store.appendingPathComponent("\(key)/.partial-run-x/files"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b.backup.store.appendingPathComponent("\(key)/foreign"), withIntermediateDirectories: true)
        _ = try b.backup.finish(try b.backup.create(folder: b.dir))
        #expect(!b.backup.exists(held.id))
        #expect(b.stored().contains("foreign") && b.stored().count == 3, "\(b.stored())")
    }

    @Test func twoRunsAtOnce() async throws {
        let b = try FilesBox()
        b.backup.limits.kept = 1
        try b.put("a", "1")
        let backup = b.backup, dir = b.dir
        let runs = try await withThrowingTaskGroup(of: FilesBackup.Backup.self) { g in
            for _ in 0..<4 { g.addTask { try backup.create(folder: dir) } }
            return try await g.reduce(into: []) { $0.append($1) }
        }
        #expect(Set(runs.map(\.id)).count == 4)
        #expect(runs.allSatisfy { backup.exists($0.id) })
        for r in runs { #expect(try backup.finish(r).isEmpty) }
    }
}
