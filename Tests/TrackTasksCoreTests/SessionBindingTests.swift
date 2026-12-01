import Foundation
import Testing
@testable import TrackTasksCore

@Suite("Привязка сессии к проекту и задаче")
struct SessionBindingTests {
    static func item(_ dir: String, _ name: String) -> TaskItem {
        TaskItem(url: URL(fileURLWithPath: "/p/app/tasks/\(dir)\(name)"), title: name, status: .todo,
                 priority: .medium, created: "2026-11-25", completed: "", body: "")
    }

    static let app: Project = {
        var p = Project(url: URL(fileURLWithPath: "/p/app"), folderName: "app", category: "", displayName: "app",
                        stack: [], status: .active, updated: "", summary: "", aboutBody: "", hasAbout: true,
                        tasks: [item("", "a.md"), item("", "b.md"), item("", "c.md")])
        p.drafts = [item("drafts/", "d.md")]
        p.archive = [item("archive/", "z.md")]
        return p
    }()

    static func session(cwd: String = "/p/app", taskFile: String? = nil) -> ClaudeSessionInfo {
        ClaudeSessionInfo(id: "s1", path: "/x/s1.jsonl", cwd: cwd, title: "", firstPrompt: "",
                          started: Date(timeIntervalSince1970: 0), updated: Date(timeIntervalSince1970: 0),
                          turns: 1, taskFile: taskFile)
    }

    static func resolve(_ s: ClaudeSessionInfo, links: [String: String] = [:], queue: [String: String] = [:]) -> SessionBinding {
        SessionBinding.resolve(s, projects: ["/p/app": app], worktreesRoot: "/wt", manual: links, queue: queue)
    }

    @Test("Ручная привязка важнее очереди, очередь важнее запроса")
    func priority() {
        let s = Self.session(taskFile: "c.md")
        let all = Self.resolve(s, links: ["s1": "/p/app/tasks/a.md"], queue: ["s1": "/p/app/tasks/b.md"])
        #expect(all.task?.fileName == "a.md" && all.manual)
        let queued = Self.resolve(s, queue: ["s1": "/p/app/tasks/b.md"])
        #expect(queued.task?.fileName == "b.md" && !queued.manual)
        let prompt = Self.resolve(s)
        #expect(prompt.task?.fileName == "c.md" && !prompt.manual)
    }

    @Test("Привязка к несуществующей задаче пропускается; черновик и архив считаются задачами")
    func missing() {
        let s = Self.session(taskFile: "c.md")
        let r = Self.resolve(s, links: ["s1": "/p/app/tasks/nope.md"], queue: ["s1": "/p/app/tasks/nope2.md"])
        #expect(r.task?.fileName == "c.md" && !r.manual)
        #expect(Self.resolve(Self.session(taskFile: "nope.md")).task == nil)
        #expect(Self.resolve(s, queue: ["s1": "/p/app/tasks/drafts/d.md"]).task?.fileName == "d.md")
        #expect(Self.resolve(s, links: ["s1": "/p/app/tasks/z.md"]).task?.fileName == "z.md")
    }

    @Test("Сессия из worktree — в основной проект, вне проектов — ни в какой")
    func project() {
        let wt = Self.session(cwd: "/wt/p__app/abc123", taskFile: "a.md")
        let r = Self.resolve(wt)
        #expect(r.project?.id == "/p/app" && r.task?.fileName == "a.md")
        let out = Self.resolve(Self.session(cwd: "/elsewhere", taskFile: "a.md"), links: ["s1": "/p/app/tasks/a.md"])
        #expect(out.project == nil && out.task == nil && !out.manual)
    }
}
