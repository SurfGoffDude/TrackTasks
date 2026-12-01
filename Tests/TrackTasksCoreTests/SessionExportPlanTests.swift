import Foundation
import Testing
@testable import TrackTasksCore

@Suite struct SessionExportPlanTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tt-expplan-\(UUID().uuidString)")
    var project: URL { root.appendingPathComponent("App") }
    static let started = Date(timeIntervalSince1970: 1_790_000_000)

    init() throws { try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true) }

    func info(_ id: String, cwd: String? = nil) -> ClaudeSessionInfo {
        ClaudeSessionInfo(id: id, path: root.appendingPathComponent(id + ".jsonl").path, cwd: cwd ?? project.path, title: "Т",
                          firstPrompt: "", started: Self.started, updated: Self.started, turns: 1, taskFile: nil)
    }

    func proj(_ url: URL, tasks: [String]) -> Project {
        Project(url: url, folderName: url.lastPathComponent, category: "c", displayName: url.lastPathComponent, stack: [],
                status: .active, updated: "", summary: "", aboutBody: "", hasAbout: false,
                tasks: tasks.map { TaskItem(url: url.appendingPathComponent("tasks/" + $0), title: $0, status: .todo, priority: .medium,
                                            created: "", completed: "", body: "") })
    }

    @Test func selectByScope() {
        let all = [SessionDump.Session(info("a"), task: "t1.md"), .init(info("b"), task: "t1.md"), .init(info("c"), task: "t2.md"), .init(info("d"), task: nil)]
        #expect(SessionExportPlan.select(all, .project).count == 4)
        #expect(SessionExportPlan.select(all, .task("t1.md")).map(\.info.id) == ["a", "b"])
        #expect(SessionExportPlan.select(all, .session("d")).map(\.info.id) == ["d"])
        let snap = TaskSnapshot(title: "", project: "", facts: [], messages: [], partial: true)
        let jobs = [SessionDump.PartialJob(id: "j1", session: nil, task: "t1.md", started: Self.started, snapshot: snap),
                    .init(id: "j2", session: nil, task: nil, started: Self.started, snapshot: snap)]
        #expect(SessionExportPlan.select(jobs, .project).count == 2)
        #expect(SessionExportPlan.select(jobs, .task("t1.md")).map(\.id) == ["j1"])
        #expect(SessionExportPlan.select(jobs, .session("x")).isEmpty)
    }

    @Test func sessionsOfProjectWithTheirTasks() {
        let other = root.appendingPathComponent("Other")
        let app = proj(project, tasks: ["t1.md", "t2.md"])
        let projects = [app.id: app, other.path: proj(other, tasks: [])]
        let all = [info("a"), info("b"), info("c"), info("z", cwd: other.path)]
        let s = SessionExportPlan.sessions(of: app, in: all, projects: projects, worktreesRoot: root.appendingPathComponent("wt").path,
                                           manual: ["b": app.tasks[1].id], queue: ["a": app.tasks[0].id])
        #expect(Dictionary(uniqueKeysWithValues: s.map { ($0.info.id, $0.task ?? "-") }) == ["a": "t1.md", "b": "t2.md", "c": "-"])
    }

    @Test func estimateAndOpenHelpers() throws {
        let path = root.appendingPathComponent("a.jsonl")
        try (#"{"type":"user","message":{"content":[{"type":"text","text":"раз"}]}}"# + "\n").write(to: path, atomically: true, encoding: .utf8)
        let s = [SessionDump.Session(info("a"), task: "t1.md")]
        let size = Int64(try Data(contentsOf: path).count)
        #expect(SessionDump.estimate(project: project, sessions: s) == .init(sessions: 1, bytes: size))
        #expect(!FileManager.default.fileExists(atPath: project.appendingPathComponent("sessions").path))
        #expect(!SessionDump.hasDumps(project: project))

        var steps: [Int] = []
        _ = try SessionDump.run(project: project, name: "App", sessions: s, progress: { done, total in steps.append(done * 10 + total) })
        #expect(steps == [1])
        #expect(SessionDump.estimate(project: project, sessions: s) == .init())
        #expect(SessionDump.hasDumps(project: project) && SessionDump.hasDumps(project: project, task: "t1.md"))
        #expect(!SessionDump.hasDumps(project: project, task: "t2.md"))
        #expect(SessionDump.folderURL(project: project, task: "t1.md").lastPathComponent == "t1")
        #expect(SessionDump.folderURL(project: project, task: "t2.md").lastPathComponent == "sessions")
    }
}
