import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// «Auto mode для задач» through the real queue, git and worktrees; only the agent is fake.
@MainActor @Suite(.serialized) struct AutoModeQueueTests {
    final class Box { var on = false }
    let dir: URL, main: URL
    let box = Box()
    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-automode-\(UUID().uuidString)")
        main = dir.appendingPathComponent("main")
        try FileManager.default.createDirectory(at: main.appendingPathComponent("tasks"), withIntermediateDirectories: true)
        try Data("old\n".utf8).write(to: main.appendingPathComponent("a.txt"))
        for a in [["init", "-q", "-b", "main", TestGit.template], ["add", "-A"], ["commit", "-q", "-m", "base"]] { #expect(Worktrees.git(a, in: main).ok) }
    }
    private func queue(_ a: FakeAgent) -> JobQueue {
        let box = box
        let q = JobQueue(storeURL: dir.appendingPathComponent("queue.json"), agents: AgentRegistry([a]),
                         profiles: { AgentProfiles(custom: [AgentProfile(id: "fake", title: "F", agent: a.id, model: "m")], defaultID: "fake") },
                         dangerMode: { DangerMode() }, recordSpend: { _, _, _, _ in })
        q.paused = false
        q.autoModeEnabled = { box.on }
        return q
    }
    private func agent(_ caps: AgentCapabilities = [.resume, .permissions, .autoMode]) -> FakeAgent { FakeAgent("fake", caps) }
    private func job(source: String = "") throws -> Job {
        let task = main.appendingPathComponent("tasks/20261124-000000-x.md")
        try Data("---\ntitle: \"x\"\nstatus: todo\n\(source.isEmpty ? "" : "source: \(source)\n")---\n\nтекст\n".utf8).write(to: task)
        let j = Job(kind: .runTask, title: "x", projectID: nil, projectName: "p", cwd: main, prompt: "x", systemPrompt: "", taskPath: task.path)
        j.alwaysWorktree = true
        return j
    }
    private func wait(_ done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(20)) }
    }
    private func cleanUp() {
        let key = main.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).replacingOccurrences(of: "/", with: "__")
        try? FileManager.default.removeItem(at: Worktrees.root.appendingPathComponent(key))
        try? FileManager.default.removeItem(at: dir)
    }
    private func started(_ q: JobQueue, _ a: FakeAgent, _ j: Job) async throws -> FakeRun {
        let n = a.runs.count
        q.add(j)
        try await wait { a.runs.count > n && a.runs[n].request != nil }
        return try #require(a.runs.dropFirst(n).first)
    }

    @Test func offKeepsTheOldArguments() async throws {
        defer { cleanUp() }
        let a = agent(), q = queue(a), j = try job()
        let run = try await started(q, a, j)
        #expect(j.worktree != nil && run.request?.permissionMode == .ask)
        #expect(!j.log.contains { $0.contains("Auto mode") })
        run.finish { $0.stopped = true }
    }

    @Test func onGivesAutoAndLogsIt() async throws {
        defer { cleanUp() }
        box.on = true
        let a = agent(), q = queue(a), j = try job()
        let run = try await started(q, a, j)
        #expect(j.worktree != nil && run.request?.permissionMode == .auto && run.request?.access == .coding)
        #expect(j.log.filter { $0 == "⚙︎ Auto mode" }.count == 1)
        run.finish { $0.stopped = true }
    }

    @Test func agentWithoutItAndForeignTaskAsk() async throws {
        defer { cleanUp() }
        box.on = true
        let plain = agent([.resume, .permissions]), q1 = queue(plain)
        let r1 = try await started(q1, plain, try job())
        #expect(r1.request?.permissionMode == .ask)
        r1.finish { $0.stopped = true }
        let a = agent(), q2 = queue(a)
        let r2 = try await started(q2, a, try job(source: "https://github.com/o/r/issues/1"))
        #expect(r2.request?.permissionMode == .ask)
        r2.finish { $0.stopped = true }
    }

    @Test func settingChangeAppliesToRetryAndResume() async throws {
        defer { cleanUp() }
        let a = agent(), q = queue(a), j = try job()
        let first = try await started(q, a, j)
        #expect(first.request?.permissionMode == .ask)
        first.finish { $0.stopped = true }
        try await wait { !j.isActive }
        box.on = true
        let n = a.runs.count
        q.retry(j)
        try await wait { a.runs.count > n && a.runs[n].request != nil }
        let second = a.runs[n]
        #expect(second.request?.permissionMode == .auto && second.request?.resume == "s1")
        second.finish { $0.stopped = true }
        try await wait { !q.jobs.filter { $0 !== j }.contains(where: \.isActive) }
        let again = try #require(q.jobs.last { $0 !== j })
        box.on = false
        let m = a.runs.count
        q.retry(again)
        try await wait { a.runs.count > m && a.runs[m].request != nil }
        #expect(a.runs[m].request?.permissionMode == .ask && a.runs[m].request?.resume != nil)
        a.runs[m].finish { $0.stopped = true }
    }

    @Test func permissionCardAnswersARequestFromAutoMode() async throws {
        defer { cleanUp() }
        box.on = true
        let a = agent(), q = queue(a), j = try job()
        let run = try await started(q, a, j)
        #expect(run.request?.permissionMode == .auto)
        run.onPermission?(AgentPermission(id: "p1", tool: "Bash", title: "rm x"))
        let r = try #require(j.permissions.first)
        q.answer(requestID: "p1", allow: true)
        #expect(run.answers == ["p1 true false"] && j.permissions.isEmpty)
        #expect(r.title == "rm x")
        run.finish { $0.stopped = true }
    }
}
