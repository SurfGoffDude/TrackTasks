import Foundation
import Testing
@testable import TrackTasksCore

@Suite struct SessionDumpTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tt-dump-\(UUID().uuidString)")
    var project: URL { root.appendingPathComponent("App") }
    var source: URL { root.appendingPathComponent("claude/p") }
    var out: URL { project.appendingPathComponent("sessions") }
    let fm = FileManager.default
    static let started = Date(timeIntervalSince1970: 1_790_000_000)

    init() throws {
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
    }

    static func line(_ text: String, _ role: String = "user") -> String {
        #"{"type":"\#(role)","message":{"content":[{"type":"text","text":"\#(text)"}]}}"# + "\n"
    }

    func path(_ id: String) -> URL { source.appendingPathComponent(id + ".jsonl") }

    @discardableResult
    func put(_ id: String, _ text: String) throws -> SessionDump.Session {
        try text.write(to: path(id), atomically: true, encoding: .utf8)
        return session(id)
    }

    func session(_ id: String, task: String? = nil) -> SessionDump.Session {
        .init(ClaudeSessionInfo(id: id, path: path(id).path, cwd: project.path, title: "Заголовок", firstPrompt: "",
                                started: Self.started, updated: Self.started, turns: 1, taskFile: nil), task: task)
    }

    @discardableResult
    func run(_ s: [SessionDump.Session], jobs: [SessionDump.PartialJob] = [], force: Bool = false,
             isCancelled: () -> Bool = { false }) throws -> SessionDump.Outcome {
        try SessionDump.run(project: project, name: "App", sessions: s, jobs: jobs, force: force,
                            redactor: Redactor(home: "/Users/ivan"), isCancelled: isCancelled)
    }

    /// Regular files of dumps, by path inside `sessions/`.
    func files() throws -> [String] {
        try SessionDumpFolder.tree(out.path).keys.filter { !$0.hasPrefix(".") }.sorted()
    }

    func name(_ id: String) -> String { SessionDumpPlan.stamp(Self.started, "yyyy-MM-dd-HHmm") + "-" + id }
    func read(_ rel: String) throws -> String { try String(contentsOf: out.appendingPathComponent(rel), encoding: .utf8) }

    @Test func layoutAndRepeat() throws {
        try put("a", Self.line("раз"))
        try put("b", Self.line("два"))
        let nested = source.appendingPathComponent("a/subagents")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try "x".write(to: nested.appendingPathComponent("s.jsonl"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: nested.appendingPathComponent("link"), withDestinationURL: path("b"))
        let all = [session("a", task: "t1.md"), session("b")]

        #expect(try run(all) == .init(written: 2))
        let expected = ["chats/\(name("b")).jsonl", "chats/\(name("b")).md", "t1/\(name("a")).jsonl",
                        "t1/\(name("a")).md", "t1/\(name("a"))/subagents/s.jsonl"]
        #expect(try files() == expected)
        let before = try SessionDumpFolder.tree(out.path)
        #expect(try run(all) == .init(skipped: 2))
        #expect(try SessionDumpFolder.tree(out.path) == before)

        // A nested file counts; a lost state makes no duplicates.
        try "xy".write(to: nested.appendingPathComponent("s.jsonl"), atomically: true, encoding: .utf8)
        #expect(try run(all) == .init(written: 1, skipped: 1))
        #expect(try read("t1/\(name("a"))/subagents/s.jsonl") == "xy")
        try fm.removeItem(at: out.appendingPathComponent(".state.json"))
        #expect(try run(all) == .init(written: 2))
        #expect(try files() == expected)
        // A lost part is restored.
        try fm.removeItem(at: out.appendingPathComponent("chats/\(name("b")).md"))
        #expect(try run(all) == .init(written: 1, skipped: 1))
        #expect(try files() == expected)
    }

    @Test func forceRewritesAndKeepsTheBroken() throws {
        let s = try put("a", Self.line("раз"))
        try run([s])
        #expect(try run([s], force: true) == .init(written: 1))
        #expect(try files().count == 2)
        let jsonl = "chats/\(name("a")).jsonl"
        try "испорчен".write(to: out.appendingPathComponent(jsonl), atomically: true, encoding: .utf8)
        #expect(try run([s]) == .init(skipped: 1))
        #expect(try run([s], force: true) == .init(written: 1))
        #expect(try read(jsonl) == Self.line("раз"))
        let old = try files().filter { $0.contains(".old-") }
        #expect(old.count == 2)
        #expect(try read(#require(old.first { $0.hasSuffix(".jsonl") })) == "испорчен")
    }

    @Test func appendedIncludingUnfinishedLine() throws {
        let whole = Self.line("раз") + Self.line("ответ", "assistant")
        let s = try put("a", String(whole.dropLast(20)))
        #expect(try run([s]) == .init(written: 1))
        #expect(try !read("chats/\(name("a")).md").contains("ответ"))
        try put("a", whole)
        #expect(try run([s]) == .init(written: 1))
        #expect(try read("chats/\(name("a")).md").contains("ответ"))
        #expect(try files().count == 2)
    }

    @Test func shortenedAndReplacedSources() throws {
        let s = try put("a", Self.line("раз") + Self.line("два"))
        try run([s])
        try put("a", Self.line("раз"))
        #expect(try run([s]) == .init(written: 1))
        #expect(try read("chats/\(name("a")).jsonl") == Self.line("раз"))
        #expect(try files().filter { $0.contains(".old-") }.count == 2)
        try put("a", Self.line("другое начало, и оно длиннее"))
        #expect(try run([s], force: true) == .init(written: 1))
        let old = try files().filter { $0.contains(".old-") && $0.hasSuffix(".jsonl") }
        #expect(try Set(old.map(read)) == [Self.line("раз") + Self.line("два"), Self.line("раз")])
        #expect(try run([s]) == .init(skipped: 1))
    }

    @Test func moves() throws {
        try put("a", Self.line("раз") + Self.line("два"))
        try run([session("a")])
        try put("a", Self.line("раз"))
        try run([session("a")])
        #expect(try run([session("a", task: "t.md")]) == .init(moved: 1))
        #expect(try files().count == 4 && files().allSatisfy { $0.hasPrefix("t/") })
        #expect(try read("t/\(name("a")).md").contains("- Задача: t.md"))
        #expect(!fm.fileExists(atPath: out.appendingPathComponent("chats").path))
        #expect(try run([session("a", task: "t.md")]) == .init(skipped: 1))

        // An occupied name is not overwritten.
        try fm.createDirectory(at: out.appendingPathComponent("z/\(name("a")).md"), withIntermediateDirectories: true)
        let r = try run([session("a", task: "z.md")])
        #expect(r.errors.map(\.id) == ["a"] && r.moved == 0)
        #expect(try files().allSatisfy { $0.hasPrefix("t/") })

        // An interrupted move is finished.
        let half = out.appendingPathComponent("t2")
        try fm.createDirectory(at: half, withIntermediateDirectories: true)
        try fm.moveItem(at: out.appendingPathComponent("t/\(name("a")).jsonl"), to: half.appendingPathComponent("\(name("a")).jsonl"))
        #expect(try run([session("a", task: "t2.md")]).moved == 1)
        #expect(try files().count == 4 && files().allSatisfy { $0.hasPrefix("t2/") })
    }

    @Test func deletedSourceKeepsTheDump() throws {
        let s = try put("a", Self.line("раз"))
        try run([s])
        let before = try files()
        try fm.removeItem(at: path("a"))
        #expect(try run([s]) == .init(skipped: 1))
        #expect(try run([], force: true) == .init())
        #expect(try files() == before)
    }

    @Test func oneFailureDoesNotStopTheRest() throws {
        try put("b", Self.line("два"))
        try fm.createDirectory(at: path("a"), withIntermediateDirectories: true)
        try put("c", Self.line("три"))
        let r = try run([session("a"), session("b"), session("c", task: "Chats.md"), session("../x", task: nil)])
        #expect(r.written == 1 && Set(r.errors.map(\.id)) == ["a", "c", "../x"])
        #expect(try files().allSatisfy { $0.contains(name("b")) })
    }

    @Test func cancelKeepsWhatIsDone() throws {
        for id in ["a", "b", "c"] { try put(id, Self.line(id)) }
        let all = ["a", "b", "c"].map { session($0) }
        // Three checks while looking at the sources, then one before each session.
        var checks = 0
        let r = try run(all) { checks += 1; return checks > 4 }
        #expect(r == .init(written: 1, cancelled: true))
        #expect(try run(all) == .init(written: 2, skipped: 1))
    }

    @Test func oneExportAtATime() throws {
        let s = try put("a", Self.line("раз"))
        try run([s])
        let fd = try SessionDumpFolder.open(project: project).lock()
        #expect(throws: SessionDumpError.self) { try run([s]) }
        SessionDumpFolder.unlock(fd)
        #expect(try run([s]) == .init(skipped: 1))
    }

    @Test func foreignFolderIsRefused() throws {
        let s = try put("a", Self.line("раз"))
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        try "код".write(to: out.appendingPathComponent("x.py"), atomically: true, encoding: .utf8)
        #expect(throws: SessionDumpError.self) { try run([s]) }
        #expect(try fm.contentsOfDirectory(atPath: out.path) == ["x.py"])
        #expect(try read("x.py") == "код" && !SessionDumpFolder.isOwned(project: project.path))

        // Empty is fine; a lost «*» is not.
        try fm.removeItem(at: out.appendingPathComponent("x.py"))
        try "".write(to: out.appendingPathComponent(".DS_Store"), atomically: true, encoding: .utf8)
        #expect(try run([s]) == .init(written: 1))
        #expect(SessionDumpFolder.isOwned(project: project.path))
        let before = try files()
        for ignore in ["x\n", "*\n!chats/\n"] {
            try ignore.write(to: out.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            #expect(throws: SessionDumpError.self) { try run([s], force: true) }
        }
        #expect(try files() == before)
    }

    @Test func symlinksAreRefused() throws {
        let s = try put("a", Self.line("раз"))
        let away = root.appendingPathComponent("away")
        try fm.createDirectory(at: away, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: out, withDestinationURL: away)
        #expect(throws: SessionDumpError.self) { try run([s]) }
        try fm.removeItem(at: out)

        try run([])
        try fm.createSymbolicLink(at: out.appendingPathComponent("chats"), withDestinationURL: away)
        #expect(try run([s]).errors.map(\.id) == ["a"])
        #expect(try fm.contentsOfDirectory(atPath: away.path).isEmpty)
        try fm.removeItem(at: out.appendingPathComponent("chats"))

        let victim = away.appendingPathComponent("v")
        try "цел".write(to: victim, atomically: true, encoding: .utf8)
        try fm.createDirectory(at: out.appendingPathComponent("chats"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: out.appendingPathComponent("chats/\(name("a")).md"), withDestinationURL: victim)
        #expect(try run([s]).errors.map(\.id) == ["a"])
        #expect(try String(contentsOf: victim, encoding: .utf8) == "цел")
        try fm.removeItem(at: out.appendingPathComponent(".gitignore"))
        try fm.createSymbolicLink(at: out.appendingPathComponent(".gitignore"), withDestinationURL: victim)
        #expect(throws: SessionDumpError.self) { try run([s]) }
    }

    @Test func gitStatusIsClean() throws {
        func git(_ args: String...) throws -> String {
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", project.path] + args
            p.standardOutput = pipe
            try p.run()
            let d = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            try #require(p.terminationStatus == 0)
            return String(decoding: d, as: UTF8.self)
        }
        _ = try git("init", "-q")
        try run([put("a", Self.line("раз"))])
        #expect(try git("status", "--porcelain", "-uall") == "")
        // What the safe `git init` does.
        _ = try git("add", "-A")
        #expect(try git("ls-files") == "")
    }

    @Test func markdownIsCleanedAndJSONLIsExact() throws {
        let key = "sk-ant-api03-" + String(repeating: "Ab1", count: 12)
        let s = try put("a", Self.line("ключ \(key) в /Users/ivan/x") + Self.line("понял", "assistant"))
        try run([s])
        let md = try read("chats/\(name("a")).md")
        #expect(!md.contains(key) && md.contains(Redactor.mark) && md.contains("~/x"))
        #expect(md.contains("- Сессия: a") && md.contains("- Проект: App") && md.contains("- Ходы: 1"))
        #expect(md.contains("## Агент\n\nпонял"))
        #expect(try Data(contentsOf: out.appendingPathComponent("chats/\(name("a")).jsonl")) == Data(contentsOf: path("a")))
    }

    @Test func partialJobs() throws {
        func job(_ log: String, review: String = "", session: String? = nil, task: String? = "t.md") -> SessionDump.PartialJob {
            .init(id: "J-1", session: session, task: task, started: Self.started,
                  snapshot: TaskSnapshot(title: "Т", project: "App", facts: ["Codex"],
                                         messages: [.init(.user, "сделай"), .init(.agent, log)], review: review, partial: true))
        }
        let file = "t/\(name("J-1")).md"
        #expect(try run([], jobs: [job("один")]) == .init(written: 1))
        #expect(try files() == [file] && read(file).contains("неполный"))
        #expect(try run([], jobs: [job("один")]) == .init(skipped: 1))
        #expect(try run([], jobs: [job("один два", review: "ок")]) == .init(written: 1))
        #expect(try files() == [file])
        // The beginning of the log is gone: the previous dump stays.
        #expect(try run([], jobs: [job("два")]) == .init(written: 1))
        #expect(try files().count == 2)
        #expect(try run([], jobs: [job("два", task: nil)]).moved == 1)
        #expect(try files().allSatisfy { $0.hasPrefix("chats/") })

        // There is a full dump, even with its source deleted.
        try run([put("a", Self.line("раз"))])
        try fm.removeItem(at: path("a"))
        let before = try files()
        #expect(try run([], jobs: [job("новое", session: "a")]) == .init())
        #expect(try files() == before)
    }

    @Test func sameIDInTwoFolders() {
        var old = session("a"), new = session("a")
        old.info.path = "/z/a.jsonl"
        new.info.updated += 1
        #expect(SessionDumpPlan.latest([new, old]).map(\.info.path) == [new.info.path])
    }

    @Test func dumpsAreNotTasks() throws {
        let tasks = project.appendingPathComponent("tasks")
        try fm.createDirectory(at: tasks, withIntermediateDirectories: true)
        try "---\ntitle: \"Т\"\nstatus: todo\n---\n".write(to: tasks.appendingPathComponent("t.md"), atomically: true, encoding: .utf8)
        try put("a", Self.line("раз"))
        try run([session("a", task: "t.md")])
        #expect(Codec.tasks(in: tasks).map(\.fileName) == ["t.md"])
    }
}
