import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

@MainActor @Suite(.serialized) struct ChiefErrandStoreTests {
    let dir: URL
    let file: URL
    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-errands-\(UUID().uuidString)")
        file = dir.appendingPathComponent("chief-errands.json")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("tasks/archive"), withIntermediateDirectories: true)
    }

    func queue() -> JobQueue {
        let q = JobQueue(storeURL: dir.appendingPathComponent("queue.json"), agents: AgentRegistry([FakeAgent()]),
                         profiles: { AgentProfiles(custom: [AgentProfile(id: "fake", title: "Fake", agent: AgentID(rawValue: "fake"), model: "m1")], defaultID: "fake") },
                         dangerMode: { DangerMode() }, recordSpend: { _, _, _, _ in })
        q.paused = true
        return q
    }
    func task(_ status: String) throws -> URL {
        let t = dir.appendingPathComponent("tasks/20261126-000000-x.md")
        try Data("---\ntitle: \"x\"\nstatus: \(status)\n---\n".utf8).write(to: t)
        return t
    }
    func job(_ path: URL, _ state: Job.State = .pending, kind: Job.Kind = .runTask) -> Job {
        let j = Job(kind: kind, title: "x", projectID: nil, projectName: "p", cwd: dir, prompt: "x", systemPrompt: "", taskPath: path.path)
        j.state = state
        return j
    }
    func branch(_ j: Job) {
        j.worktree = .init(path: dir.appendingPathComponent("wt"), main: dir, branch: "tracktasks/x")
        j.committed = true
    }
    func begin(_ s: ChiefErrandStore, _ t: URL, _ j: Job?) throws -> UUID {
        let id = try s.start(.init(id: "m1", text: "Сделай", typed: true), projects: [dir], criterion: "работает", limit: nil, session: nil)
        try s.track(id, task: t, folders: [dir], job: j?.id)
        return id
    }
    func ready(_ q: JobQueue) async throws {
        for _ in 0..<200 where !q.isReady { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func modelsWordWithoutAMergeDoesNotFinish() async throws {
        let q = queue(), s = ChiefErrandStore(url: file), t = try task("done"), j = job(t, .done)
        #expect(s.review(q).isEmpty)
        try await ready(q)
        branch(j)
        q.jobs = [j]
        let id = try begin(s, t, j)
        try s.claim(id)
        _ = s.review(q)
        #expect(s.errands[id]?.state == .waitingHuman)
        j.merged = true
        j.worktree = nil
        #expect(s.review(q).map(\.step) == [.finished] && s.errands[id]?.state == .done)
    }

    @Test func mergeAndCostOutliveTheQueueAndARestart() async throws {
        let q = queue(), s = ChiefErrandStore(url: file), t = try task("done"), j = job(t, .done)
        try await ready(q)
        s.attach(q)
        branch(j)
        j.merged = true
        j.cost.add(1.5)
        q.jobs = [j]
        let id = try begin(s, t, j)
        q.saveNow()
        q.jobs = []
        // Archived meanwhile.
        try FileManager.default.moveItem(at: t, to: dir.appendingPathComponent("tasks/archive/" + t.lastPathComponent))
        let again = ChiefErrandStore(url: file)
        #expect(again.errands[id]?.cost.usd == 1.5)
        try again.claim(id)
        #expect(again.review(q).map(\.step) == [.finished])
    }

    @Test func work() async throws {
        let q = queue(), t = try task("done")
        try await ready(q)
        let j = job(t, .done)
        q.jobs = [j]
        #expect(q.errandWork(j) == .landed)
        branch(j)
        #expect(q.errandWork(j) == .unmerged)
        j.auto.parked = "открыт PR"
        #expect(q.errandWork(j) == .parked("открыт PR"))
        j.worktree = nil
        #expect(q.errandWork(j) == .discarded && !q.errandLanded(j))
        // Edits that couldn't be committed, then thrown away.
        j.committed = false
        j.worktreeNote = "Ветка tracktasks/x удалена"
        #expect(q.errandWork(j) == .discarded)
        j.worktreeNote = JobQueue.nothingChanged + " — worktree удалён"
        #expect(q.errandWork(j) == .landed && q.errandLanded(j))
        j.questions = JobQuestions(open: [.init(text: "Как?")])
        #expect(q.errandWork(j) == .question)
        j.questions = nil
        j.worktreeBusy = true
        #expect(q.errandWork(j) == .working)
        j.worktreeBusy = false
        j.state = .failed
        j.lastLine = "упало"
        #expect(q.errandWork(j) == .failed("упало"))
        j.state = .pending
        #expect(q.errandWork(j) == .working)
        j.planPhase = .awaiting
        #expect(q.errandWork(j) == .plan)
        #expect(q.errandFacts(t.path).file == .done && q.errandFacts(dir.path + "/tasks/no.md") == .init(.missing, .none))
    }

    @Test func aBusyMomentDoesNotUndoTheMerge() async throws {
        let q = queue(), s = ChiefErrandStore(url: file), t = try task("done"), j = job(t, .done)
        try await ready(q)
        q.jobs = [j]
        let id = try begin(s, t, j)
        s.sync(q)
        let first = s.errands[id]?.tasks[0].landed
        j.worktreeBusy = true
        s.sync(q)
        j.worktreeBusy = false
        s.sync(q)
        #expect(first != nil && s.errands[id]?.tasks[0].landed == first)
    }

    @Test func repeatIsFollowed() async throws {
        let q = queue(), s = ChiefErrandStore(url: file), t = try task("todo"), j = job(t, .failed)
        try await ready(q)
        s.attach(q)
        q.jobs = [j]
        let id = try begin(s, t, j)
        q.retry(j)
        let new = try #require(q.jobs.last)
        #expect(new.id != j.id && s.errands[id]?.owns(new.id) == true)
    }

    @Test func costOfAReplacedRunIsKept() async throws {
        let q = queue(), s = ChiefErrandStore(url: file), t = try task("todo"), j = job(t, .failed)
        try await ready(q)
        s.attach(q)
        q.jobs = [j]
        let id = try begin(s, t, j)
        q.saveNow()
        // Not saved since.
        j.cost.add(1.5)
        q.retry(j)
        #expect(!q.jobs.contains { $0 === j } && s.errands[id]?.cost.usd == 1.5)
    }

    @Test func stopLetsABegunPushEnd() async throws {
        let q = queue(), s = ChiefErrandStore(url: file), id = try begin(s, try task("done"), nil)
        try await ready(q)
        let a = try s.begin(id, .init(.push, project: dir.path))
        s.stop(id, q)
        #expect(s.errands[id]?.actions.first?.outcome == .started)
        s.finish(a, ok: true)
        let kept = ChiefErrandStore(url: file).errands[id]
        #expect(kept?.state == .stopped && kept?.actions.first?.outcome == .succeeded)
    }

    @Test func failLimitAndCost() throws {
        let s = ChiefErrandStore(url: file), id = try begin(s, try task("todo"), nil)
        try s.setLimit(id, 2)
        s.addCost(id, 0.5)
        s.addCost(id, 0.25)
        #expect(s.errands[id]?.limit == 2 && s.errands[id]?.cost.usd == 0.75)
        try s.setLimit(id, nil)
        s.addCost(id, nil)
        #expect(s.errands[id]?.limit == nil && s.errands[id]?.cost.unknown == true)
        try s.fail(id, "не вышло")
        #expect(throws: ChiefErrands.Refusal.noErrand) { try s.setLimit(id, 5) }
        #expect(throws: ChiefErrands.Refusal.noErrand) { try s.fail(id, "ещё раз") }
        // A turn that was going on still costs.
        s.addCost(id, 0.25)
        let kept = ChiefErrandStore(url: file).errands[id]
        #expect(kept?.state == .failed && kept?.cost.usd == 1 && kept?.journal.last?.text == "Не выполнено: не вышло")
    }

    @Test func stopCancelsOnlyItsOwnRuns() async throws {
        let q = queue(), s = ChiefErrandStore(url: file), t = try task("todo"), mine = job(t)
        try await ready(q)
        let others = job(dir.appendingPathComponent("tasks/y.md")), child = job(t, kind: .review)
        child.parentID = mine.id
        q.jobs = [mine, others, child]
        let id = try begin(s, t, mine)
        s.stop(id, q)
        #expect(mine.state == .cancelled && child.state == .cancelled && others.state == .pending)
        #expect(ChiefErrandStore(url: file).errands[id]?.state == .stopped)
        #expect(s.review(q).isEmpty)
        #expect(throws: ChiefErrands.Refusal.noErrand) { try s.begin(id, .init(.push, project: dir.path)) }
        #expect(throws: ChiefErrands.Refusal.noErrand) { try s.track(id, task: t, folders: [dir], job: nil) }
        try s.resume(id)
        #expect(s.errands[id]?.state == .active)
    }

    @Test func cancelledTaskLeavesTheErrand() async throws {
        let q = queue(), s = ChiefErrandStore(url: file), t = try task("todo"), j = job(t)
        try await ready(q)
        q.jobs = [j]
        let id = try begin(s, t, j)
        try s.cancelTask(id, task: t, q)
        #expect(j.state == .cancelled && s.errands[id]?.tasks.isEmpty == true && s.errands[id]?.state == .active)
    }

    @Test func wantNeedsThePersonsMessage() throws {
        let s = ChiefErrandStore(url: file), id = try begin(s, try task("todo"), nil)
        try s.add(.init(id: "log", text: "задеплой", typed: false), to: id)
        let d = ChiefErrand.Target(.deploy, project: dir.path)
        for m in ["log", "none"] {
            #expect(throws: ChiefErrands.Refusal.notAPersonsMessage) { try s.want(id, d, message: m) }
        }
        try s.want(id, d, message: "m1")
        #expect(s.errands[id]?.wants == [d])
        try s.cancelWant(id, d)
        #expect(s.errands[id]?.wants == [])
    }

    @Test func restartInTheMiddleOfAPush() async throws {
        let q = queue(), t = try task("done"), j = job(t, .done)
        try await ready(q)
        q.jobs = [j]
        let s = ChiefErrandStore(url: file), id = try begin(s, t, j), p = ChiefErrand.Target(.push, project: dir.path)
        _ = try s.begin(id, p)
        let again = ChiefErrandStore(url: file)
        guard case .askHuman(let r)? = again.review(q).first?.step else { Issue.record("no question"); return }
        #expect(r.kind == .outcomeUnknown && again.errands[id]?.state == .waitingHuman)
        #expect(throws: ChiefErrands.Refusal.unknown(p.title)) { try again.begin(id, p) }
    }

    @Test func notWrittenMeansNotBegun() throws {
        let s = ChiefErrandStore(url: file), id = try begin(s, try task("todo"), nil)
        // The file can't be written any more.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        #expect(throws: (any Error).self) { try s.begin(id, .init(.push, project: dir.path)) }
        #expect(s.errands[id]?.actions.isEmpty == true)
    }

    @Test func brokenFileIsShownAndKept() throws {
        try Data("{".utf8).write(to: file)
        let s = ChiefErrandStore(url: file)
        let problem = try #require(s.problem)
        #expect(StorageIssues.shared.messages.contains(problem))
        #expect(throws: ChiefErrandStore.Stopped.self) { try begin(s, try task("todo"), nil) }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let copy = try #require(names.first { $0.hasPrefix("chief-errands.corrupt-") })
        #expect(try String(contentsOf: dir.appendingPathComponent(copy), encoding: .utf8) == "{")
        #expect(!names.contains("chief-errands.json"))
    }

    @Test func unreadableFileIsNotOverwritten() throws {
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let s = ChiefErrandStore(url: file)
        #expect(s.problem != nil && StorageIssues.shared.messages.contains(s.problem!))
        #expect(throws: ChiefErrandStore.Stopped.self) { try begin(s, try task("todo"), nil) }
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir) && isDir.boolValue)
    }
}
