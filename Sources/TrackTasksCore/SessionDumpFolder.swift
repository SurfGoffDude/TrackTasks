import Foundation

/// `sessions/` of a project. Ours is told by a marker file; symlinks are never followed.
public struct SessionDumpFolder: Sendable {
    public static let name = "sessions"
    static let marker = ".tracktasks-sessions"
    static let temp = ".tmp-"

    let root: String

    /// Our folder, not just any folder named `sessions`.
    public static func isOwned(project: String) -> Bool {
        let root = project + "/" + name
        return kind(root) == S_IFDIR && kind(root + "/" + marker) == S_IFREG
    }

    /// Checks the folder, creating it if there is none. Nothing is written when it throws.
    static func open(project: URL) throws -> SessionDumpFolder {
        let f = SessionDumpFolder(root: project.path + "/" + name)
        if try info(f.root) == nil { try f.create(project) }
        try f.check()
        return f
    }

    private func create(_ project: URL) throws {
        let tmp = project.path + "/.sessions-tmp-" + UUID().uuidString
        try Self.posix(mkdir(tmp, 0o700), tmp)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        try fill(tmp)
        // Another export may have just created it.
        if renamex_np(tmp, root, UInt32(RENAME_EXCL)) != 0, errno != EEXIST { throw Self.failure(root) }
    }

    /// `.gitignore` first: there is no moment when git sees the marker.
    private func fill(_ dir: String) throws {
        for (file, text) in [(".gitignore", "*\n"), (Self.marker, "TrackTasks\n")] {
            try Self.write(Data(text.utf8), to: dir + "/" + file)
        }
    }

    private func check() throws {
        guard Self.kind(root) == S_IFDIR else { throw SessionDumpError("sessions — не папка (файл или symlink)") }
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: root) else { throw SessionDumpError("Не читается папка sessions/") }
        if items.allSatisfy({ $0 == ".DS_Store" }) { try fill(root) }
        guard Self.kind(root + "/" + Self.marker) == S_IFREG else {
            throw SessionDumpError("Папка sessions/ не пуста и создана не TrackTasks: выгрузка в неё не пишет")
        }
        let ignore = root + "/.gitignore"
        let lines = Self.kind(ignore) == S_IFREG
            ? ((try? String(contentsOfFile: ignore, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) } : []
        guard lines.contains("*"), !lines.contains(where: { $0.hasPrefix("!") }) else {
            throw SessionDumpError("В sessions/.gitignore нет строки «*» или есть исключения: дампы могли бы попасть в git")
        }
    }

    /// Held until `unlock`; seen by other processes too.
    func lock() throws -> Int32 {
        let fd = Darwin.open(root + "/.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Self.failure(".lock") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw SessionDumpError("Выгрузка этого проекта уже идёт")
        }
        return fd
    }

    /// A child process being spawned may hold a copy of the descriptor for a moment, so closing alone isn't enough.
    static func unlock(_ fd: Int32) {
        flock(fd, LOCK_UN)
        close(fd)
    }

    /// Left by a killed export. Only under the lock.
    func removeTemps() {
        for f in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] where f.hasPrefix(Self.temp) {
            unlink(root + "/" + f)
        }
    }

    func tempPath() -> String { root + "/" + Self.temp + UUID().uuidString }

    /// Absolute path of `rel`; its folders are real ones (missing ones are created), and it is a regular file or absent.
    func file(_ rel: String) throws -> String {
        try directory((rel as NSString).deletingLastPathComponent)
        let path = root + "/" + rel
        if let st = try Self.info(path), st.st_mode & S_IFMT != S_IFREG { throw SessionDumpError("Не обычный файл: sessions/\(rel)") }
        return path
    }

    @discardableResult
    func directory(_ rel: String) throws -> String {
        var path = root
        for part in [""] + rel.split(separator: "/").map(String.init) {
            if !part.isEmpty { path += "/" + part }
            if let st = try Self.info(path) {
                guard st.st_mode & S_IFMT == S_IFDIR else { throw SessionDumpError("Не папка (файл или symlink): \(path.dropFirst(root.count + 1))") }
            } else {
                guard !part.isEmpty else { throw SessionDumpError("Папка sessions/ исчезла") }
                try Self.posix(mkdir(path, 0o700), path)
            }
        }
        return path
    }

    /// Dumps on disk, incomplete ones included.
    func dumps() -> [SessionDumpPlan.Existing] {
        let fm = FileManager.default
        var out: [SessionDumpPlan.Existing] = []
        for folder in (try? fm.contentsOfDirectory(atPath: root))?.sorted() ?? [] where !folder.hasPrefix(".") {
            let dir = root + "/" + folder
            guard Self.kind(dir) == S_IFDIR else { continue }
            var found: [String: SessionDumpPlan.Existing] = [:]
            for item in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
                let ext = [".md", ".jsonl"].first { item.hasSuffix($0) } ?? ""
                let name = String(item.dropLast(ext.count))
                guard SessionDumpPlan.id(ofName: name) != nil,
                      Self.kind(dir + "/" + item) == (ext.isEmpty ? S_IFDIR : S_IFREG) else { continue }
                var e = found[name] ?? .init(folder: folder, name: name)
                switch ext {
                case ".md": e.md = true
                case ".jsonl": e.jsonl = true
                default: e.files = Set(((try? Self.tree(dir + "/" + item)) ?? [:]).keys)
                }
                found[name] = e
            }
            out += found.values.sorted { $0.name < $1.name }
        }
        return out
    }

    // MARK: - Files

    /// nil = absent. Symlinks are not followed.
    static func info(_ path: String) throws -> stat? {
        var st = stat()
        if lstat(path, &st) == 0 { return st }
        if errno == ENOENT || errno == ENOTDIR { return nil }
        throw failure(path)
    }

    static func kind(_ path: String) -> mode_t? { (try? info(path)).map { $0.st_mode & S_IFMT } }

    static func signature(_ st: stat) -> FileSignature {
        FileSignature(size: Int64(st.st_size), modified: Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec))
    }

    /// Regular files under `dir`, by relative path. No symlinks, no special files.
    static func tree(_ dir: String) throws -> [String: FileSignature] {
        var out: [String: FileSignature] = [:]
        func walk(_ rel: String) throws {
            let path = rel.isEmpty ? dir : dir + "/" + rel
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: path) else {
                if try info(path) == nil { return }
                throw SessionDumpError("Не читается папка \(path)")
            }
            for item in items {
                let r = rel.isEmpty ? item : rel + "/" + item
                guard let st = try info(dir + "/" + r) else { continue }
                switch st.st_mode & S_IFMT {
                case S_IFDIR: try walk(r)
                case S_IFREG: out[r] = signature(st)
                default: break
                }
            }
        }
        if kind(dir) == S_IFDIR { try walk("") }
        return out
    }

    static func write(_ data: Data, to path: String) throws {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure(path) }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try h.write(contentsOf: data)
        try h.close()
    }

    static func posix(_ result: Int32, _ what: String) throws {
        if result != 0 { throw failure(what) }
    }

    /// Call right after the failed call: reads errno.
    static func failure(_ what: String) -> SessionDumpError {
        let reason = String(cString: strerror(errno))
        return SessionDumpError("\((what as NSString).lastPathComponent): \(reason)")
    }
}
