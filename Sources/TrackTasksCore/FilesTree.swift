import CryptoKit
import Darwin
import Foundation

/// One item of a folder as it was seen. Links are kept as their text and never followed.
public struct FilesEntry: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case file, dir, link }
    public var path: String
    public var kind: Kind
    public var size: Int64
    public var inode: UInt64
    public var mtime: Int64
    public var ctime: Int64
    public var mode: UInt16
    public var flags: UInt32
    public var link: String?
    /// A byte-for-byte copy instead of a clone: timestamps of such a volume may be too coarse to trust.
    public var copied = false

    init(_ path: String, _ kind: Kind, _ st: stat, link: String? = nil) {
        self.path = path; self.kind = kind; self.link = link
        size = Int64(st.st_size); inode = st.st_ino; mode = st.st_mode; flags = st.st_flags
        mtime = FilesTree.ns(st.st_mtimespec); ctime = FilesTree.ns(st.st_ctimespec)
    }

    func sameStat(_ o: FilesEntry) -> Bool {
        kind == o.kind && size == o.size && inode == o.inode && mtime == o.mtime && ctime == o.ctime
    }
}

/// What didn't get into a copy.
public struct FilesSkipped: Codable, Equatable, Sendable {
    public enum Reason: String, Codable, Sendable {
        /// Not downloaded from iCloud.
        case cloud
        /// Socket, FIFO, device.
        case special
    }
    public var path: String
    public var reason: Reason
    public var isFolder: Bool
    public var size: Int64
    public var mtime: Int64

    init(_ path: String, _ reason: Reason, _ st: stat) {
        self.path = path; self.reason = reason
        isFolder = st.st_mode & S_IFMT == S_IFDIR
        size = Int64(st.st_size); mtime = FilesTree.ns(st.st_mtimespec)
    }
}

/// Reading a folder somebody else may be changing: everything goes through descriptors, no link is followed.
/// Blocking; never call it on the main thread.
struct FilesTree {
    var entries: [FilesEntry] = []
    var skipped: [FilesSkipped] = []
    /// Only in a tolerant walk; a strict one throws instead.
    var unreadable: [String] = []

    /// An opened folder. Its real path has no links.
    final class Root {
        let fd: Int32
        let path: String
        init(_ url: URL) throws {
            guard let real = realpath(url.path, nil) else { throw FilesBackup.Refusal.folder(FilesTree.text(errno)) }
            defer { free(real) }
            fd = open(String(cString: real), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw FilesBackup.Refusal.folder(FilesTree.text(errno)) }
            path = FilesTree.path(of: fd) ?? String(cString: real)
        }
        /// The folder must still be at its real path: a link put in its place is refused.
        init(real: String) throws {
            fd = open(real, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw FilesBackup.Refusal.folder(FilesTree.text(errno)) }
            path = real
        }
        deinit { close(fd) }
    }

    struct Walk {
        var env: FilesBackup.Env
        var limit = Int.max
        var tolerant = false
        /// Folder left out (the storage itself).
        var exclude: (dev: dev_t, inode: ino_t)?
        var cancelled: () -> Bool = { false }
    }

    static func read(_ root: Root, at path: String = "", _ walk: Walk) throws -> FilesTree {
        var tree = FilesTree()
        try tree.visit(root.fd, path, walk, root: true)
        return tree
    }

    private mutating func failed(_ path: String, _ walk: Walk, _ refusal: FilesBackup.Refusal) throws {
        guard walk.tolerant, !path.isEmpty else { throw refusal }
        unreadable.append(path)
    }

    private mutating func visit(_ parent: Int32, _ path: String, _ walk: Walk, root: Bool = false) throws {
        let fd = openat(parent, root ? (path.isEmpty ? "." : path) : FilesTree.name(path),
                        O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0, let dir = fdopendir(fd) else {
            let e = errno
            if fd >= 0 { close(fd) }
            return try failed(path, walk, e == ELOOP || e == ENOTDIR || e == ENOENT ? .changing(path) : .unreadable(path))
        }
        defer { closedir(dir) }
        var names: [String] = []
        while true {
            errno = 0
            guard let e = readdir(dir) else { break }
            let name = withUnsafePointer(to: &e.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        if errno != 0 { try failed(path, walk, .unreadable(path)) }
        var folders: [String] = []
        for name in names.sorted() {
            if walk.cancelled() { throw FilesBackup.Refusal.cancelled }
            let p = path.isEmpty ? name : path + "/" + name
            var st = stat()
            guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { try failed(p, walk, .unreadable(p)) }
                continue
            }
            if let x = walk.exclude, x.dev == st.st_dev, x.inode == st.st_ino { continue }
            if walk.env.notDownloaded(st, p) {
                skipped.append(FilesSkipped(p, .cloud, st))
            } else {
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    entries.append(FilesEntry(p, .dir, st))
                    folders.append(p)
                case S_IFREG: entries.append(FilesEntry(p, .file, st))
                case S_IFLNK:
                    if let t = FilesTree.link(fd, name) { entries.append(FilesEntry(p, .link, st, link: t)) }
                    else { try failed(p, walk, .unreadable(p)) }
                default: skipped.append(FilesSkipped(p, .special, st))
                }
            }
            if entries.count + skipped.count > walk.limit { throw FilesBackup.Refusal.tooMany(walk.limit) }
        }
        // Files first: items of one folder stay together.
        for p in folders { try visit(fd, p, walk) }
    }

    // MARK: Helpers

    static func ns(_ t: timespec) -> Int64 { Int64(t.tv_sec) * 1_000_000_000 + Int64(t.tv_nsec) }
    static func text(_ e: Int32) -> String { String(cString: strerror(e)) }
    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
    static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }

    static func path(of fd: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) == 0 else { return nil }
        return String(cString: buf)
    }

    static func link(_ dir: Int32, _ name: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
        guard readlinkat(dir, name, &buf, Int(MAXPATHLEN)) >= 0 else { return nil }
        return String(cString: buf)
    }

    /// A path from a manifest can't lead out of the folder.
    static func isSafe(_ path: String) -> Bool {
        !path.contains("\0") && !path.split(separator: "/", omittingEmptySubsequences: false).contains { ["", ".", ".."].contains($0) }
    }

    /// Descriptor of a subfolder, or a negative number with `errno`.
    static func openDir(_ root: Int32, _ path: String) -> Int32 {
        openat(root, path.isEmpty ? "." : path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    }

    /// The same, missing folders are created.
    static func makeDir(_ root: Int32, _ path: String, mode: (String) -> mode_t) -> Int32 {
        let fd = openDir(root, path)
        guard fd < 0, errno == ENOENT, !path.isEmpty else { return fd }
        let up = makeDir(root, parent(path), mode: mode)
        guard up >= 0 else { return up }
        defer { close(up) }
        if mkdirat(up, name(path), mode(path)) != 0, errno != EEXIST { return -1 }
        return openDir(up, name(path))
    }

    /// Nothing is downloaded from iCloud by this thread meanwhile. No `await` inside.
    static func withoutDownloads<T>(_ body: () throws -> T) rethrows -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let old = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { setiopolicy_np(type, IOPOL_SCOPE_THREAD, old >= 0 ? old : IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT) }
        return try body()
    }

    // MARK: State of one path

    /// What a path is now, comparable: content of a file, text of a link.
    enum State: Equatable {
        case absent, dir
        case file(String), link(String)
        case blocked(String)

        /// The form in a manifest and in a confirmation.
        var text: String {
            switch self {
            case .absent: "absent"
            case .dir: "dir"
            case .file(let h): "file:" + h
            case .link(let t): "link:" + t
            case .blocked(let why): "blocked:" + why
            }
        }
    }

    static func state(_ root: Int32, _ path: String, _ env: FilesBackup.Env) -> State {
        let up = openDir(root, parent(path))
        guard up >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: return .absent
            case ELOOP: return .blocked("папка на пути заменена ссылкой")
            default: return .blocked(text(errno))
            }
        }
        defer { close(up) }
        return state(in: up, name(path), path, env)
    }

    static func state(in dir: Int32, _ name: String, _ path: String, _ env: FilesBackup.Env) -> State {
        var st = stat()
        guard fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? .absent : .blocked(text(errno)) }
        if env.notDownloaded(st, path) { return .blocked("не скачан из iCloud") }
        switch st.st_mode & S_IFMT {
        case S_IFDIR: return .dir
        case S_IFLNK: return link(dir, name).map(State.link) ?? .blocked(text(errno))
        case S_IFREG:
            let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return .blocked(text(errno)) }
            defer { close(fd) }
            guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return .blocked("не обычный файл") }
            return hash(fd).map(State.file) ?? .blocked(text(errno))
        default: return .blocked("не обычный файл")
        }
    }

    private static func hash(_ fd: Int32) -> String? {
        var sha = SHA256()
        let size = 1 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buf.deallocate() }
        while true {
            let n = Darwin.read(fd, buf, size)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            sha.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
        }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
