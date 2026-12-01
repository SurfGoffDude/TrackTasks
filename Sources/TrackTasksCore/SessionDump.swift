import Foundation

/// Copies Claude sessions into `sessions/` of a project: cleaned markdown + exact jsonl and nested files.
/// Reads and writes files: run off the main thread.
public enum SessionDump {
    public struct Session: Sendable {
        public var info: ClaudeSessionInfo
        /// File name of the task, nil = `chats/`.
        public var task: String?
        public init(_ info: ClaudeSessionInfo, task: String?) { self.info = info; self.task = task }
    }

    /// A queue job without a session file on this Mac: only markdown made of the queue's log.
    public struct PartialJob: Sendable {
        public var id: String
        /// Claude session id, if any: a full dump of it makes this one unnecessary.
        public var session: String?
        public var task: String?
        public var started: Date
        public var snapshot: TaskSnapshot

        public init(id: String, session: String?, task: String?, started: Date, snapshot: TaskSnapshot) {
            self.id = id; self.session = session; self.task = task; self.started = started; self.snapshot = snapshot
        }
    }

    public struct Failure: Equatable, Sendable {
        /// Session or job id; empty = not about one session.
        public var id: String
        public var message: String
    }

    public struct Outcome: Equatable, Sendable {
        public var written = 0
        public var skipped = 0
        /// A dump that moved and changed is counted in both.
        public var moved = 0
        public var errors: [Failure] = []
        public var cancelled = false
    }

    /// Throws when the folder can't be used or another export of the project is running.
    /// `force` writes everything again whatever the sizes and dates are.
    public static func run(project: URL, name: String, sessions: [Session], jobs: [PartialJob] = [], force: Bool = false,
                           redactor: Redactor = Redactor(), now: Date = Date(),
                           isCancelled: () -> Bool = { Task.isCancelled },
                           progress: ((_ done: Int, _ total: Int) -> Void)? = nil) throws -> Outcome {
        let folder = try SessionDumpFolder.open(project: project)
        let lock = try folder.lock()
        defer { SessionDumpFolder.unlock(lock) }
        folder.removeTemps()
        var w = Writer(folder: folder, project: name, redactor: redactor, force: force,
                       stamp: SessionDumpPlan.stamp(now, "yyyyMMdd-HHmmss"), records: State.load(folder))
        var out = Outcome()
        func fail(_ id: String, _ e: Error) { out.errors.append(Failure(id: id, message: e.localizedDescription)) }

        let dumps = folder.dumps()
        let full = Set(dumps.filter(\.jsonl).compactMap { SessionDumpPlan.id(ofName: $0.name) })
        var known = full
        // Signatures come before copying: what is appended meanwhile goes into the next export.
        var sources: [SessionDumpPlan.Source] = []
        for s in SessionDumpPlan.latest(sessions) {
            if isCancelled() { out.cancelled = true; return out }
            do {
                guard let st = try SessionDumpFolder.info(s.info.path) else {
                    // The source is gone: the dump stays.
                    if full.contains(s.info.id) { out.skipped += 1 } else { fail(s.info.id, SessionDumpError("Файл сессии не найден")) }
                    continue
                }
                known.insert(s.info.id)
                guard st.st_mode & S_IFMT == S_IFREG else { throw SessionDumpError("Файл сессии — не обычный файл") }
                sources.append(.init(info: s.info, task: s.task, signature: SessionDumpFolder.signature(st),
                                     files: try SessionDumpFolder.tree(nested(s.info.path))))
            } catch { fail(s.info.id, error) }
        }

        var unsaved = 0
        func save() {
            guard unsaved > 0 else { return }
            do { try State.save(w.records, folder); unsaved = 0 } catch { fail("", error) }
        }
        let plan = SessionDumpPlan.make(sources, records: w.records, existing: dumps, force: force)
        var done = 0
        for (source, step) in zip(sources, plan) {
            if isCancelled() { out.cancelled = true; break }
            progress?(done, sources.count)
            done += 1
            do {
                let item = try step.get()
                if item.isSkip { out.skipped += 1; continue }
                if try w.move(item.place) { out.moved += 1 }
                try w.write(source, item.place)
                if item.change != .unchanged { out.written += 1 }
                unsaved += 1
                // The state is one file: not rewritten for each of hundreds of sessions.
                if unsaved >= 20 { save() }
            } catch { fail(source.info.id, error) }
        }
        for job in jobs where !out.cancelled && job.snapshot.partial && !(job.session.map(known.contains) ?? false) {
            if isCancelled() { out.cancelled = true; break }
            do {
                let place = try SessionDumpPlan.place(id: job.id, started: job.started, task: job.task,
                                                      dumps: dumps.filter { SessionDumpPlan.id(ofName: $0.name) == job.id })
                let moved = try w.move(place)
                if moved { out.moved += 1 }
                if try w.write(job, place) { out.written += 1 } else if !moved { out.skipped += 1 }
            } catch { fail(job.id, error) }
        }
        save()
        return out
    }

    /// What an export would write now: new and changed sessions and their size. Writes nothing, creates no folder.
    public struct Estimate: Equatable, Sendable {
        public var sessions = 0
        public var bytes: Int64 = 0
        public init(sessions: Int = 0, bytes: Int64 = 0) { self.sessions = sessions; self.bytes = bytes }
    }

    public static func estimate(project: URL, sessions: [Session]) -> Estimate {
        let owned = SessionDumpFolder.isOwned(project: project.path)
        let folder = SessionDumpFolder(root: project.path + "/" + SessionDumpFolder.name)
        var sources: [SessionDumpPlan.Source] = []
        for s in SessionDumpPlan.latest(sessions) {
            guard let st = try? SessionDumpFolder.info(s.info.path), st.st_mode & S_IFMT == S_IFREG else { continue }
            sources.append(.init(info: s.info, task: s.task, signature: SessionDumpFolder.signature(st),
                                 files: (try? SessionDumpFolder.tree(nested(s.info.path))) ?? [:]))
        }
        let plan = SessionDumpPlan.make(sources, records: owned ? State.load(folder) : [:], existing: owned ? folder.dumps() : [], force: false)
        var out = Estimate()
        for (source, step) in zip(sources, plan) {
            guard case .success(let item) = step, !item.isSkip else { continue }
            out.sessions += 1
            out.bytes += source.signature.size + source.files.values.reduce(0) { $0 + $1.size }
        }
        return out
    }

    /// Our `sessions/` has at least one dump (of the task, if given).
    public static func hasDumps(project: URL, task: String? = nil) -> Bool {
        guard SessionDumpFolder.isOwned(project: project.path) else { return false }
        let all = SessionDumpFolder(root: project.path + "/" + SessionDumpFolder.name).dumps()
        guard let task else { return !all.isEmpty }
        let folder = try? SessionDumpPlan.folder(task: task)
        return all.contains { $0.folder == folder }
    }

    /// The folder to show: the task's one when it has dumps, else `sessions/`.
    public static func folderURL(project: URL, task: String? = nil) -> URL {
        let root = project.appendingPathComponent(SessionDumpFolder.name, isDirectory: true)
        guard let task, hasDumps(project: project, task: task), let f = try? SessionDumpPlan.folder(task: task) else { return root }
        return root.appendingPathComponent(f, isDirectory: true)
    }

    /// `<id>/` next to `<id>.jsonl`.
    static func nested(_ path: String) -> String { (path as NSString).deletingPathExtension }

    enum State {
        static let file = ".state.json"

        /// Damaged = empty: dumps are found by id and written again.
        static func load(_ folder: SessionDumpFolder) -> [String: SessionDumpPlan.Record] {
            let path = folder.root + "/" + file
            guard SessionDumpFolder.kind(path) == S_IFREG, let d = FileManager.default.contents(atPath: path) else { return [:] }
            return (try? JSONDecoder().decode([String: SessionDumpPlan.Record].self, from: d)) ?? [:]
        }

        static func save(_ records: [String: SessionDumpPlan.Record], _ folder: SessionDumpFolder) throws {
            try replace(folder, file, with: try JSONEncoder().encode(records))
        }
    }

    fileprivate static func replace(_ folder: SessionDumpFolder, _ rel: String, with data: Data) throws {
        let tmp = folder.tempPath()
        defer { unlink(tmp) }
        try SessionDumpFolder.write(data, to: tmp)
        try SessionDumpFolder.posix(rename(tmp, try folder.file(rel)), rel)
    }
}

private struct Writer {
    let folder: SessionDumpFolder
    let project: String
    let redactor: Redactor
    let force: Bool
    let stamp: String
    var records: [String: SessionDumpPlan.Record]

    // MARK: - Sessions

    mutating func write(_ s: SessionDumpPlan.Source, _ place: SessionDumpPlan.Place) throws {
        let id = s.info.id, base = place.folder + "/" + place.name
        let old = force ? nil : records[id]
        // Until everything is written, the session counts as changed.
        records[id] = nil
        if try needsCopy(base + ".jsonl", same: old?.source == s.signature) {
            let md = try folder.file(base + ".md"), jsonl = try folder.file(base + ".jsonl")
            try copy(s.info.path, to: base + ".jsonl") {
                let free = try freeName(base, [".md", ".jsonl"])
                for (path, ext) in [(md, ".md"), (jsonl, ".jsonl")] where try SessionDumpFolder.info(path) != nil {
                    try rename(path, exclusively: free + ext)
                }
            }
        }
        // Of the copy, so that both tell the same.
        let messages = try SessionLog.conversation(path: try folder.file(base + ".jsonl"))
        try SessionDump.replace(folder, base + ".md", with: Data(markdown(s, messages).utf8))

        var done: [String: FileSignature] = [:]
        for (rel, signature) in s.files.sorted(by: { $0.key < $1.key }) {
            let from = SessionDump.nested(s.info.path) + "/" + rel, to = base + "/" + rel
            guard try SessionDumpFolder.info(from) != nil else { continue }
            if try needsCopy(to, same: old?.files[rel] == signature) {
                let path = try folder.file(to)
                try copy(from, to: to) {
                    if try SessionDumpFolder.info(path) != nil { try rename(path, exclusively: try freeName(to, [""])) }
                }
            }
            done[rel] = signature
        }
        records[id] = .init(source: s.signature, files: done)
    }

    private func needsCopy(_ rel: String, same: Bool) throws -> Bool {
        let path = try folder.file(rel)
        return try !same || SessionDumpFolder.info(path) == nil
    }

    /// Clone (a plain copy on another volume) → temporary file → rename. `keepOld` moves the previous copy away
    /// when the source is not its continuation; also when there is no copy to compare with.
    private func copy(_ source: String, to rel: String, keepOld: () throws -> Void) throws {
        let tmp = folder.tempPath()
        defer { unlink(tmp) }
        try SessionDumpFolder.posix(copyfile(source, tmp, nil, copyfile_flags_t(COPYFILE_CLONE)), source)
        guard SessionDumpFolder.kind(tmp) == S_IFREG else { throw SessionDumpError("Не обычный файл: \(source)") }
        let path = try folder.file(rel)
        if try SessionDumpFolder.info(path) == nil || !Self.isPrefix(path, of: tmp) {
            try keepOld()
        }
        try SessionDumpFolder.posix(Darwin.rename(tmp, path), rel)
    }

    /// By 1 MB: a session may be over 100 MB.
    static func isPrefix(_ a: String, of b: String) throws -> Bool {
        func open(_ p: String) throws -> FileHandle {
            let fd = Darwin.open(p, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw SessionDumpFolder.failure(p) }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        let x = try open(a), y = try open(b)
        while true {
            let same: Bool? = try autoreleasepool {
                guard let p = try x.read(upToCount: 1 << 20), !p.isEmpty else { return nil }
                return try y.read(upToCount: p.count) == p
            }
            guard let same else { return true }
            if !same { return false }
        }
    }

    // MARK: - Moving

    /// All parts of the dump, its `.old-…` copies too. An interrupted move is finished by the next export.
    func move(_ place: SessionDumpPlan.Place) throws -> Bool {
        for from in place.moveFrom {
            let source = try folder.directory(from), target = try folder.directory(place.folder)
            let items = try FileManager.default.contentsOfDirectory(atPath: source)
            // The main parts go last: by them the rest is found.
            let parts = items.filter { $0.hasPrefix(place.name + ".old-") }.sorted()
                + [place.name, place.name + ".jsonl", place.name + ".md"].filter(items.contains)
            for p in parts where try SessionDumpFolder.info(target + "/" + p) != nil {
                throw SessionDumpError("Переезд: имя занято — sessions/\(place.folder)/\(p)")
            }
            for p in parts { try rename(source + "/" + p, exclusively: target + "/" + p) }
            rmdir(source)
        }
        return !place.moveFrom.isEmpty
    }

    private func rename(_ from: String, exclusively to: String) throws {
        try SessionDumpFolder.posix(renamex_np(from, to, UInt32(RENAME_EXCL)), to)
    }

    /// Absolute path of `<rel>.old-<date>`, free with each of the extensions.
    private func freeName(_ rel: String, _ extensions: [String]) throws -> String {
        let base = folder.root + "/" + rel + ".old-" + stamp
        var name = base, n = 2
        while try extensions.contains(where: { try SessionDumpFolder.info(name + $0) != nil }) {
            name = base + "-\(n)"
            n += 1
        }
        return name
    }

    // MARK: - Text

    private static let separator = "\n\n---\n\n"

    private func line(_ s: String) -> String {
        redactor.clean(s.split(whereSeparator: \.isNewline).joined(separator: " ")).text
    }

    /// Each message is cleaned alone: an unclosed key in one doesn't eat the next ones.
    private func body(_ messages: [SessionMessage]) -> String {
        messages.map { "## " + ($0.role == .user ? "Пользователь" : "Агент") + "\n\n" + redactor.clean($0.text).text }
            .joined(separator: "\n\n")
    }

    private func head(_ title: String, _ facts: [(String, String)]) -> String {
        "# \(line(title))\n\n" + facts.map { "- \($0.0): \(line($0.1))" }.joined(separator: "\n")
    }

    private func markdown(_ s: SessionDumpPlan.Source, _ messages: [SessionMessage]) -> String {
        let i = s.info, date = "yyyy-MM-dd HH:mm"
        let title = [i.title, i.firstPrompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""].first { !$0.isEmpty }
        return head(title ?? "Сессия", [
            ("Сессия", i.id), ("Задача", s.task ?? "нет"), ("Проект", project),
            ("Начата", SessionDumpPlan.stamp(i.started, date)), ("Обновлена", SessionDumpPlan.stamp(i.updated, date)),
            ("Ходы", String(i.turns)),
        ]) + Self.separator + body(messages) + "\n"
    }

    // MARK: - Jobs without a session file

    /// false = nothing changed.
    func write(_ job: SessionDump.PartialJob, _ place: SessionDumpPlan.Place) throws -> Bool {
        let t = job.snapshot, rel = place.folder + "/" + place.name
        var text = head(t.title, [
            ("Дамп", "неполный — файла сессии нет, только журнал очереди"), ("Запуск", job.id),
            ("Задача", job.task ?? "нет"), ("Проект", project),
            ("Начат", SessionDumpPlan.stamp(job.started, "yyyy-MM-dd HH:mm")),
            ("О запуске", t.facts.filter { !$0.isEmpty }.joined(separator: " · ")),
        ]) + Self.separator + body(t.messages)
        if !t.review.isEmpty { text += "\n\n## Ревью\n\n" + redactor.clean(t.review).text }
        text += "\n"
        let path = try folder.file(rel + ".md")
        if try SessionDumpFolder.info(path) != nil {
            let old = String(decoding: try Data(contentsOf: URL(fileURLWithPath: path)), as: UTF8.self)
            if old == text, !force { return false }
            // The queue keeps only the end of a long log after a restart.
            if !Self.talk(text).hasPrefix(Self.talk(old)) {
                try rename(path, exclusively: try freeName(rel, [".md"]) + ".md")
            }
        }
        try SessionDump.replace(folder, rel + ".md", with: Data(text.utf8))
        return true
    }

    /// Without the head: its facts change, the conversation only grows.
    private static func talk(_ s: String) -> String {
        guard let r = s.range(of: separator) else { return s }
        return s[r.upperBound...].trimmingCharacters(in: .newlines)
    }
}
