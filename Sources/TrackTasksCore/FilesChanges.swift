import Foundation

public struct FilesChange: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case new, changed, deleted }
    public var path: String
    public var kind: Kind
    public var isFolder: Bool
    /// False: there is nothing to restore from, or it can't be done safely.
    public var restorable: Bool
    /// State right after the run (`FilesTree.State.text`).
    var after: String
    public var id: String { path }
}

/// What differs from the copy. Edits a person made during the run are here too: they can't be told apart.
public struct FilesChanges: Codable, Equatable, Sendable {
    public var all: [FilesChange] = []
    /// Couldn't be compared: unreadable or not downloaded. Not the same as deleted.
    public var unverified: [String] = []

    public var new: [FilesChange] { all.filter { $0.kind == .new } }
    public var changed: [FilesChange] { all.filter { $0.kind == .changed } }
    public var deleted: [FilesChange] { all.filter { $0.kind == .deleted } }
    public var isEmpty: Bool { all.isEmpty }
}

extension FilesBackup {
    /// `dir` — the copy. Renaming is a deleted and a new item; permissions and xattrs alone are not a change.
    func compare(_ m: Manifest, _ dir: Int32, _ root: FilesTree.Root, _ storage: FilesTree.Root) throws -> FilesChanges {
        let files = FilesTree.openDir(dir, "files")
        guard files >= 0 else { throw Refusal.missing }
        defer { close(files) }
        let now = try FilesTree.read(root, walk(storage, tolerant: true))
        let before = Dictionary(m.entries.map { ($0.path, $0) }) { a, _ in a }
        let skipped = Dictionary(m.skipped.map { ($0.path, $0) }) { a, _ in a }
        let entries = Dictionary(now.entries.map { ($0.path, $0) }) { a, _ in a }
        let missed = Dictionary(now.skipped.map { ($0.path, $0) }) { a, _ in a }

        var out = FilesChanges()
        var unverified = Set(now.unreadable)
        // What's inside these is unknown on one of the sides.
        let hidden = unverified.union(now.skipped.filter(\.isFolder).map(\.path))
        let unknownBefore = Set(m.skipped.filter(\.isFolder).map(\.path))
        func under(_ path: String, _ folders: Set<String>) -> Bool {
            guard !folders.isEmpty else { return false }
            var p = path
            while !p.isEmpty {
                if folders.contains(p) { return true }
                p = FilesTree.parent(p)
            }
            return false
        }
        func add(_ path: String, _ kind: FilesChange.Kind, folder: Bool, restorable: Bool, _ after: FilesTree.State) {
            if case .blocked = after {
                // Gone or locked since the walk.
                unverified.insert(path)
                return
            }
            out.all.append(FilesChange(path: path, kind: kind, isFolder: folder, restorable: restorable, after: after.text))
        }
        func noWay(_ path: String, _ kind: FilesChange.Kind, folder: Bool) {
            out.all.append(FilesChange(path: path, kind: kind, isFolder: folder, restorable: false, after: ""))
        }

        for (path, b) in before {
            if let n = entries[path] {
                if n.kind != b.kind {
                    add(path, .changed, folder: n.kind == .dir, restorable: true, FilesTree.state(root.fd, path, env))
                } else if b.kind == .link, n.link != b.link {
                    add(path, .changed, folder: false, restorable: true, FilesTree.state(root.fd, path, env))
                } else if b.kind == .file, b.copied || !n.sameStat(b) {
                    let s = FilesTree.state(root.fd, path, env)
                    if n.size != b.size || s != FilesTree.state(files, path, Env()) {
                        add(path, .changed, folder: false, restorable: true, s)
                    }
                }
            } else if let s = missed[path] {
                // Evicted to iCloud meanwhile: not downloaded for the sake of comparing.
                let same = s.reason == .cloud && (b.kind == .dir ? s.isFolder : s.size == b.size && s.mtime == b.mtime)
                if !same { noWay(path, .changed, folder: s.isFolder) }
                else if s.isFolder { unverified.insert(path) }
            } else if !under(path, hidden) {
                add(path, .deleted, folder: b.kind == .dir, restorable: true, FilesTree.State.absent)
            }
        }
        for (path, b) in skipped {
            if let n = entries[path] {
                if b.isFolder && n.kind == .dir { unverified.insert(path) }
                else if b.reason == .special || n.kind != .file || n.size != b.size || n.mtime != b.mtime {
                    noWay(path, .changed, folder: n.kind == .dir)
                }
            } else if let s = missed[path] {
                let same = s.reason == b.reason && s.isFolder == b.isFolder
                    && (b.reason == .special || b.isFolder || s.size == b.size && s.mtime == b.mtime)
                if !same { noWay(path, .changed, folder: s.isFolder) }
            } else if !under(path, hidden) {
                noWay(path, .deleted, folder: b.isFolder)
            }
        }
        // A rescue copy holds only some files: the rest is not new.
        if m.kind == .run {
            for (path, n) in entries where before[path] == nil && skipped[path] == nil && !under(path, unknownBefore) {
                add(path, .new, folder: n.kind == .dir, restorable: true, FilesTree.state(root.fd, path, env))
            }
            for (path, s) in missed where before[path] == nil && skipped[path] == nil && !under(path, unknownBefore) {
                noWay(path, .new, folder: s.isFolder)
            }
        }
        out.all.sort { $0.path < $1.path }
        out.unverified = unverified.sorted()
        return out
    }
}
