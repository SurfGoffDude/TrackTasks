import Darwin
import Foundation

public struct FilesRestored: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case restored
        /// Already as it was before the run.
        case same
        /// Edited after the run and left alone. To restore anyway, pass the fingerprint in `confirmed`.
        case conflict(fingerprint: String)
        case failed(String)
    }
    public var outcomes: [String: Outcome] = [:]
    /// Copy of what was replaced.
    public var rescue: String?

    /// Path → fingerprint, ready to be passed as `confirmed`.
    public var conflicts: [String: String] {
        outcomes.compactMapValues { if case .conflict(let f) = $0 { f } else { nil } }
    }
}

extension FilesBackup {
    /// Puts items back; nil `paths` — everything that changed. A folder takes along what is inside it.
    /// New items go to the Trash. An error of one item doesn't stop the others.
    public func restore(_ id: String, paths: [String]? = nil, confirmed: [String: String] = [:]) throws -> FilesRestored {
        try FilesTree.withoutDownloads {
            guard let (key, _) = Self.split(id) else { throw Refusal.missing }
            let storage = try openStore()
            return try locked(storage.fd, LOCK_EX) {
                try withKey(storage, key) { keyDir in
                    try withBackup(storage, id) { dir in
                        let m = try Self.manifest(dir)
                        guard !isRunning(m.folder, storage) else { throw Refusal.running }
                        let root = try FilesTree.Root(real: m.folder)
                        let files = FilesTree.openDir(dir, "files")
                        guard files >= 0 else { throw Refusal.missing }
                        defer { close(files) }
                        let changes = try m.changes ?? compare(m, dir, root, storage)
                        var work = Restoring(backup: self, manifest: m, root: root, files: files, storage: storage,
                                             changes: changes, confirmed: confirmed)
                        work.run(paths, key, keyDir)
                        if work.out.rescue != nil { clean(keyDir) }
                        return work.out
                    }
                }
            }
        }
    }
}

private struct Restoring {
    typealias State = FilesTree.State
    typealias Outcome = FilesRestored.Outcome

    let backup: FilesBackup
    let manifest: FilesBackup.Manifest
    let root: FilesTree.Root
    let files: Int32
    let storage: FilesTree.Root
    let changes: FilesChanges
    let confirmed: [String: String]
    let before: [String: FilesEntry]
    let byPath: [String: FilesChange]
    var out = FilesRestored()
    /// Content saved in the rescue copy.
    var rescued: [String: String] = [:]

    init(backup: FilesBackup, manifest: FilesBackup.Manifest, root: FilesTree.Root, files: Int32, storage: FilesTree.Root,
         changes: FilesChanges, confirmed: [String: String]) {
        self.backup = backup; self.manifest = manifest; self.root = root; self.files = files; self.storage = storage
        self.changes = changes; self.confirmed = confirmed
        before = Dictionary(manifest.entries.map { ($0.path, $0) }) { a, _ in a }
        byPath = Dictionary(changes.all.map { ($0.path, $0) }) { a, _ in a }
    }

    func now(_ path: String) -> State { FilesTree.state(root.fd, path, backup.env) }

    /// State in the copy; nil — the copy is damaged.
    func original(_ path: String) -> State? {
        guard let e = before[path] else { return .absent }
        switch e.kind {
        case .dir: return .dir
        case .link: return .link(e.link ?? "")
        case .file:
            let s = FilesTree.state(files, path, FilesBackup.Env())
            if case .file = s { return s }
            return nil
        }
    }

    /// The run left it like this, or the person agreed to lose exactly this.
    func allowed(_ c: FilesChange, _ s: State) -> Bool {
        (manifest.changes != nil && c.after == s.text) || confirmed[c.path] == s.text
    }

    mutating func run(_ paths: [String]?, _ key: String, _ keyDir: Int32) {
        var wanted = Set<String>()
        for p in paths ?? changes.all.map(\.path) {
            guard byPath[p] != nil else {
                out.outcomes[p] = .failed("нет в списке изменений")
                continue
            }
            wanted.insert(p)
            for c in changes.all where c.path.hasPrefix(p + "/") { wanted.insert(c.path) }
        }
        var list: [FilesChange] = []
        for c in changes.all where wanted.contains(c.path) {
            if !FilesTree.isSafe(c.path) { out.outcomes[c.path] = .failed("недопустимый путь") }
            else if !c.restorable { out.outcomes[c.path] = .failed("вернуть нечем: файла нет в копии") }
            else { list.append(c) }
        }
        rescue(list, key, keyDir)

        // New items first: they may stand in the way.
        let new = list.filter { $0.kind == .new }
        var later: [FilesChange] = []
        for c in new where out.outcomes[c.path] == nil {
            if c.isFolder, case .dir = now(c.path) {
                if !trashFolder(c) { later.append(c) }
            } else {
                trash(c)
            }
        }
        for c in later.reversed() where !trashFolder(c) {
            out.outcomes[c.path] = .failed("в папке остались другие файлы")
        }
        // Folders before what is in them.
        for c in list where c.kind != .new && out.outcomes[c.path] == nil { put(c) }
    }

    // MARK: Rescue copy

    /// Saves what is about to be replaced. What couldn't be saved is not touched.
    private mutating func rescue(_ list: [FilesChange], _ key: String, _ keyDir: Int32) {
        var entries: [FilesEntry] = []
        var states: [String: State] = [:]
        for c in list {
            let s = now(c.path)
            switch s {
            case .file, .link: break
            default: continue
            }
            guard allowed(c, s), c.kind != .new || confirmed[c.path] == s.text, original(c.path) != s else { continue }
            let up = FilesTree.openDir(root.fd, FilesTree.parent(c.path))
            guard up >= 0 else { continue }
            defer { close(up) }
            var st = stat()
            guard fstatat(up, FilesTree.name(c.path), &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if case .link(let t) = s { entries.append(FilesEntry(c.path, .link, st, link: t)) }
            else { entries.append(FilesEntry(c.path, .file, st)) }
            states[c.path] = s
        }
        guard !entries.isEmpty else { return }
        do {
            let (b, failed) = try backup.build(.rescue, root, entries, [], storage, key, keyDir, tolerant: true, { false })
            b.release()
            out.rescue = b.id
            for (p, why) in failed { out.outcomes[p] = .failed("нынешняя версия не сохранена: \(why)") }
            try backup.withBackup(storage, b.id) { dir in
                for e in entries where failed[e.path] == nil {
                    let saved = FilesTree.state(dir, "files/" + e.path, FilesBackup.Env())
                    // Changed while being saved: `put` asks again.
                    rescued[e.path] = saved.text
                }
            }
        } catch {
            for e in entries { out.outcomes[e.path] = .failed("нынешняя версия не сохранена: \(error.localizedDescription)") }
        }
    }

    // MARK: Trash

    private mutating func trash(_ c: FilesChange) {
        let s = now(c.path)
        if s == .absent { out.outcomes[c.path] = .same; return }
        if case .blocked(let why) = s { out.outcomes[c.path] = .failed(why); return }
        guard allowed(c, s), s != .dir else { out.outcomes[c.path] = .conflict(fingerprint: s.text); return }
        // Edited after the run: there must be a copy besides the Trash.
        if confirmed[c.path] == s.text, rescued[c.path] != s.text {
            out.outcomes[c.path] = .conflict(fingerprint: s.text)
            return
        }
        out.outcomes[c.path] = toTrash(c.path).map(Outcome.failed) ?? .restored
    }

    /// Whole, so that a new package doesn't go in pieces. False: something else is inside.
    private mutating func trashFolder(_ c: FilesChange) -> Bool {
        // Inside a folder that went whole.
        guard case .dir = now(c.path) else {
            if out.outcomes[c.path] == nil { out.outcomes[c.path] = .same }
            return true
        }
        guard allowed(c, .dir) else { out.outcomes[c.path] = .conflict(fingerprint: State.dir.text); return true }
        guard let tree = try? FilesTree.read(root, at: c.path, backup.walk(storage, tolerant: true)),
              tree.skipped.isEmpty, tree.unreadable.isEmpty else { return false }
        for e in tree.entries where FilesTree.name(e.path) != ".DS_Store" || e.kind != .file {
            guard let d = byPath[e.path], d.kind == .new, d.restorable else { return false }
            let s = now(e.path)
            guard allowed(d, s), s == .dir || confirmed[e.path] != s.text || rescued[e.path] == s.text else { return false }
        }
        if let why = toTrash(c.path) {
            out.outcomes[c.path] = .failed(why)
        } else {
            out.outcomes[c.path] = .restored
            for d in changes.all where d.kind == .new && d.path.hasPrefix(c.path + "/") { out.outcomes[d.path] = .restored }
        }
        return true
    }

    /// nil or the reason.
    private func toTrash(_ path: String) -> String? {
        let up = FilesTree.openDir(root.fd, FilesTree.parent(path))
        guard up >= 0 else { return FilesTree.text(errno) }
        defer { close(up) }
        // The Trash takes a path: make sure it still leads to the same item.
        var a = stat(), b = stat()
        guard let dir = FilesTree.path(of: up) else { return FilesTree.text(errno) }
        let full = dir + "/" + FilesTree.name(path)
        guard fstatat(up, FilesTree.name(path), &a, AT_SYMLINK_NOFOLLOW) == 0, lstat(full, &b) == 0,
              a.st_dev == b.st_dev, a.st_ino == b.st_ino else { return "папка на пути изменилась" }
        do {
            try backup.env.trash(URL(fileURLWithPath: full, isDirectory: a.st_mode & S_IFMT == S_IFDIR))
            return nil
        } catch {
            return "не удалось убрать в Корзину: \(error.localizedDescription)"
        }
    }

    // MARK: Put back

    private mutating func put(_ c: FilesChange) {
        out.outcomes[c.path] = outcome(c)
    }

    private mutating func outcome(_ c: FilesChange) -> Outcome {
        guard let e = before[c.path], let old = original(c.path) else { return .failed("копия повреждена") }
        var s = now(c.path)
        if s == old { return .same }
        if case .blocked(let why) = s { return .failed(why) }
        guard allowed(c, s) else { return .conflict(fingerprint: s.text) }
        switch s {
        case .file, .link:
            guard rescued[c.path] == s.text else { return .conflict(fingerprint: s.text) }
        default: break
        }
        // A folder can't be exchanged in one step with checking: it goes to the Trash first.
        if s == .dir {
            guard let inside = try? FilesTree.read(root, at: c.path, backup.walk(storage, tolerant: true)) else {
                return .failed("папка не читается")
            }
            guard inside.entries.isEmpty || trashable(inside), inside.skipped.isEmpty, inside.unreadable.isEmpty else {
                return .failed("на этом месте папка с другими файлами")
            }
            if let why = toTrash(c.path) { return .failed(why) }
            for d in inside.entries { out.outcomes[d.path] = .restored }
            s = .absent
        } else if s != .absent, e.kind == .dir {
            if let why = toTrash(c.path) { return .failed(why) }
            s = .absent
        }

        let up = FilesTree.makeDir(root.fd, FilesTree.parent(c.path)) { mode(before[$0]) }
        guard up >= 0 else {
            return .failed(errno == ELOOP ? "папка на пути заменена ссылкой" : errno == ENOTDIR ? "на месте папки лежит файл" : FilesTree.text(errno))
        }
        defer { close(up) }
        let name = FilesTree.name(c.path)
        if e.kind == .dir {
            if mkdirat(up, name, mode(e)) == 0 { return .restored }
            return errno == EEXIST ? .conflict(fingerprint: now(c.path).text) : .failed(FilesTree.text(errno))
        }
        let temp = ".tracktasks-" + UUID().uuidString
        if let why = make(e, old, up, temp) { return .failed(why) }
        let r = s == .absent ? insert(up, temp, name, c) : replace(up, temp, name, c, expected: s)
        if r == .restored { lock(e, up, name) }
        return r
    }

    private func trashable(_ tree: FilesTree) -> Bool {
        tree.entries.allSatisfy { e in
            guard let d = byPath[e.path], d.kind == .new else { return e.kind == .file && FilesTree.name(e.path) == ".DS_Store" }
            return allowed(d, now(e.path))
        }
    }

    private func mode(_ e: FilesEntry?) -> mode_t { e.map { $0.mode & 0o777 | 0o700 } ?? 0o755 }

    /// The old version under a temporary name next to its place; nil or the reason.
    private func make(_ e: FilesEntry, _ old: State, _ up: Int32, _ temp: String) -> String? {
        if e.kind == .link { return symlinkat(e.link ?? "", up, temp) == 0 ? nil : FilesTree.text(errno) }
        let from = FilesTree.openDir(files, FilesTree.parent(e.path))
        guard from >= 0 else { return "копия повреждена" }
        defer { close(from) }
        let fd = openat(from, FilesTree.name(e.path), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return "копия повреждена" }
        defer { close(fd) }
        let r = (try? backup.transfer(fd, up, temp, clone: true)) ?? EIO
        guard r == 0 else { return FilesTree.text(r) }
        guard FilesTree.state(in: up, temp, temp, FilesBackup.Env()) == old else {
            unlinkat(up, temp, 0)
            return "копия записалась с ошибкой"
        }
        return nil
    }

    /// Renames only to a free name; 0 or errno.
    private func place(_ up: Int32, _ from: String, _ to: String) -> Int32 {
        let r = backup.env.rename(up, from, to, UInt32(RENAME_EXCL))
        guard r == ENOTSUP || r == EINVAL else { return r }
        // exFAT: the name is taken with an empty file, and that file is replaced.
        let fd = openat(up, to, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return errno }
        defer { close(fd) }
        var a = stat(), b = stat()
        guard fstat(fd, &a) == 0, fstatat(up, to, &b, AT_SYMLINK_NOFOLLOW) == 0,
              a.st_dev == b.st_dev, a.st_ino == b.st_ino, b.st_size == 0 else { return EEXIST }
        let moved = backup.env.rename(up, from, to, 0)
        if moved != 0 { unlinkat(up, to, 0) }
        return moved
    }

    private func insert(_ up: Int32, _ temp: String, _ name: String, _ c: FilesChange) -> Outcome {
        let r = place(up, temp, name)
        if r == 0 { return .restored }
        unlinkat(up, temp, 0)
        return r == EEXIST ? .conflict(fingerprint: now(c.path).text) : .failed(FilesTree.text(r))
    }

    /// What has been pushed out is checked before it is removed.
    private func replace(_ up: Int32, _ temp: String, _ name: String, _ c: FilesChange, expected: State) -> Outcome {
        var r = backup.env.rename(up, temp, name, UInt32(RENAME_SWAP))
        if r == 0 {
            if FilesTree.state(in: up, temp, c.path, backup.env) == expected {
                unlinkat(up, temp, 0)
                return .restored
            }
            r = backup.env.rename(up, temp, name, UInt32(RENAME_SWAP))
            guard r == 0 else { return .failed("файл изменился, его версия осталась рядом: \(temp)") }
            unlinkat(up, temp, 0)
            return .conflict(fingerprint: now(c.path).text)
        }
        guard r == ENOTSUP || r == EINVAL else {
            unlinkat(up, temp, 0)
            return r == ENOENT ? .conflict(fingerprint: now(c.path).text) : .failed(FilesTree.text(r))
        }
        let aside = ".tracktasks-" + UUID().uuidString
        r = place(up, name, aside)
        guard r == 0 else {
            unlinkat(up, temp, 0)
            return .failed(FilesTree.text(r))
        }
        let intact = FilesTree.state(in: up, aside, c.path, backup.env) == expected
        if intact {
            r = place(up, temp, name)
            if r == 0 {
                unlinkat(up, aside, 0)
                return .restored
            }
        }
        unlinkat(up, temp, 0)
        guard place(up, aside, name) == 0 else {
            return .failed("файл изменился, его версия осталась рядом: \(aside)")
        }
        return intact ? .failed(FilesTree.text(r)) : .conflict(fingerprint: now(c.path).text)
    }

    /// The locks taken off in the copy.
    private func lock(_ e: FilesEntry, _ up: Int32, _ name: String) {
        guard e.kind == .file, e.flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 else { return }
        let fd = openat(up, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        fchflags(fd, e.flags)
        close(fd)
    }
}
