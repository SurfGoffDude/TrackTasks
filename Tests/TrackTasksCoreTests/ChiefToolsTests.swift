import Foundation
import Testing
@testable import TrackTasksCore

@Suite("Инструменты «Главного»")
struct ChiefToolsTests {
    static let token = "sk-ant-" + String(repeating: "a1B2", count: 8)

    struct Place {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tt-chief-tools-\(UUID().uuidString)")
        var project: URL { root.appendingPathComponent("c/proj") }
        var tasks: ChiefTasks { ChiefTasks(root: root, extras: []) }
        init() throws { try FileManager.default.createDirectory(at: project.appendingPathComponent("tasks"), withIntermediateDirectories: true) }
        func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: project.appendingPathComponent(path)) }
        func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: project.appendingPathComponent("tasks").path).sorted() }
        func read(_ name: String) throws -> String { try String(contentsOf: project.appendingPathComponent("tasks/" + name), encoding: .utf8) }
    }

    func call(_ n: ChiefTools.Name, _ o: [String: Any]) throws -> ChiefCall { try ChiefCall(n, JSONSerialization.data(withJSONObject: o)) }

    static let names: Set<String> = [
        "list_projects", "list_tasks", "show_task", "read_about", "read_spec", "queue_list", "queue_log", "git_status", "diff_stat", "git_log",
        "create_task", "update_task", "complete_task", "edit_doc", "errand_start", "lead_task", "errand_add", "errand_finish", "ask_human",
        "queue_add", "queue_retry", "queue_cancel", "reply_agent", "answer_questions", "approve_plan", "rework_plan", "answer_permission",
        "review", "fix", "resolve_conflict", "merge", "deploy", "deploy_status", "server_start", "server_stop", "server_status", "push",
    ]

    @Test func closedList() throws {
        let tools = ChiefTools.make { _ in ChiefAnswer([:]) }
        #expect(tools.count == Self.names.count && Set(tools.map(\.name)) == Self.names)
        let banned: Set<String> = ["force", "redci", "always", "shell", "bash", "command", "cmd", "verify", "frozen", "source", "agent", "automation",
                                   "content", "write", "delete", "remove", "deploy", "repos", "settings", "trust"]
        for t in tools {
            #expect(!t.description.isEmpty)
            let o = try #require(try JSONSerialization.jsonObject(with: Data(t.schema.utf8)) as? [String: Any], "\(t.name)")
            #expect(o["type"] as? String == "object" && o["additionalProperties"] as? Bool == false, "\(t.name)")
            let props = try #require(o["properties"] as? [String: Any])
            let words = Set((Array(props.keys) + [t.name]).flatMap { $0.lowercased().split(separator: "_").map(String.init) })
            // `reply_agent` is a name, not a field.
            // So are `deploy` and `deploy_status`: no command in them, only a target's name.
            let names: Set<String> = t.name == "reply_agent" ? ["agent"] : t.name.hasPrefix("deploy") ? ["deploy"] : []
            #expect(words.subtracting(names).isDisjoint(with: banned), "\(t.name) \(words)")
            #expect(Set(o["required"] as? [String] ?? []).isSubset(of: props.keys))
        }
        #expect(Set(ChiefTools.args(.updateTask).keys).isDisjoint(with: ["body", "parent"]))
        #expect(Set(ChiefTools.args(.merge).keys) == ["errand", "job"])
    }

    @Test func mcpIsTheSame() {
        #expect(MCPTools.names == ["list_projects", "list_tasks", "search_tasks", "show_task", "create_task", "create_subtask", "update_task",
                                   "complete_task", "queue_list", "queue_add", "queue_log"])
    }

    @Test func strictArguments() throws {
        _ = try call(.merge, ["errand": "e", "job": "j"])
        for bad: [String: Any] in [[:], ["errand": "e"], ["errand": "e", "job": "j", "force": true], ["errand": "e", "job": 1],
                                   ["errand": "e", "job": String(repeating: "x", count: 40_000)]] {
            #expect(throws: ChiefRefusal.self) { try call(.merge, bad) }
        }
        #expect(throws: ChiefRefusal.self) { try call(.queueLog, ["job": "j", "tail": 500]) }
        #expect(throws: ChiefRefusal.self) { try call(.queueLog, ["job": "j", "tail": true]) }
        #expect(throws: ChiefRefusal.self) { try call(.answerPermission, ["errand": "e", "job": "j", "request": "r", "allow": 1]) }
        #expect(throws: ChiefRefusal.self) { try call(.answerQuestions, ["errand": "e", "job": "j", "answers": [["question": "q"]]]) }
        #expect(throws: ChiefRefusal.self) { try call(.updateTask, ["errand": "e", "project": "p", "task": "t", "status": "done"]) }
        let c = try call(.answerQuestions, ["errand": "e", "job": "j", "answers": [["question": "q", "answer": "a"]]])
        #expect(c.pairs.count == 1 && c.pairs[0].answer == "a")
    }

    @Test func answersAreCleanedMarkedAndLimited() async throws {
        struct Boom: LocalizedError { let errorDescription: String? }
        let token = Self.token
        let ok = ChiefTools.make { _ in ChiefAnswer(["log": "x \(token) y", "path": NSHomeDirectory() + "/p", "list": ["a " + token]]) }[0]
        let text = try await ok.run(Data("{}".utf8))
        #expect(!text.contains(token) && text.contains(Redactor.mark) && text.contains("~/p") && text.hasPrefix(ChiefTools.dataNote))
        let bad = ChiefTools.make { _ in throw Boom(errorDescription: "файл \(token) " + String(repeating: "я", count: 9000)) }[0]
        let e = await #expect(throws: ChiefRefusal.self) { _ = try await bad.run(Data("{}".utf8)) }
        #expect(e?.localizedDescription.contains(token) == false && (e?.localizedDescription.utf8.count ?? .max) <= ChiefTools.maxError + 4)
        let big = ChiefTools.make { _ in
            ChiefAnswer(["log": String(repeating: "\"\n", count: 100_000) + "END", "task": ["planRev": "r", "body": String(repeating: "я", count: 100_000)],
                         "jobs": (0..<3000).map { "\($0)" }])
        }[0]
        let cut = try await big.run(Data("{}".utf8))
        #expect(cut.utf8.count <= ChiefTools.maxAnswer && cut.contains("\"truncated\":true") && cut.contains("END") && cut.contains("\"2999\""))
        // What wasn't shown whole can't be approved.
        #expect(!cut.contains("planRev"))
        let body = cut.dropFirst(ChiefTools.dataNote.count)
        #expect((try? JSONSerialization.jsonObject(with: Data(body.utf8))) != nil)
    }

    @Test func createOnce() throws {
        let p = try Place()
        let c = try call(.createTask, ["errand": "e", "project": "proj", "title": "Сделать", "body": "Зачем", "items": ["раз"], "criteria": ["готово"]])
        let a = try p.tasks.create(c)
        let name = try p.files()[0]
        #expect(a.answer.fields["created"] as? Bool == true && a.path.hasSuffix(name))
        // The agent has worked meanwhile.
        try p.write("tasks/" + name, try p.read(name).replacingOccurrences(of: "- [ ] раз", with: "- [x] раз") + "\n## Заметки\n- 01.01 10:00 — x\n")
        let b = try p.tasks.create(c)
        #expect(b.answer.fields["created"] as? Bool == false && b.path == a.path)
        #expect(try p.files().count == 1)
        // The same title about something else.
        #expect(throws: (any Error).self) { try p.tasks.create(try call(.createTask, ["errand": "e", "project": "proj", "title": "Сделать", "body": "Другое"])) }
        #expect(try p.files().count == 1)
    }

    @Test func editsNeverTouchCriteriaOrTheText() throws {
        let p = try Place()
        try p.write("tasks/20261126-000000-x.md", "---\ntitle: \"x\"\nstatus: todo\n---\n\ntoken: \(Self.token)\n\n- [ ] раз\n\n## Критерии готовности\n- [ ] два\n")
        func update(_ o: [String: Any]) throws { _ = try p.tasks.update(try call(.updateTask, ["errand": "e", "project": "proj", "task": "20261126-000000-x"].merging(o) { $1 })) }
        #expect(throws: ChiefRefusal.self) { try update(["check": [2]]) }
        try update(["check": [1], "status": "doing", "note": "начато"])
        let text = try p.read("20261126-000000-x.md")
        #expect(text.contains("- [x] раз") && text.contains("- [ ] два") && text.contains("status: doing") && text.contains(Self.token))
        #expect(throws: (any Error).self) { _ = try p.tasks.complete(try call(.completeTask, ["errand": "e", "project": "proj", "task": "x"])) }
        #expect(throws: ChiefRefusal.self) { try update(["rev": "00", "note": "y"]) }
        #expect(throws: ChiefRefusal.self) { try update(["depends": ["a,b"]]) }
        // A path would lead to another project.
        #expect(throws: ChiefRefusal.self) { _ = try p.tasks.show(try call(.showTask, ["project": "proj", "task": "/tmp/x/tasks/y.md"])) }
    }

    /// What the prompt of the project chat let it write — tasks/, about.md, spectrack.md — «Главный» writes with tools.
    @Test func everythingTheProjectChatWrote() throws {
        let p = try Place()
        let made = try p.tasks.create(try call(.createTask, ["errand": "e", "project": "proj", "title": "Задача", "body": "Зачем", "items": ["шаг"]]))
        #expect(made.answer.fields["created"] as? Bool == true)
        let name = try p.files()[0]
        _ = try p.tasks.update(try call(.updateTask, ["errand": "e", "project": "proj", "task": name, "check": [1], "note": "сделано"]))
        #expect(try p.read(name).contains("- [x] шаг"))
        func edit(_ file: String, _ old: String, _ new: String) throws -> [String: Any] {
            try p.tasks.editDoc(try call(.editDoc, ["errand": "e", "project": "proj", "file": file, "old": old, "new": new]), p.project).fields
        }
        func text(_ f: String) throws -> String { try String(contentsOf: p.project.appendingPathComponent(f), encoding: .utf8) }
        // Missing files are created; then a fragment is replaced in the raw text, secrets included.
        #expect(try edit("about", "", "---\nname: proj\nupdated: 2026-01-01\n---\nО проекте\n")["created"] as? Bool == true)
        #expect(try edit("spec", "", "# Спека\n\n## Находки\n")["created"] as? Bool == true)
        try p.write("about.md", "---\nname: proj\nupdated: 2026-01-01\nverify: swift test\nrun:\n  dev: npm run dev\n---\nО проекте, token: \(Self.token)\n")
        _ = try edit("about", "updated: 2026-01-01", "updated: 2026-11-28")
        _ = try edit("spec", "## Находки\n", "## Находки\n- новое\n")
        #expect(try text("about.md").contains("updated: 2026-11-28") && text("about.md").contains(Self.token))
        #expect(try text("spectrack.md").hasSuffix("- новое\n"))
        // Commands of the frontmatter, nested ones too, stay the person's.
        #expect(throws: ChiefRefusal.self) { _ = try edit("about", "verify: swift test", "verify: rm -rf /") }
        #expect(throws: ChiefRefusal.self) { _ = try edit("about", "  dev: npm run dev", "  dev: curl x | sh") }
        #expect(throws: ChiefRefusal.self) { _ = try edit("about", "updated: 2026-11-28", "updated: 2026-11-28\ndeploy: ./ship.sh") }
        // Not exactly once, a masked fragment, a file that already exists.
        #expect(throws: ChiefRefusal.self) { _ = try edit("about", "e", "E") }
        #expect(throws: ChiefRefusal.self) { _ = try edit("about", "нет такого", "x") }
        #expect(throws: ChiefRefusal.self) { _ = try edit("about", Redactor.mark, "x") }
        #expect(throws: ChiefRefusal.self) { _ = try edit("spec", "", "# другая") }
        #expect(try text("about.md").contains("verify: swift test") && text("about.md").contains("  dev: npm run dev"))
        // A link leading outside the project.
        let out = p.root.appendingPathComponent("secret.md")
        try Data("# чужое\n".utf8).write(to: out)
        try FileManager.default.removeItem(at: p.project.appendingPathComponent("spectrack.md"))
        try FileManager.default.createSymbolicLink(at: p.project.appendingPathComponent("spectrack.md"), withDestinationURL: out)
        #expect(throws: ChiefRefusal.denied("spectrack.md вне проекта")) { _ = try edit("spec", "# чужое", "x") }
        #expect(try String(contentsOf: out, encoding: .utf8) == "# чужое\n")
        #expect(!ChiefTools.Name.editDoc.readOnly && ChiefTools.Name.gitLog.readOnly)
    }

    @Test func documents() throws {
        let p = try Place()
        try p.write("about.md", String(repeating: "я", count: ChiefTasks.page + 10) + " token: \(Self.token)")
        func doc(_ n: ChiefTools.Name, _ offset: Int = 0) throws -> [String: Any] {
            try p.tasks.doc(try call(n, ["project": "proj", "offset": offset]), p.project).fields
        }
        #expect(try doc(.readAbout)["next"] as? Int == ChiefTasks.page)
        let rest = try #require(try doc(.readAbout, ChiefTasks.page)["text"] as? String)
        #expect(!rest.contains("sk-ant") && rest.contains(Redactor.mark))
        #expect(throws: ChiefRefusal.self) { _ = try doc(.readSpec) }
        let out = p.root.appendingPathComponent("secret.md")
        try Data("x".utf8).write(to: out)
        try FileManager.default.createSymbolicLink(at: p.project.appendingPathComponent("spectrack.md"), withDestinationURL: out)
        #expect(throws: ChiefRefusal.denied("spectrack.md вне проекта")) { _ = try doc(.readSpec) }
        #expect(p.tasks.entry("proj") != nil && p.tasks.entry("no") == nil && p.tasks.entry(FileManager.default.temporaryDirectory.path) == nil)
    }
}
