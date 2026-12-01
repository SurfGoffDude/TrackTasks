import CryptoKit
import Darwin
import Foundation

/// Copies of a user's folder before Claude works in it, outside of the folder and without git.
/// `<store>/<SHA-256 of path>/<id>/`: `manifest.json`, `files/`, `lock` (held while the run goes on).
/// Everything blocks: never call it on the main thread.
public struct FilesBackup: Sendable {
    public struct Limits: Sendable {
        public var items = 200_000
        /// Bytes that have to be copied because the volume can't clone.
        public var copied: Int64 = 2 << 30
        /// Must stay free after copying.
        public var reserve: Int64 = 1 << 30
        /// Copies of one folder; rescue copies are counted separately.
        public var kept = 20
        public init() {}
    }

    /// The system calls tests replace.
    public struct Env: Sendable {
        /// 0 or errno.
        public var clone: @Sendable (_ file: Int32, _ dir: Int32, _ name: String) -> Int32 = { f, d, n in
            fclonefileat(f, d, n, UInt32(CLONE_ACL)) == 0 ? 0 : errno
        }
        public var copy: @Sendable (_ from: Int32, _ to: Int32) -> Int32 = { f, t in
            fcopyfile(f, t, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 ? 0 : errno
        }
        public var canClone: @Sendable (_ folder: Int32, _ store: Int32) -> Bool = { f, s in
            var a = stat(), b = stat(), fs = statfs()
            guard fstat(f, &a) == 0, fstat(s, &b) == 0, a.st_dev == b.st_dev, fstatfs(s, &fs) == 0 else { return false }
            return withUnsafeBytes(of: &fs.f_fstypename) { $0.starts(with: Array("apfs\0".utf8)) }
        }
        public var freeSpace: @Sendable (_ store: Int32) -> Int64 = { s in
            var fs = statfs()
            return fstatfs(s, &fs) == 0 ? Int64(clamping: fs.f_bavail) * Int64(fs.f_bsize) : 0
        }
        public var notDownloaded: @Sendable (_ st: stat, _ path: String) -> Bool = { st, _ in st.st_flags & UInt32(SF_DATALESS) != 0 }
        public var trash: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
        /// 0 or errno.
        public var rename: @Sendable (_ dir: Int32, _ from: String, _ to: String, _ flags: UInt32) -> Int32 = { d, f, t, flags in
            renameatx_np(d, f, d, t, flags) == 0 ? 0 : errno
        }
        public init() {}
    }

    /// Why there is no copy: the run must not start.
    public enum Refusal: LocalizedError, Equatable {
        case unreadable(String), changing(String)
        case tooMany(Int), tooBig(Int64)
        case noSpace
        case storage(String), folder(String)
        case running
        case missing
        case cancelled

        public var errorDescription: String? {
            switch self {
            case .unreadable(let p): p.isEmpty ? "Папка не читается" : "Не читается: \(p)"
            case .changing(let p): "Меняется во время копирования: \(p)"
            case .tooMany(let n): "В папке больше \(n) файлов и папок"
            case .tooBig(let n): "Диск папки не умеет быстрые копии, а файлов больше \(ByteCountFormatter.string(fromByteCount: n, countStyle: .file))"
            case .noSpace: "Не хватает места для копии"
            case .storage(let s): "Хранилище копий недоступно: \(s)"
            case .folder(let s): "Папка недоступна: \(s)"
            case .running: "В этой папке, внутри неё или в папке над ней ещё работает Claude"
            case .missing: "Копии уже нет"
            case .cancelled: "Отменено"
            }
        }

        /// «Запустить без копии» makes sense.
        public var canRunWithoutBackup: Bool {
            switch self {
            case .folder, .running, .missing, .cancelled: false
            default: true
            }
        }
    }

    enum Kind: String, Codable { case run, rescue }

    struct Manifest: Codable {
        var kind: Kind
        var folder: String
        var date: Date
        var entries: [FilesEntry]
        var skipped: [FilesSkipped]
        /// Recorded after the run; nil — it never finished.
        var changes: FilesChanges?
    }

    /// A copy of a run that goes on. Not removed by anybody until `finish`, even if this object is forgotten;
    /// if the app crashes the system lets it go.
    public final class Backup: @unchecked Sendable {
        /// Enough to find the copy later.
        public let id: String
        public let folder: URL
        public let skipped: [FilesSkipped]
        private let lock = NSLock()
        private var fd: Int32

        init(id: String, folder: URL, skipped: [FilesSkipped], fd: Int32) {
            self.id = id; self.folder = folder; self.skipped = skipped; self.fd = fd
        }
        func release() {
            lock.withLock {
                // A process being spawned keeps a copy of the descriptor until its exec: `close` alone leaves the lock to it.
                if fd >= 0 { flock(fd, LOCK_UN); close(fd) }
                fd = -1
            }
        }
    }

    public let store: URL
    public var limits: Limits
    public var env: Env

    public static var defaultStore: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrackTasks/files-backups")
    }

    public init(store: URL = FilesBackup.defaultStore, limits: Limits = Limits(), env: Env = Env()) {
        self.store = store; self.limits = limits; self.env = env
    }

    // MARK: Creation

    /// The user's folder is only read. After any error nothing of the copy is left.
    public func create(folder: URL, cancelled: @escaping () -> Bool = { false }) throws -> Backup {
        try FilesTree.withoutDownloads {
            let root = try FilesTree.Root(folder)
            var st = stat()
            guard fstat(root.fd, &st) == 0, !env.notDownloaded(st, "") else { throw Refusal.folder("не скачана из iCloud") }
            let storage = try openStore()
            guard !Self.inside(root.path, storage.path) else { throw Refusal.folder("это хранилище копий") }
            return try locked(storage.fd, LOCK_SH) {
                let key = Self.key(root.path)
                return try withKey(storage, key) { dir in
                    let tree = try FilesTree.read(root, walk(storage, limit: limits.items, cancelled: cancelled))
                    let (b, _) = try build(.run, root, tree.entries, tree.skipped, storage, key, dir, tolerant: false, cancelled)
                    clean(dir)
                    return b
                }
            }
        }
    }

    func walk(_ storage: FilesTree.Root, limit: Int = .max, tolerant: Bool = false, cancelled: @escaping () -> Bool = { false }) -> FilesTree.Walk {
        var st = stat()
        let ok = fstat(storage.fd, &st) == 0
        return .init(env: env, limit: limit, tolerant: tolerant, exclude: ok ? (st.st_dev, st.st_ino) : nil, cancelled: cancelled)
    }

    /// `tolerant`: a file that can't be copied is returned with the reason, the rest is copied.
    func build(_ kind: Kind, _ root: FilesTree.Root, _ list: [FilesEntry], _ skippedBefore: [FilesSkipped], _ storage: FilesTree.Root,
               _ key: String, _ keyDir: Int32, tolerant: Bool, _ cancelled: () -> Bool) throws -> (Backup, failed: [String: String]) {
        let canClone = env.canClone(root.fd, storage.fd)
        var total: Int64 = 0
        // A volume mounted inside the folder is found when its file can't be cloned.
        if !canClone { for e in list where e.kind == .file { total += e.size } }
        try checkSpace(total, storage.fd)

        let date = Date()
        let id = String(format: "%@-%020llu-%@", kind.rawValue, UInt64(max(0, date.timeIntervalSince1970 * 1e6)), UUID().uuidString)
        let partial = ".partial-" + id
        guard mkdirat(keyDir, partial, 0o700) == 0 else { throw Self.storageError(errno) }
        var lock: Int32 = -1, out: Int32 = -1, files: Int32 = -1
        var done = false
        defer {
            if out >= 0 { close(out) }
            if files >= 0 { close(files) }
            if !done {
                if lock >= 0 { close(lock) }
                Self.remove(keyDir, partial)
            }
        }
        out = FilesTree.openDir(keyDir, partial)
        guard out >= 0 else { throw Self.storageError(errno) }
        lock = openat(out, "lock", O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0, mkdirat(out, "files", 0o700) == 0 else { throw Self.storageError(errno) }
        try Self.write(Data(root.path.utf8), lock)
        files = FilesTree.openDir(out, "files")
        guard files >= 0 else { throw Self.storageError(errno) }

        var entries: [FilesEntry] = [], skipped = skippedBefore, failed: [String: String] = [:]
        var copied: Int64 = 0
        for e in list {
            if cancelled() { throw Refusal.cancelled }
            do {
                let to = FilesTree.makeDir(files, e.kind == .dir ? e.path : FilesTree.parent(e.path)) { _ in 0o700 }
                guard to >= 0 else { throw Self.storageError(errno) }
                defer { close(to) }
                switch e.kind {
                case .dir: entries.append(e)
                case .link:
                    guard symlinkat(e.link ?? "", to, FilesTree.name(e.path)) == 0 else { throw Self.storageError(errno) }
                    entries.append(e)
                case .file:
                    switch try save(e, root, to, storage.fd, canClone, &copied) {
                    case .entry(let new): entries.append(new)
                    case .skipped(let s): skipped.append(s)
                    }
                }
            } catch let r as Refusal {
                guard tolerant else { throw r }
                switch r {
                case .unreadable, .changing: failed[e.path] = r.localizedDescription
                default: throw r
                }
            }
        }
        let m = Manifest(kind: kind, folder: root.path, date: date, entries: entries, skipped: skipped)
        try Self.save(m, out)
        guard renameat(keyDir, partial, keyDir, id) == 0 else { throw Self.storageError(errno) }
        done = true
        return (Backup(id: key + "/" + id, folder: URL(fileURLWithPath: root.path), skipped: skipped, fd: lock), failed)
    }

    private enum Saved { case entry(FilesEntry), skipped(FilesSkipped) }

    private func save(_ e: FilesEntry, _ root: FilesTree.Root, _ to: Int32, _ storage: Int32, _ canClone: Bool, _ copied: inout Int64) throws -> Saved {
        let name = FilesTree.name(e.path)
        for _ in 0..<2 {
            let from = FilesTree.openDir(root.fd, FilesTree.parent(e.path))
            guard from >= 0 else { throw Self.sourceError(errno, e.path) }
            defer { close(from) }
            // It may have been evicted since the walk: opening would wait for the download.
            var st = stat()
            guard fstatat(from, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.sourceError(errno, e.path) }
            if env.notDownloaded(st, e.path) { return .skipped(FilesSkipped(e.path, .cloud, st)) }
            guard st.st_mode & S_IFMT == S_IFREG else { throw Refusal.changing(e.path) }
            let fd = openat(from, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == EDEADLK { return .skipped(FilesSkipped(e.path, .cloud, st)) }
                throw Self.sourceError(errno, e.path)
            }
            defer { close(fd) }
            guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { throw Refusal.changing(e.path) }
            var new = FilesEntry(e.path, .file, st)

            // EDEADLK: reading would have to download the file.
            let r = try transfer(fd, to, name, clone: canClone) {
                new.copied = true
                guard copied + new.size <= limits.copied else { throw Refusal.tooBig(limits.copied) }
                guard env.freeSpace(storage) - new.size >= limits.reserve else { throw Refusal.noSpace }
            }
            if r == EDEADLK { return .skipped(FilesSkipped(e.path, .cloud, st)) }
            if r == EACCES || r == EPERM || r == EIO { throw Refusal.unreadable(e.path) }
            guard r == 0 else { throw Self.storageError(r) }
            let done = openat(to, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard done >= 0 else { throw Self.storageError(errno) }
            defer { close(done) }
            // A locked copy couldn't be cleaned up; the manifest remembers the flag.
            let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
            if new.flags & locks != 0, fchflags(done, new.flags & ~locks) != 0 { throw Self.storageError(errno) }
            var after = stat()
            guard fstat(fd, &after) == 0 else { throw Refusal.changing(e.path) }
            if FilesEntry(e.path, .file, after).sameStat(new) {
                if new.copied { copied += new.size }
                return .entry(new)
            }
            guard unlinkat(to, name, 0) == 0 else { throw Self.storageError(errno) }
        }
        throw Refusal.changing(e.path)
    }

    /// Clones or copies an open file under a new name; 0 or errno. On an error the name is free again.
    func transfer(_ fd: Int32, _ dir: Int32, _ name: String, clone: Bool, willCopy: () throws -> Void = {}) throws -> Int32 {
        if clone {
            let r = env.clone(fd, dir, name)
            guard r == EXDEV || r == ENOTSUP else { return r }
        }
        try willCopy()
        let out = openat(dir, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { return errno }
        defer { close(out) }
        let r = env.copy(fd, out)
        if r != 0 {
            fchflags(out, 0)
            unlinkat(dir, name, 0)
        }
        return r
    }

    private func checkSpace(_ bytes: Int64, _ storage: Int32) throws {
        guard bytes > 0 else { return }
        guard bytes <= limits.copied else { throw Refusal.tooBig(limits.copied) }
        guard env.freeSpace(storage) - bytes >= limits.reserve else { throw Refusal.noSpace }
    }

    // MARK: After the run

    /// Call it after success, stop and failure alike: compares the folder with the copy and lets the copy go.
    public func finish(_ backup: Backup) throws -> FilesChanges {
        defer { backup.release() }
        return try FilesTree.withoutDownloads {
            let storage = try openStore()
            return try withBackup(storage, backup.id) { dir in
                var m = try Self.manifest(dir)
                let changes = try compare(m, dir, FilesTree.Root(real: m.folder), storage)
                m.changes = changes
                try Self.save(m, dir)
                return changes
            }
        }
    }

    /// False: it has been cleaned up, there is nothing to restore from.
    public func exists(_ id: String) -> Bool {
        guard let (key, name) = Self.split(id) else { return false }
        return FileManager.default.fileExists(atPath: store.appendingPathComponent("\(key)/\(name)/manifest.json").path)
    }

    // MARK: Clean-up

    /// Under the folder's lock. Errors only go to the log.
    func clean(_ keyDir: Int32) {
        let names = Self.names(keyDir)
        // The lock is ours, so whoever made these is gone.
        for n in names where n.hasPrefix(".partial-") { Self.remove(keyDir, n) }
        for kind in ["run-", "rescue-"] {
            // Names start with the time; the newest one always stays.
            let all = names.filter { $0.hasPrefix(kind) }.sorted()
            var extra = all.count - max(1, limits.kept)
            for n in all.dropLast() where extra > 0 {
                let dir = FilesTree.openDir(keyDir, n)
                guard dir >= 0 else { continue }
                defer { close(dir) }
                guard faccessat(dir, "manifest.json", F_OK, 0) == 0, !Self.isHeld(dir) else { continue }
                // Half-removed must not look like a copy.
                guard renameat(keyDir, n, keyDir, ".partial-" + n) == 0 else { continue }
                Self.remove(keyDir, ".partial-" + n)
                extra -= 1
            }
        }
    }

    /// Links inside are removed as links.
    private static func remove(_ dir: Int32, _ name: String) {
        func attempt(_ flags: Int32) -> Bool {
            if unlinkat(dir, name, flags) == 0 || errno == ENOENT { return true }
            // The user's own locks came along with the copy.
            let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            fchflags(fd, 0)
            if let acl = acl_init(0) {
                acl_set_fd(fd, acl)
                acl_free(UnsafeMutableRawPointer(acl))
            }
            close(fd)
            return unlinkat(dir, name, flags) == 0
        }
        var st = stat()
        guard fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        var ok: Bool
        if st.st_mode & S_IFMT == S_IFDIR {
            let fd = openat(dir, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if fd >= 0 {
                for n in names(fd) { remove(fd, n) }
                close(fd)
            }
            ok = attempt(AT_REMOVEDIR)
        } else {
            ok = attempt(0)
        }
        if !ok { Log.fs.logger.info("files-backups: can't remove \(name, privacy: .private): \(FilesTree.text(errno), privacy: .public)") }
    }

    private static func names(_ dir: Int32) -> [String] {
        let fd = openat(dir, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0, let d = fdopendir(fd) else {
            if fd >= 0 { close(fd) }
            return []
        }
        defer { closedir(d) }
        var out: [String] = []
        while let e = readdir(d) {
            let n = withUnsafePointer(to: &e.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if n != ".", n != ".." { out.append(n) }
        }
        return out
    }

    private static func isHeld(_ backup: Int32) -> Bool {
        let fd = openat(backup, "lock", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return true }
        // Not left to `close`, see `release`.
        flock(fd, LOCK_UN)
        return false
    }

    /// A run goes on in this folder, inside it or around it. Under the exclusive lock of the storage.
    func isRunning(_ folder: String, _ storage: FilesTree.Root) -> Bool {
        for key in Self.names(storage.fd) {
            let dir = FilesTree.openDir(storage.fd, key)
            guard dir >= 0 else { continue }
            defer { close(dir) }
            for n in Self.names(dir) where n.hasPrefix("run-") {
                let b = FilesTree.openDir(dir, n)
                guard b >= 0 else { continue }
                defer { close(b) }
                guard Self.isHeld(b) else { continue }
                // Unknown where it runs: assume here.
                guard let d = try? Self.read(b, "lock") else { return true }
                let other = String(decoding: d, as: UTF8.self)
                if Self.inside(folder, other) || Self.inside(other, folder) { return true }
            }
        }
        return false
    }

    // MARK: Storage

    static func inside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    static func key(_ path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func split(_ id: String) -> (key: String, name: String)? {
        let p = id.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard p.count == 2, p[0].count == 64, p[0].allSatisfy(\.isHexDigit), FilesTree.isSafe(p[1]),
              p[1].hasPrefix("run-") || p[1].hasPrefix("rescue-") else { return nil }
        return (p[0], p[1])
    }

    func openStore() throws -> FilesTree.Root {
        do {
            try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return try FilesTree.Root(store)
        } catch let Refusal.folder(why) {
            throw Refusal.storage(why)
        } catch {
            throw Refusal.storage(error.localizedDescription)
        }
    }

    /// Creating is shared, restoring is exclusive: a run can't start under a restore in a neighbouring folder.
    func locked<T>(_ fd: Int32, _ mode: Int32, _ body: () throws -> T) throws -> T {
        // Its own descriptor: the lock belongs to the open file.
        let l = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard l >= 0 else { throw Self.storageError(errno) }
        defer { close(l) }
        while flock(l, mode) != 0 {
            guard errno == EINTR else { throw Self.storageError(errno) }
        }
        return try body()
    }

    func withKey<T>(_ storage: FilesTree.Root, _ key: String, _ body: (Int32) throws -> T) throws -> T {
        let dir = FilesTree.makeDir(storage.fd, key) { _ in 0o700 }
        guard dir >= 0 else { throw Self.storageError(errno) }
        defer { close(dir) }
        return try locked(dir, LOCK_EX) { try body(dir) }
    }

    func withBackup<T>(_ storage: FilesTree.Root, _ id: String, _ body: (Int32) throws -> T) throws -> T {
        guard let (key, name) = Self.split(id) else { throw Refusal.missing }
        let dir = FilesTree.openDir(storage.fd, key + "/" + name)
        guard dir >= 0 else { throw Refusal.missing }
        defer { close(dir) }
        return try body(dir)
    }

    static func manifest(_ dir: Int32) throws -> Manifest {
        guard let d = try? read(dir, "manifest.json") else { throw Refusal.missing }
        do { return try JSONDecoder().decode(Manifest.self, from: d) } catch { throw Refusal.storage("описание копии повреждено") }
    }

    static func save(_ m: Manifest, _ dir: Int32) throws {
        let temp = "manifest.tmp"
        unlinkat(dir, temp, 0)
        let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw storageError(errno) }
        defer { close(fd) }
        let data: Data
        do { data = try JSONEncoder().encode(m) } catch { throw Refusal.storage(error.localizedDescription) }
        try write(data, fd)
        guard fsync(fd) == 0, renameat(dir, temp, dir, "manifest.json") == 0 else { throw storageError(errno) }
    }

    private static func read(_ dir: Int32, _ name: String) throws -> Data {
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw storageError(errno) }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: true).readToEnd() ?? Data()
    }

    private static func write(_ data: Data, _ fd: Int32) throws {
        var rest = data[...]
        while !rest.isEmpty {
            let n = rest.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw storageError(errno) }
            rest = rest.dropFirst(n)
        }
    }

    static func storageError(_ e: Int32) -> Refusal {
        e == ENOSPC || e == EDQUOT ? .noSpace : .storage(FilesTree.text(e))
    }

    private static func sourceError(_ e: Int32, _ path: String) -> Refusal {
        e == ENOENT || e == ELOOP || e == ENOTDIR ? .changing(path) : .unreadable(path)
    }
}
