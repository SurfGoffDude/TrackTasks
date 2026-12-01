import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// `frozen: true` through the real queue; only the agent is fake.
@MainActor @Suite(.serialized) struct FreezeQueueTests {
    final class Box {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var mode = DangerMode()
    }
    let dir: URL, a = FakeAgent("claude", [.resume]), box = Box()
    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-freeze-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("tasks"), withIntermediateDirectories: true)
    }
    private func queue() -> JobQueue {
        let box = box
        let q = JobQueue(storeURL: dir.appendingPathComponent("queue.json"), agents: AgentRegistry([a]),
                         profiles: { AgentProfiles(custom: [AgentProfile(id: "fake", title: "F", agent: .claude, model: "m")], defaultID: "fake") },
                         dangerMode: { box.mode }, limits: { Limits.Snapshot() }, now: { box.now }, recordSpend: { _, _, _, _ in })
        q.paused = false
        return q
    }
    private func name(_ n: String) -> String { "20261125-00000\(n).md" }
    private func put(_ n: String, frozen: Bool = false, status: String = "todo", priority: String = "medium", depends: [String] = []) throws {
        let d = depends.isEmpty ? "" : "depends: [\(depends.map(name).joined(separator: ", "))]\n"
        try Data("---\ntitle: \"\(n)\"\nstatus: \(status)\npriority: \(priority)\ncreated: 2026-11-25\ncompleted:\(status == "done" ? " 2026-11-25" : "")\n\(frozen ? "frozen: true\n" : "")\(d)---\n\nтекст\n".utf8)
            .write(to: dir.appendingPathComponent("tasks/" + name(n)))
    }
    private var project: Project { Codec.project(at: dir, category: "c") }
    private func task(_ n: String) throws -> TaskItem { try #require(project.tasks.first { $0.fileName == name(n) }) }
    private func add(_ q: JobQueue, _ names: [String], waves: Bool = false, confirmed: Bool = false) throws -> JobQueue.EnqueueResult {
        q.tryEnqueue(try names.map(task), project: project, waves: waves, confirmed: confirmed, ensureGit: { _ in nil })
    }
    private func why(_ r: JobQueue.EnqueueResult) -> String { if case .failed(let m) = r { m } else { "" } }
    private func queued(_ r: JobQueue.EnqueueResult) -> [String] { if case .queued(let j) = r { j.map(\.title) } else { [] } }
    private func job(_ n: String, kind: Job.Kind = .runTask) -> Job {
        Job(kind: kind, title: n, projectID: dir.path, projectName: "p", cwd: dir, prompt: "x", systemPrompt: "",
            taskPath: dir.appendingPathComponent("tasks/" + name(n)).path)
    }
    /// Read back as FSEvents do.
    private func freeze(_ q: JobQueue, _ n: String, _ on: Bool, status: String = "todo") throws {
        try put(n, frozen: on, status: status)
        q.syncFrozen([project])
    }

    @Test func enqueue() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try put("a", frozen: true)
        try put("b")
        try put("c", depends: ["a"])
        for waves in [false, true] {
            let q = queue()
            q.paused = true
            #expect(why(try add(q, ["a"], waves: waves)) == "Задача заморожена: «a»")
            #expect(queued(try add(q, ["a", "b"], waves: waves)) == ["b"])
            // Also when both are chosen or the person has agreed to the dependencies.
            for names in [["c"], ["a", "c"]] {
                #expect(why(try add(q, names, waves: waves, confirmed: true)) == "«c» зависит от замороженной задачи «a»")
            }
            #expect(q.jobs.map(\.title) == ["b"])
        }
        // Done: the field means nothing.
        try put("a", frozen: true, status: "done")
        let q = queue()
        q.paused = true
        #expect(queued(try add(q, ["c"])) == ["c"])
    }

    @Test func dangerModeDoesNotAddIt() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try put("a")
        try put("c", depends: ["a"])
        let on = box.mode.enable(dir.path, name: "p", typed: "p", .hour, now: Date().addingTimeInterval(-1))
        #expect(on)
        let q = queue()
        q.paused = true
        // Without the field the mode adds it by itself.
        #expect(queued(try add(q, ["c"])) == ["a", "c"])
        q.jobs = []
        try put("a", frozen: true)
        for waves in [false, true] {
            #expect(why(try add(q, ["c"], waves: waves)).contains("замороженной задачи «a»"))
        }
        #expect(q.jobs.isEmpty)
    }

    @Test func waitsAndStartsAfterTheThaw() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try put("a", frozen: true)
        try put("b")
        let q = queue(), j = job("a"), next = job("b")
        // Nobody has told the queue yet: the file itself is looked at.
        q.add(j)
        #expect(a.runs.isEmpty && j.state == .pending && q.waitReason(j) == "заморожена")
        next.dependsOn = [j.id]
        q.add(next)
        // The main folder is free for another job.
        let other = job("b")
        q.add(other)
        #expect(a.runs.count == 1 && other.state == .running && next.state == .pending)
        a.runs[0].finish { $0.stopped = true }
        try freeze(q, "a", false)
        #expect(a.runs.count == 2 && j.state == .running)
        // Going on: not interrupted.
        try freeze(q, "a", true)
        #expect(j.state == .running && a.runs.count == 2)
        a.runs[1].finish()
        #expect(j.state == .done)
        for r in a.runs.dropFirst(2) { r.finish { $0.stopped = true } }
    }

    @Test func limitRetryWaits() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try put("a")
        let q = queue(), j = job("a"), reset = box.now.addingTimeInterval(60)
        q.add(j)
        a.runs[0].finish { $0.isError = true; $0.resultText = "лимит"; $0.turns = 1; $0.limit = RunLimit(window: "five_hour", resetsAt: reset) }
        try freeze(q, "a", true)
        box.now = reset.addingTimeInterval(LimitWait.grace)
        q.holdTick()
        q.pump()
        #expect(a.runs.count == 1 && j.state == .pending)
        try freeze(q, "a", false)
        #expect(a.runs.count == 2 && a.runs[1].request?.resume == "s1")
        a.runs[1].finish { $0.stopped = true }
    }

    /// The agent has closed the task: that doesn't unfreeze it.
    @Test func reviewAndFixWaitAndDoNotHoldTheMerge() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try put("a", frozen: true, status: "done")
        let q = queue(), j = job("a")
        q.paused = true
        j.agent = .claude
        j.state = .done
        j.review = "ВЕРДИКТ: замечания"
        j.verdict = .issues
        q.jobs.append(j)
        q.syncFrozen([project])
        q.paused = false
        q.requestFix(j)
        let fix = try #require(q.jobs.last)
        #expect(fix.kind == .fix && fix.state == .pending && q.waitReason(fix) == "заморожена")
        #expect(q.childBlocksMerge(j))
        q.cancel(fix)
        q.requestReview(j)
        let review = try #require(q.jobs.last)
        #expect(review.kind == .review && review.state == .pending && a.runs.isEmpty)
        #expect(q.hasActiveChild(j) && !q.childBlocksMerge(j))
        try freeze(q, "a", false, status: "done")
        #expect(a.runs.count == 1 && review.state == .running && q.childBlocksMerge(j))
        a.runs[0].finish { $0.stopped = true }
    }

    @Test func dropFrozenReviewsCancelsThem() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try put("a", frozen: true)
        let q = queue(), j = job("a")
        j.agent = .claude
        j.state = .done
        q.jobs.append(j)
        q.syncFrozen([project])
        q.requestReview(j)
        q.dropFrozenReviews(j)
        #expect(q.jobs.last?.kind == .review && q.jobs.last?.state == .cancelled && a.runs.isEmpty)
    }

    @Test func failedCheckIsNotCorrected() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        try put("a")
        let q = queue(), j = job("a")
        j.verifyCommand = "false"
        q.add(j)
        try freeze(q, "a", true)
        a.runs[0].finish()
        for _ in 0..<500 where j.isActive { try await Task.sleep(for: .milliseconds(20)) }
        #expect(j.state == .done && j.verifyFailed && j.verifyNote.contains("заморожена") && a.runs.count == 1)
    }
}
