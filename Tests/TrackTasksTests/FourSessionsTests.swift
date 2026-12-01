import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// Plan, code, review and fix never share a session; within one step it goes on. Real queue and git, fake agent.
@MainActor @Suite(.serialized) struct FourSessionsTests {
    let dir: URL, main: URL, task: URL, mark: URL
    let a = FakeAgent("claude", [.resume, .fork, .permissions])

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-four-\(UUID().uuidString)")
        main = dir.appendingPathComponent("main")
        mark = dir.appendingPathComponent("mark")
        task = main.appendingPathComponent("tasks/20261125-000000-x.md")
        try FileManager.default.createDirectory(at: task.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old\n".utf8).write(to: main.appendingPathComponent("a.txt"))
        try Data("---\ntitle: \"x\"\nstatus: done\n---\n\nтекст\n".utf8).write(to: task)
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "t"], ["config", "user.email", "t@t"],
                     ["config", "commit.gpgsign", "false"], ["add", "-A"], ["commit", "-q", "-m", "base"]] {
            #expect(Worktrees.git(args, in: main).ok)
        }
    }

    private func queue() -> JobQueue {
        let q = JobQueue(storeURL: dir.appendingPathComponent("queue.json"), agents: AgentRegistry([a]),
                         profiles: { AgentProfiles(custom: [AgentProfile(id: "fake", title: "F", agent: .claude, model: "m")], defaultID: "fake") },
                         dangerMode: { DangerMode() }, recordSpend: { _, _, _, _ in })
        q.paused = false
        return q
    }
    private func wait(_ what: String = "", _ done: () -> Bool) async throws {
        for _ in 0..<1500 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done(), "\(what)")
    }
    /// The next run the test hasn't seen.
    private func run(_ n: Int) async throws -> FakeRun {
        try await wait("запуск \(n)") { a.runs.count > n && a.runs[n].request != nil }
        return a.runs[n]
    }
    private func edit(_ r: FakeRun, _ text: String) throws {
        try Data((text + "\n").utf8).write(to: try #require(r.request).cwd.appendingPathComponent("a.txt"))
    }
    private func cleanUp() {
        let key = main.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).replacingOccurrences(of: "/", with: "__")
        try? FileManager.default.removeItem(at: Worktrees.root.appendingPathComponent(key))
        try? FileManager.default.removeItem(at: dir)
    }
    /// Up to the waiting plan, run 0.
    private func planned(_ q: JobQueue, worktree: Bool, verify: String = "") async throws -> Job {
        let j = Job(kind: .runTask, title: "x", projectID: nil, projectName: "p", cwd: main,
                    prompt: "Выполни tasks/\(task.lastPathComponent)", systemPrompt: "", taskPath: task.path)
        j.planPhase = .planning
        j.alwaysWorktree = worktree
        j.mustUseMain = !worktree
        j.verifyCommand = verify
        q.add(j)
        let plan = try await run(0)
        try Data("---\ntitle: \"x\"\nstatus: done\n---\n\nтекст\n\n## План\n\n1. шаг\n".utf8).write(to: task)
        plan.finish(session: "plan")
        try await wait("план") { j.awaitingPlan && j.state == .pending }
        return j
    }
    /// The review (automatic, if it is on) ends with remarks; the fix is started.
    private func fix(_ q: JobQueue, _ j: Job) async throws -> FakeRun {
        try await wait("код: \(j.lastLine)") { j.state == .done && !j.worktreeBusy }
        if !q.jobs.contains(where: { $0.kind == .review }) { q.requestReview(j) }
        let n = a.runs.count - 1
        try await wait("ревью") { a.runs.contains { $0.request?.prompt.contains("код-ревью изменений") == true } }
        let review = try #require(a.runs.last)
        #expect(a.runs.count <= n + 2 && review.request?.resume == nil && review.request?.access == .planning)
        review.finish(session: "review") { $0.resultText = "ВЕРДИКТ: ПРАВКИ\n- a.txt:1 критично" }
        try await wait("замечания") { j.verdict == .issues && !q.hasActiveChild(j) }
        let next = a.runs.count
        q.requestFix(j)
        return try await run(next)
    }

    @Test(arguments: [false, true]) func everyStepHasItsOwnSession(worktree: Bool) async throws {
        defer { cleanUp() }
        let q = queue(), j = try await planned(q, worktree: worktree)
        #expect(j.sessionID == "plan")
        q.approvePlan(j)
        let code = try await run(1), codeReq = try #require(code.request)
        #expect(codeReq.resume == nil && codeReq.access == .coding && codeReq.prompt.contains("План одобрен"))
        #expect(j.sessionID == nil && (codeReq.cwd != main) == worktree && (j.worktree != nil) == worktree)
        try edit(code, "new")
        code.finish(session: "code")
        let fix = try await fix(q, j), req = try #require(fix.request)
        #expect(req.resume == nil && req.access == .coding && req.cwd == codeReq.cwd)
        #expect(req.prompt.contains("a.txt:1 критично") && req.prompt.contains(task.lastPathComponent))
        #expect(req.prompt.contains(worktree ? "git diff \(j.baseCommit.prefix(12))..HEAD" : "git diff HEAD"))
        try edit(fix, "fixed")
        fix.finish(session: "fix")
        try await wait("фикс") { j.reviewFixed && !q.hasActiveChild(j) && !j.worktreeBusy }
        let sessions = [j.sessionID] + q.jobs.filter { $0.parentID == j.id }.prefix(2).map(\.sessionID)
        #expect(Set(sessions) == ["code", "review", "fix"])
        if worktree {
            // A rollback to the fix's checkpoint is about the task's conversation.
            let points = try await q.checkpoints(try #require(j.worktree)).get()
            #expect(points.first { $0.meta.label.hasPrefix("Исправление") }?.meta.session == "code")
        }
        // A reply goes on in the code's session, also after the fix.
        for c in q.jobs where c.parentID == j.id && c.isActive { q.cancel(c) }
        try await wait { !q.hasActiveChild(j) }
        let n = a.runs.count
        #expect(q.sendReply(j, text: "ещё"))
        let reply = try await run(n)
        #expect(reply.request?.resume == "code")
        reply.finish { $0.stopped = true }
    }

    @Test func reworkContinuesThePlan() async throws {
        defer { cleanUp() }
        let q = queue(), j = try await planned(q, worktree: false)
        q.reworkPlan(j, comment: "короче")
        let r = try await run(1)
        #expect(r.request?.resume == "plan" && r.request?.access == .planning)
        // Its session is gone: the plan starts anew, the work goes on.
        r.finish { $0.isError = true; $0.turns = 0; $0.resultText = "no conversation" }
        let anew = try await run(2)
        #expect(anew.request?.resume == nil && anew.request?.prompt.contains("короче") == true)
        anew.finish { $0.stopped = true }
    }

    @Test(arguments: [false, true]) func verifyContinuesItsStep(worktree: Bool) async throws {
        defer { cleanUp() }
        let q = queue(), j = try await planned(q, worktree: worktree, verify: "test -f '\(mark.path)'")
        q.approvePlan(j)
        let code = try await run(1)
        try edit(code, "new")
        code.finish(session: "code")
        let repair = try await run(2)
        #expect(repair.request?.resume == "code")
        try Data().write(to: mark)
        repair.finish(session: "code")
        let fix = try await fix(q, j), n = a.runs.count
        try FileManager.default.removeItem(at: mark)
        try edit(fix, "fixed")
        fix.finish(session: "fix")
        let again = try await run(n)
        #expect(again.request?.resume == "fix")
        try Data().write(to: mark)
        again.finish { $0.stopped = true }
    }

    @Test(arguments: [false, true]) func retryContinuesItsStep(worktree: Bool) async throws {
        defer { cleanUp() }
        let q = queue(), j = try await planned(q, worktree: worktree)
        q.approvePlan(j)
        let code = try await run(1)
        try edit(code, "half")
        code.finish(session: "code") { $0.stopped = true }
        try await wait { j.state == .cancelled }
        q.retry(j)
        let k = try #require(q.jobs.last), again = try await run(2)
        #expect(again.request?.resume == "code" && again.request?.cwd == code.request?.cwd)
        again.finish(session: "code")
        let fix = try await fix(q, k), n = a.runs.count
        fix.finish(session: "fix") { $0.stopped = true }
        let cut = try #require(q.jobs.last { $0.kind == .fix })
        try await wait { cut.state == .cancelled && !k.worktreeBusy }
        q.retry(cut)
        let fixAgain = try await run(n)
        #expect(fixAgain.request?.resume == "fix" && fixAgain.request?.cwd == fix.request?.cwd)
        fixAgain.finish { $0.stopped = true }
    }

    enum Failure: CaseIterable { case launch, beforeSession, cancelled }
    @Test(arguments: [false, true], Failure.allCases) func codeThatDidNotStartLeavesThePlan(worktree: Bool, how: Failure) async throws {
        defer { cleanUp() }
        let q = queue(), j = try await planned(q, worktree: worktree)
        if how == .cancelled {
            q.paused = true
            q.approvePlan(j)
            q.cancel(j)
            q.paused = false
        } else {
            if how == .launch { a.startError = CocoaError(.fileNoSuchFile) }
            q.approvePlan(j)
            if how == .beforeSession { try await run(1).finish(session: nil) { $0.isError = true; $0.turns = 0; $0.resultText = "сбой" } }
        }
        try await wait { j.state == .failed || j.state == .cancelled }
        #expect(j.sessionID == nil)
        a.startError = nil
        let n = a.runs.count
        q.retry(j)
        let code = try await run(n)
        #expect(code.request?.resume == nil && code.request?.access == .coding && code.request?.prompt.contains("План одобрен") == true)
        code.finish { $0.stopped = true }
    }

    // MARK: The fix prompt

    @Test func fixPromptNeedsNoSession() {
        let j = Job(kind: .runTask, title: "x", projectID: nil, projectName: "p", cwd: main, prompt: "", systemPrompt: "", taskPath: task.path)
        j.review = "ВЕРДИКТ: ПРАВКИ\n- a.txt:1"
        var p = ClaudePrompts.fix(task: j)
        #expect(p.contains("tasks/" + task.lastPathComponent) && p.contains("`git diff HEAD` и `git status`"))
        #expect(p.contains("Начинай с файлов из замечаний и diff") && p.hasSuffix(j.review))
        j.worktree = .init(path: dir, main: main, branch: "b")
        j.baseCommit = "0123456789abcdef"
        p = ClaudePrompts.fix(task: j)
        #expect(p.contains("`git diff 0123456789ab..HEAD`") && !p.contains("git diff HEAD"))
        let part = Job(kind: .runTask, title: "x", projectID: nil, projectName: "api", cwd: dir.appendingPathComponent("api"), prompt: "", systemPrompt: "")
        part.worktree = .init(path: dir.appendingPathComponent("w2"), main: part.cwd, branch: "b")
        part.baseCommit = "fedcba9876543210"
        j.parts = [part]
        p = ClaudePrompts.fix(task: j)
        #expect(p.contains("git -C '\(dir.appendingPathComponent("w2").path)' diff fedcba987654..HEAD"))
    }
}
