import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// The real queue, git and worktrees; only the agent is fake.
@MainActor @Suite(.serialized) struct AutopilotQueueTests {
    final class TrustBox {
        var trust = ChiefTrust()
        var errands: ChiefErrandStore?
    }
    let dir: URL
    let main: URL
    let wt: URL
    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-auto-\(UUID().uuidString)")
        main = dir.appendingPathComponent("main")
        wt = dir.appendingPathComponent("wt")
        try FileManager.default.createDirectory(at: main.appendingPathComponent("tasks"), withIntermediateDirectories: true)
    }

    func git(_ args: [String], _ d: URL) -> Bool {
        Worktrees.git(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + args, in: d).ok
    }

    /// A reviewed task with a commit in its branch.
    func setUp(verify: String, autopilot: Bool = true, danger: Bool = true, trust: TrustBox? = nil) throws -> (JobQueue, Job) {
        try Data("---\nverify: \(verify)\n---\n".utf8).write(to: main.appendingPathComponent("about.md"))
        try Data("old\n".utf8).write(to: main.appendingPathComponent("a.txt"))
        let task = main.appendingPathComponent("tasks/20261124-000000-x.md")
        try Data("---\ntitle: \"x\"\nstatus: done\n---\n".utf8).write(to: task)
        #expect(git(["init", "-q", "-b", "main"], main))
        #expect(git(["config", "user.name", "t"], main) && git(["config", "user.email", "t@t"], main) && git(["config", "commit.gpgsign", "false"], main))
        #expect(git(["add", "-A"], main) && git(["commit", "-q", "-m", "base"], main))
        #expect(git(["worktree", "add", "-q", "-b", "tracktasks/x", wt.path], main))
        try Data("new\n".utf8).write(to: wt.appendingPathComponent("a.txt"))
        #expect(git(["commit", "-q", "-am", "job"], wt))
        var mode = DangerMode()
        if danger {
            let on = mode.enable(main.path, name: "p", typed: "p", .hour, autopilot: autopilot, verify: verify, now: Date().addingTimeInterval(-1))
            #expect(on)
        }
        let m = mode
        let q = JobQueue(storeURL: dir.appendingPathComponent("queue.json"), agents: AgentRegistry([FakeAgent()]),
                         profiles: { AgentProfiles(custom: [AgentProfile(id: "fake", title: "Fake", agent: AgentID(rawValue: "fake"), model: "m1")], defaultID: "fake") },
                         dangerMode: { m }, chiefTrust: trust.map { b in { b.trust } }, recordSpend: { _, _, _, _ in })
        let j = Job(kind: .runTask, title: "x", projectID: nil, projectName: "p", cwd: main, prompt: "x", systemPrompt: "", taskPath: task.path)
        j.agent = AgentID(rawValue: "fake")
        j.state = .done
        j.committed = true
        j.worktree = .init(path: wt, main: main, branch: "tracktasks/x")
        j.verdict = .ok
        j.review = "ВЕРДИКТ: ОК"
        q.jobs.append(j)
        if let trust { q.chiefErrands = { trust.errands?.errands ?? ChiefErrands() } }
        return (q, j)
    }
    func text() -> String { (try? String(contentsOf: main.appendingPathComponent("a.txt"), encoding: .utf8)) ?? "" }
    func wait(_ done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func mergesReviewedBranch() async throws {
        let (q, j) = try setUp(verify: "grep -q new a.txt")
        q.pump()
        try await wait { j.merged }
        #expect(j.merged && text() == "new\n")
    }

    @Test func frozenWaitsForTheThaw() async throws {
        let (q, j) = try setUp(verify: "grep -q new a.txt")
        let task = main.appendingPathComponent("tasks/20261124-000000-x.md")
        try Data("---\ntitle: \"x\"\nstatus: done\nfrozen: true\n---\n".utf8).write(to: task)
        q.syncFrozen([Codec.project(at: main, category: "c")])
        q.pump()
        try await Task.sleep(for: .milliseconds(800))
        #expect(!j.merged && text() == "old\n")
        // By hand it can be merged.
        #expect(await q.mergeNow(j))
        #expect(j.merged && text() == "new\n")
    }

    @Test func withoutAutopilotNothingMerges() async throws {
        let (q, j) = try setUp(verify: "true", autopilot: false)
        q.pump()
        try await Task.sleep(for: .milliseconds(800))
        #expect(!j.merged && text() == "old\n")
    }

    @Test func scheduledWorkWaitsForThePerson() async throws {
        let (q, j) = try setUp(verify: "true")
        j.scheduled = true
        q.pump()
        try await Task.sleep(for: .milliseconds(800))
        #expect(!j.merged && text() == "old\n" && !q.onAutopilot(j))
        // Kept by a restart of the app, a retry and follow-ups.
        let data = try JSONEncoder().encode(j.record)
        let back = Job(try JSONDecoder().decode(JobRecord.self, from: data))
        #expect(back.scheduled && !q.onAutopilot(back))
        q.paused = true
        j.state = .failed
        q.retry(j)
        #expect(q.jobs.last?.scheduled == true)
        let fix = Job(kind: .fix, title: "f", projectID: nil, projectName: "p", cwd: main, prompt: "x", systemPrompt: "", taskPath: j.taskPath)
        q.add(fix)
        #expect(fix.scheduled)
    }

    @Test func scheduleFieldOfTheTaskForbidsMerge() async throws {
        let (q, j) = try setUp(verify: "true")
        let task = main.appendingPathComponent("tasks/20261124-000000-x.md")
        try Data("---\ntitle: \"x\"\nstatus: done\nautomation: a.md\n---\n".utf8).write(to: task)
        q.pump()
        try await Task.sleep(for: .milliseconds(800))
        #expect(!j.merged && text() == "old\n")
    }

    @Test func redCheckGoesToTheAgentAndMainIsUntouched() async throws {
        let (q, j) = try setUp(verify: "false")
        q.pump()
        try await wait { q.jobs.contains { $0.kind == .fix } }
        #expect(q.jobs.contains { $0.kind == .fix && $0.fixesMergeCheck && $0.parentID == j.id })
        #expect(!j.merged && text() == "old\n" && j.auto.repairs == 1)
    }

    @Test func uncommittedWorkInMainIsNotTouched() async throws {
        let (q, j) = try setUp(verify: "true")
        try Data("mine\n".utf8).write(to: main.appendingPathComponent("a.txt"))
        q.pump()
        try await wait { j.autoHold != nil }
        #expect(!j.merged && text() == "mine\n" && j.auto.parked == nil)
    }

    @Test func waitsForAnswersAndGoesOn() async throws {
        let (q, j) = try setUp(verify: "true")
        j.sessionID = "s1"
        j.auto.fixes = 1
        let path = try #require(j.taskPath), url = URL(fileURLWithPath: path)
        try Data("---\ntitle: \"x\"\nstatus: doing\n---\n\n## Вопросы\n1. A?\n".utf8).write(to: url)
        q.pump()
        try await wait { j.auto.parked != nil }
        #expect(j.auto.parked == "ждёт ответов" && !j.merged)
        #expect(await q.submitAnswers(j, [("A?", "да")]) == .continued)
        #expect(j.auto.parked == nil && j.worktreeNote.isEmpty && j.auto.fixes == 1)
        try await wait { (q.agents[.init(rawValue: "fake")] as? FakeAgent)?.runs.first?.request != nil }
        let run = try #require((q.agents[.init(rawValue: "fake")] as? FakeAgent)?.runs.first)
        #expect(run.request?.resume == "s1" && run.request?.prompt.contains("A? — да") == true)
        try Data(try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "status: doing", with: "status: done").utf8).write(to: url)
        run.finish()
        try await wait { j.merged }
        #expect(j.merged)
    }

    @Test func pausedQueueDoesNotMerge() async throws {
        let (q, j) = try setUp(verify: "true")
        q.paused = true
        q.pump()
        try await Task.sleep(for: .milliseconds(500))
        #expect(!j.merged)
    }

    // MARK: Trust instead of the danger mode

    /// Trusted, the danger mode is off. `errand`: the job is in an open errand of «Главный».
    func trusting(_ verify: String, saw: String? = nil, errand: Bool = true, led: Bool = false) throws -> (JobQueue, Job, TrustBox) {
        let box = TrustBox()
        let ok = box.trust.enable(main.path, name: "p", typed: "p", verify: saw ?? verify, now: Date().addingTimeInterval(-1))
        #expect(ok)
        let (q, j) = try setUp(verify: verify, danger: false, trust: box)
        let store = ChiefErrandStore(url: dir.appendingPathComponent("chief-errands.json"))
        box.errands = store
        if errand {
            let id = try store.start(.init(id: "m1", text: "Сделай", typed: true), projects: [main], criterion: "слито", limit: nil, session: nil, led: led)
            try store.track(id, task: URL(fileURLWithPath: j.taskPath!), folders: [main], job: j.id)
        }
        return (q, j, box)
    }

    @Test func trustLeavesJobsOutsideAnErrandAlone() async throws {
        let (q, j, _) = try trusting("true", errand: false)
        j.verdict = .issues
        j.review = "ВЕРДИКТ: ЕСТЬ ЗАМЕЧАНИЯ"
        #expect(!q.onAutopilot(j))
        q.pump()
        try await Task.sleep(for: .milliseconds(800))
        #expect(!q.jobs.contains { $0.parentID == j.id } && !j.merged && text() == "old\n" && j.auto == AutoSteps())
        // Reviewed «ОК» it isn't merged either.
        j.verdict = .ok
        q.pump()
        try await Task.sleep(for: .milliseconds(800))
        #expect(!j.merged && text() == "old\n")
    }

    @Test func stoppedErrandTakesTheTrustAway() async throws {
        let (q, j, box) = try trusting("true")
        #expect(q.onAutopilot(j))
        let id = try #require(box.errands?.errands.list.first?.id)
        box.errands?.stop(id, q)
        #expect(!q.onAutopilot(j))
        q.pump()
        try await Task.sleep(for: .milliseconds(800))
        #expect(!j.merged && text() == "old\n")
    }

    @Test func dangerAutopilotMergesWithoutAnErrand() async throws {
        let box = TrustBox()
        let (q, j) = try setUp(verify: "true", trust: box)
        #expect(q.onAutopilot(j))
        q.pump()
        try await wait { j.merged }
        #expect(j.merged && text() == "new\n")
    }

    @Test func trustMerges() async throws {
        let (q, j, _) = try trusting("grep -q new a.txt")
        q.pump()
        try await wait { j.merged }
        #expect(j.merged && text() == "new\n")
    }

    @Test func withoutTrustAndModeNothingMerges() async throws {
        let (q, j) = try setUp(verify: "true", danger: false)
        #expect(!q.onAutopilot(j))
        q.pump()
        try await Task.sleep(for: .milliseconds(800))
        #expect(!j.merged && text() == "old\n" && j.auto == AutoSteps())
    }

    @Test func trustGivesNoOtherRights() throws {
        let (q, j, _) = try trusting("true")
        #expect(q.onAutopilot(j))
        for a in DangerMode.Action.allCases { #expect(!q.allows(a, j)) }
    }

    @Test func trustDoesNotMergeForeignScheduledOrPipeline() throws {
        let (q, j, _) = try trusting("true")
        j.foreignSource = true
        #expect(!q.onAutopilot(j))
        j.foreignSource = false
        j.foreignLog = true
        #expect(!q.onAutopilot(j))
        j.foreignLog = false
        j.scheduled = true
        #expect(!q.onAutopilot(j))
        j.scheduled = false
        j.fromPipeline = true
        #expect(!q.onAutopilot(j))
        j.fromPipeline = false
        #expect(q.onAutopilot(j))
        let task = main.appendingPathComponent("tasks/20261124-000000-x.md")
        try Data("---\ntitle: \"x\"\nstatus: done\nsource: issue\n---\n".utf8).write(to: task)
        #expect(!q.onAutopilot(j))
    }

    @Test func trustNeedsReview() async throws {
        let (q, j, _) = try trusting("true")
        j.verdict = nil
        q.pump()
        try await wait { q.jobs.contains { $0.kind == .review } }
        #expect(q.jobs.contains { $0.kind == .review && $0.parentID == j.id } && !j.merged && text() == "old\n")
    }

    @Test func changedVerifyParksUntilConfirmed() async throws {
        let (q, j, box) = try trusting("true", saw: "swift test")
        q.pump()
        try await wait { j.auto.parked != nil }
        #expect(j.auto.parked == Autopilot.verifyChangedReason && !j.merged && text() == "old\n")
        // Nothing is confirmed yet: parked again.
        q.chiefTrustChanged()
        try await Task.sleep(for: .milliseconds(300))
        #expect(j.auto.parked == Autopilot.verifyChangedReason && !j.merged)
        let ok = box.trust.enable(main.path, name: "p", typed: "p", verify: "true", now: Date().addingTimeInterval(-1))
        #expect(ok)
        q.chiefTrustChanged()
        try await wait { j.merged }
        #expect(j.merged && text() == "new\n")
    }

    @Test func trustKeepsOtherReasonsParked() throws {
        let (q, j, _) = try trusting("true")
        j.auto.parked = "открыт PR"
        q.chiefTrustChanged()
        #expect(j.auto.parked == "открыт PR")
    }

    @Test func ofTheModeAndTrustTheMatchingCheckIsEnough() async throws {
        let box = TrustBox()
        let ok = box.trust.enable(main.path, name: "p", typed: "p", verify: "old check", now: Date().addingTimeInterval(-1))
        #expect(ok)
        let (q, j) = try setUp(verify: "true", trust: box)
        q.pump()
        try await wait { j.merged }
        #expect(j.merged)
    }

    /// The check waits for a file, so there is time to change things under it.
    private func duringTheCheck(_ change: (TrustBox) throws -> Void) async throws -> Job {
        let started = dir.appendingPathComponent("started"), go = dir.appendingPathComponent("go")
        let (q, j, box) = try trusting("touch \(started.path); while [ ! -e \(go.path) ]; do sleep 0.05; done")
        q.pump()
        try await wait { FileManager.default.fileExists(atPath: started.path) }
        #expect(FileManager.default.fileExists(atPath: started.path))
        try change(box)
        try Data().write(to: go)
        try await wait { j.mergePhase == nil && !j.worktreeBusy }
        return j
    }

    @Test func revokedDuringTheCheck() async throws {
        let j = try await duringTheCheck { $0.trust.disable(main.path) }
        #expect(!j.merged && text() == "old\n" && j.worktreeNote.contains("автопилот выключен"))
    }

    @Test func verifyChangedDuringTheCheck() async throws {
        let j = try await duringTheCheck { _ in try Data("---\nverify: true\n---\n".utf8).write(to: main.appendingPathComponent("about.md")) }
        #expect(!j.merged && text() == "old\n")
    }

    // MARK: «Вести задачу»

    /// The fake agent's next run, once it has started.
    func nextRun(_ q: JobQueue, _ n: Int) async throws -> FakeRun {
        let a = try #require(q.agents[.init(rawValue: "fake")] as? FakeAgent)
        try await wait { a.runs.count > n && a.runs[n].request != nil }
        return try #require(a.runs.count > n ? a.runs[n] : nil)
    }
    func ready(_ q: JobQueue) async throws { try await wait { q.isReady } }
    func review(_ text: String) -> (inout AgentRunResult) -> Void { { $0.resultText = text } }
    static let issues = "ВЕРДИКТ: ЕСТЬ ЗАМЕЧАНИЯ\n- поправь", ok = "ВЕРДИКТ: ОК"

    @Test func ledTaskGoesToTheMergeWithoutThePerson() async throws {
        let (q, j, box) = try trusting("grep -q new a.txt", led: true)
        let store = try #require(box.errands)
        // Main moves on in the same line: the branch will clash with it.
        try Data("main\n".utf8).write(to: main.appendingPathComponent("a.txt"))
        #expect(git(["commit", "-q", "-am", "main"], main))
        j.verdict = .issues
        j.review = Self.issues
        // The queue pumps itself once it has read its file.
        try await ready(q)
        q.pump()
        // Remarks of the review → the fix.
        let fix = try await nextRun(q, 0)
        #expect(q.jobs.contains { $0.kind == .fix && !$0.resolvesMerge && $0.parentID == j.id })
        #expect(q.errandStage(j.taskPath!) == .fix)
        fix.finish()
        // The fixed code is reviewed anew.
        try await nextRun(q, 1).finish(review(Self.ok))
        // The merge meets the conflict → the agent resolves it in the worktree.
        let resolve = try await nextRun(q, 2)
        #expect(j.mergeFailed && q.jobs.last?.resolvesMerge == true && q.errandStage(j.taskPath!) == .conflict)
        #expect(git(["merge", "-q", "-X", "ours", "-m", "main", "main"], wt))
        resolve.finish()
        // Resolved code isn't reviewed yet.
        try await nextRun(q, 3).finish(review(Self.ok))
        try await wait { j.merged }
        #expect(j.merged && text() == "new\n" && j.auto.fixes == 1 && j.auto.repairs == 1)
        let id = try #require(store.errands.list.first?.id)
        #expect(store.review(q).map(\.step) == [.finished] && store.errands[id]?.state == .done && store.errands[id]?.claimed == false)
        #expect(q.errandStage(j.taskPath!) == .landed)
    }

    @Test func ledTaskWithoutTrustWaitsForThePersonToMerge() async throws {
        let (q, j, box) = try trusting("true", led: true)
        box.trust.disable(main.path)
        let store = try #require(box.errands)
        j.verdict = .issues
        j.review = Self.issues
        try await ready(q)
        #expect(!q.onAutopilot(j) && q.ledErrandJob(j))
        q.pump()
        try await nextRun(q, 0).finish()
        try await nextRun(q, 1).finish(review(Self.ok))
        try await wait { j.verdict == .ok && !q.hasActiveChild(j) }
        try await Task.sleep(for: .milliseconds(800))
        // Up to the merge, not further.
        #expect(j.verdict == .ok && !j.merged && text() == "old\n" && j.auto.parked == nil && j.mergePhase == nil)
        let id = try #require(store.errands.list.first?.id)
        guard case .askHuman(let r)? = store.review(q).first?.step else { Issue.record("no question"); return }
        #expect(r.kind == .unmerged && store.errands[id]?.state == .waitingHuman)
        // A stranger to the errand isn't led.
        let other = Job(kind: .runTask, title: "y", projectID: nil, projectName: "p", cwd: main, prompt: "y", systemPrompt: "", taskPath: j.taskPath)
        #expect(!q.ledErrandJob(other))
        // The person merges: the errand is done.
        #expect(await q.mergeNow(j))
        #expect(j.merged && store.review(q).map(\.step) == [.finished] && store.errands[id]?.state == .done)
    }

    @Test func ledFixesSpentAskThePerson() async throws {
        let (q, j, box) = try trusting("true", led: true)
        let store = try #require(box.errands)
        j.verdict = .issues
        j.review = Self.issues
        j.auto.fixes = Autopilot.maxFixes
        try await ready(q)
        q.pump()
        try await wait { j.auto.parked != nil }
        guard case .askHuman(let r)? = store.review(q).first?.step else { Issue.record("no question"); return }
        #expect(r.kind == .parked && !q.jobs.contains { $0.parentID == j.id } && !j.merged)
    }
}
