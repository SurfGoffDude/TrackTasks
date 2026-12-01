import Foundation

public struct SessionDumpError: LocalizedError, Equatable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Size and mtime: a file with the same ones is considered unchanged.
public struct FileSignature: Codable, Equatable, Sendable {
    public var size: Int64
    /// Nanoseconds since 1970.
    public var modified: Int64
    public init(size: Int64, modified: Int64) { self.size = size; self.modified = modified }
}

/// What to do with each session. Pure: everything about the disk comes as arguments.
public enum SessionDumpPlan {
    public static let chats = "chats"

    public struct Source: Sendable {
        public var info: ClaudeSessionInfo
        /// File name of the task in `tasks/` (or its archive).
        public var task: String?
        public var signature: FileSignature
        /// Files of `<id>/`, by path inside it.
        public var files: [String: FileSignature]

        public init(info: ClaudeSessionInfo, task: String?, signature: FileSignature, files: [String: FileSignature] = [:]) {
            self.info = info; self.task = task; self.signature = signature; self.files = files
        }
    }

    /// The source as it was at the last export.
    public struct Record: Codable, Equatable, Sendable {
        public var source: FileSignature
        public var files: [String: FileSignature]
        public init(source: FileSignature, files: [String: FileSignature] = [:]) { self.source = source; self.files = files }
    }

    /// A dump found on disk, possibly incomplete.
    public struct Existing: Equatable, Sendable {
        public var folder: String
        public var name: String
        public var md = false
        public var jsonl = false
        public var files: Set<String> = []

        public init(folder: String, name: String, md: Bool = false, jsonl: Bool = false, files: Set<String> = []) {
            self.folder = folder; self.name = name; self.md = md; self.jsonl = jsonl; self.files = files
        }
    }

    public enum Change: Equatable, Sendable { case new, changed, unchanged }

    public struct Place: Equatable, Sendable {
        public var folder: String
        public var name: String
        /// Folders where (parts of) the dump lie now.
        public var moveFrom: [String] = []
    }

    public struct Item: Equatable, Sendable {
        public var id: String
        public var place: Place
        public var change: Change
        public var isSkip: Bool { change == .unchanged && place.moveFrom.isEmpty }
    }

    /// One result per source, in the same order.
    public static func make(_ sources: [Source], records: [String: Record], existing: [Existing],
                            force: Bool) -> [Result<Item, SessionDumpError>] {
        let found = Dictionary(grouping: existing) { id(ofName: $0.name) ?? "" }
        return sources.map { s in
            let dumps = found[s.info.id] ?? []
            return Result {
                let place = try place(id: s.info.id, started: s.info.started, task: s.task, dumps: dumps)
                let here = dumps.filter { $0.name == place.name }
                let complete = here.contains { $0.md } && here.contains { $0.jsonl }
                    && here.reduce(into: Set()) { $0.formUnion($1.files) }.isSuperset(of: s.files.keys)
                let same = !force && complete && records[s.info.id] == Record(source: s.signature, files: s.files)
                return Item(id: s.info.id, place: place, change: here.isEmpty ? .new : same ? .unchanged : .changed)
            }
            .mapError { $0 as? SessionDumpError ?? SessionDumpError($0.localizedDescription) }
        }
    }

    /// The name is given once; later the dump is found by id.
    static func place(id: String, started: Date, task: String?, dumps: [Existing]) throws -> Place {
        let folder = try folder(task: task)
        guard isID(id) else { throw SessionDumpError("Недопустимый id сессии: \(id)") }
        guard let main = dumps.first(where: { $0.folder == folder }) ?? dumps.first(where: \.jsonl) ?? dumps.first else {
            return Place(folder: folder, name: stamp(started, "yyyy-MM-dd-HHmm") + "-" + id)
        }
        return Place(folder: folder, name: main.name,
                     moveFrom: dumps.filter { $0.name == main.name && $0.folder != folder }.map(\.folder).sorted())
    }

    /// The task's file name without `.md`, so archiving a task doesn't move its dumps.
    static func folder(task: String?) throws -> String {
        guard let task else { return chats }
        let f = task.hasSuffix(".md") ? String(task.dropLast(3)) : task
        guard !f.isEmpty, !f.hasPrefix("."), !f.contains("/"), !f.contains("\0") else {
            throw SessionDumpError("Недопустимое имя задачи: \(task)")
        }
        // The file system ignores case.
        guard f.lowercased() != chats else { throw SessionDumpError("Имя задачи совпадает с папкой \(chats)/") }
        return f
    }

    /// The same id may lie in two folders of `~/.claude/projects`: the last updated one wins.
    public static func latest(_ sessions: [SessionDump.Session]) -> [SessionDump.Session] {
        var best: [String: SessionDump.Session] = [:]
        for s in sessions {
            if let b = best[s.info.id], (b.info.updated, b.info.path) >= (s.info.updated, s.info.path) { continue }
            best[s.info.id] = s
        }
        return best.values.sorted { ($0.info.started, $0.info.id) < ($1.info.started, $1.info.id) }
    }

    static func isID(_ s: String) -> Bool { s.wholeMatch(of: #/[A-Za-z0-9_-]+/#) != nil }

    /// `2026-11-25-1014-<id>` → id; nil for everything else, `.old-…` copies included.
    static func id(ofName s: String) -> String? {
        s.wholeMatch(of: #/\d{4}-\d{2}-\d{2}-\d{4}-([A-Za-z0-9_-]+)/#).map { String($0.1) }
    }

    static func stamp(_ date: Date, _ format: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = format
        return f.string(from: date)
    }
}
