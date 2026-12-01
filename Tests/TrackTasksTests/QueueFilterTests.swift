import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// The Queue filter by projects: what is shown, what bulk actions touch, a hidden card, a vanished project.
@MainActor @Suite(.serialized) struct QueueFilterTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-qfilter-\(UUID().uuidString)")

    private func queue() -> JobQueue {
        let q = JobQueue(storeURL: dir.appendingPathComponent("queue.json"), agents: AgentRegistry([FakeAgent()]),
                         profiles: { AgentProfiles(custom: [AgentProfile(id: "fake", title: "F", agent: AgentID(rawValue: "fake"), model: "m")], defaultID: "fake") },
                         dangerMode: { DangerMode() }, recordSpend: { _, _, _, _ in })
        q.paused = true
        return q
    }
    private func job(_ title: String, _ project: String?, _ state: Job.State = .pending, name: String? = nil) -> Job {
        let j = Job(kind: .runTask, title: title, projectID: project, projectName: name ?? project ?? "—", cwd: dir, prompt: "", systemPrompt: "")
        j.state = state
        if !j.isActive { j.finishedAt = Date() }
        return j
    }
    /// Jobs of projects «a», «b» and one without a project.
    private func fixture(_ state: Job.State = .pending) -> (q: JobQueue, a: Job, b: Job, none: Job) {
        let q = queue()
        let a = job("a1", "a", state), b = job("b1", "b", state), none = job("n1", nil, state)
        q.jobs = [a, b, none]
        return (q, a, b, none)
    }

    @Test func noFilterShowsAllAndOneOrSeveralProjectsShowOnlyThem() {
        let f = fixture()
        #expect(QueueFilter.apply(f.q.jobs, []).map(\.title) == ["a1", "b1", "n1"])
        #expect(QueueFilter.apply(f.q.jobs, ["a"]).map(\.title) == ["a1"])
        #expect(QueueFilter.apply(f.q.jobs, ["a", "b"]).map(\.title) == ["a1", "b1"])
        f.q.projectFilter = ["b"]
        #expect(f.q.shown(f.q.jobs).map(\.title) == ["b1"])
        #expect(!f.q.shown(f.none))
    }

    @Test func optionsCountJobsAndTellEqualNamesByCategory() {
        let x = job("x", "work/app", name: "app"), y = job("y", "home/app", name: "app"), z = job("z", "home/app", name: "app")
        let cat = ["work/app": "work", "home/app": "home"]
        let o = QueueFilter.options([x, y, z, job("n", nil)], selected: []) { id in ("app", cat[id] ?? "") }
        #expect(o.map(\.name) == ["app · home", "app · work"])
        #expect(o.map(\.count) == [2, 1])
    }

    @Test func bulkActionsWithFilterLeaveOtherProjects() {
        let f = fixture()
        f.q.projectFilter = ["a"]
        f.q.cancelPending(only: Set(f.q.shown(f.q.pendingJobs).map(\.id)))
        #expect(f.a.state == .cancelled && f.b.state == .pending && f.none.state == .pending)

        let g = fixture(.running)
        g.a.permissions = [PermissionRequest(id: "pa", tool: "Bash", title: "pa")]
        g.b.permissions = [PermissionRequest(id: "pb", tool: "Bash", title: "pb")]
        g.q.projectFilter = ["a"]
        g.q.allowAll(only: Set(g.q.shown(g.q.jobs).flatMap(\.permissions).map(\.id)))
        #expect(g.a.permissions.isEmpty && g.b.permissions.map(\.id) == ["pb"])

        let h = fixture(.done)
        h.q.projectFilter = ["a", "b"]
        h.q.clearFinished(projects: h.q.projectFilter)
        #expect(h.q.jobs.map(\.title) == ["n1"])
    }

    @Test func bulkActionsWithoutFilterWorkAsBefore() async {
        let f = fixture()
        f.q.cancelPending()
        #expect([f.a, f.b, f.none].allSatisfy { $0.state == .cancelled })
        let h = fixture(.done)
        h.q.clearFinished(projects: h.q.projectFilter)
        #expect(h.q.jobs.isEmpty)
        // Nothing chosen in the dialog: nothing merges, even with ready branches elsewhere.
        let batch = await h.q.mergeAll(only: [])
        #expect(batch?.total == 0)
    }

    @Test func openingAHiddenCardDropsTheFilter() {
        let f = fixture()
        f.q.projectFilter = ["a"]
        f.q.reveal(f.a.id)
        #expect(f.q.projectFilter == ["a"])
        f.q.reveal(f.b.id)
        #expect(f.q.projectFilter.isEmpty)
        f.q.projectFilter = ["a"]
        f.q.reveal(f.none.id)
        #expect(f.q.projectFilter.isEmpty)
    }

    @Test func savedChoiceOfAVanishedProjectDoesNotBreakTheList() {
        let f = fixture()
        // «gone» has no jobs any more: the rest of the choice still works.
        #expect(QueueFilter.apply(f.q.jobs, ["a", "gone"]).map(\.title) == ["a1"])
        // Only it: the list is empty (the screen says why), and the menu still offers to unchoose it.
        #expect(QueueFilter.apply(f.q.jobs, ["gone"]).isEmpty)
        let o = QueueFilter.options(f.q.jobs, selected: ["gone"]) { _ in nil }
        #expect(o.map(\.id) == ["a", "b", "gone"])
        #expect(o.first { $0.id == "gone" }?.count == 0)
        // The card of a job still in the queue opens and resets it.
        f.q.projectFilter = ["gone"]
        f.q.reveal(f.a.id)
        #expect(f.q.projectFilter.isEmpty)
    }
}
