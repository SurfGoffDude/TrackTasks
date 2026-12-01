import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// Answers right in «Ждёт тебя»: what the block offers and where the answers go.
@MainActor @Suite(.serialized) struct WaitingForYouTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-waiting-\(UUID().uuidString)")

    private func queue() -> JobQueue {
        let q = JobQueue(storeURL: dir.appendingPathComponent("queue.json"), agents: AgentRegistry([FakeAgent()]),
                         profiles: { AgentProfiles(custom: [AgentProfile(id: "fake", title: "F", agent: AgentID(rawValue: "fake"), model: "m")], defaultID: "fake") },
                         dangerMode: { DangerMode() }, recordSpend: { _, _, _, _ in })
        q.paused = true
        return q
    }
    private func job(_ title: String, _ kind: Job.Kind = .runTask, at t: TimeInterval) -> Job {
        let j = Job(kind: kind, title: title, projectID: nil, projectName: "p", cwd: dir, prompt: "", systemPrompt: "",
                    taskPath: dir.appendingPathComponent("\(title).md").path, created: Date(timeIntervalSince1970: t))
        return j
    }
    private func perm(_ id: String) -> PermissionRequest { PermissionRequest(id: id, tool: "Bash", title: id) }

    /// A task with a permission, a running review with another, a task with questions and one with a plan.
    private func fixture() -> (q: JobQueue, task: Job, review: Job, asker: Job, planner: Job) {
        let q = queue()
        let task = job("task", at: 1)
        task.state = .running
        task.permissions = [perm("own")]
        let review = job("review", .review, at: 2)
        review.parentID = task.id
        review.state = .running
        review.permissions = [perm("child")]
        let asker = job("asker", at: 3)
        asker.state = .done
        asker.questions = JobQuestions(open: [.init(text: "Какой?", options: ["а", "б"])])
        let planner = job("planner", at: 4)
        planner.state = .pending
        planner.planPhase = .awaiting
        q.jobs = [task, review, asker, planner]
        return (q, task, review, asker, planner)
    }

    @Test func summaryHasPermissionsOfTaskAndFollowUpsThenQuestionsAndPlans() {
        let f = fixture()
        let asks = f.q.asks(f.q.waitingForYou)
        #expect(asks.map(\.id) == ["perm-own", "perm-child", "questions-\(f.asker.id)", "plan-\(f.planner.id)"])
        // The follow-up's request is answered to the follow-up, with its own title.
        guard case .permission(let run, _) = asks[1].kind else { Issue.record("no permission"); return }
        #expect(run === f.review && asks[1].card === f.task)
    }

    @Test func answerGoesToTheFollowUpAndLeavesTheSummary() {
        let f = fixture()
        let ask = f.q.asks(f.q.waitingForYou)[1]
        guard case .permission(let run, let r) = ask.kind else { Issue.record("no permission"); return }
        f.q.answer(run, r, allow: true)
        #expect(f.review.permissions.isEmpty && f.task.permissions.map(\.id) == ["own"])
        #expect(!f.q.asks(f.q.waitingForYou).map(\.id).contains("perm-child"))
        #expect(f.q.permissionRequests(f.task).map(\.request.id) == ["own"])
    }

    @Test func oneMainButtonOnTheScreen() {
        let f = fixture()
        let asks = f.q.asks(f.q.waitingForYou)
        let main = JobQueue.prominentAsk(asks)
        #expect(asks.filter { $0.id == main }.count == 1 && main == "perm-own")
        // A new request goes below: the card being answered keeps the button.
        let late = job("late", at: 5)
        late.state = .running
        late.permissions = [perm("late")]
        f.q.jobs.append(late)
        let after = f.q.asks(f.q.waitingForYou)
        #expect(JobQueue.prominentAsk(after) == "perm-own" && after.map(\.id) == ["perm-own", "perm-child", "perm-late", "questions-\(f.asker.id)", "plan-\(f.planner.id)"])
        #expect(after.filter { $0.id == JobQueue.prominentAsk(after) }.count == 1)
        #expect(JobQueue.prominentAsk([]) == nil)
    }

    @Test func planReworkDraftIsSharedByIdentity() {
        let f = fixture()
        PlanDrafts.shared[f.planner.id].reworking = true
        PlanDrafts.shared[f.planner.id].comment = "короче"
        // The queue row and the summary read the same entry of the same job.
        #expect(PlanDrafts.shared[f.planner.id] == .init(reworking: true, comment: "короче"))
        #expect(PlanDrafts.shared[f.asker.id] == .init())
        PlanDrafts.shared[f.planner.id] = .init()
        #expect(PlanDrafts.shared[f.planner.id] == .init())
    }

    @Test func mainButtonStaysAndRowIsCoveredOnlyForWhatTheBlockAnswers() {
        let f = fixture()
        let asks = f.q.asks(f.q.waitingForYou)
        #expect(JobQueue.covered(asks, f.task, .permission) && !JobQueue.covered(asks, f.task, .plan))
        #expect(JobQueue.covered(asks, f.planner, .plan) && !JobQueue.covered(asks, f.planner, .permission))
        // The button stays with the card being answered while it is asked; when answered, the first takes it.
        #expect(JobQueue.prominentAsk(asks, keeping: "plan-\(f.planner.id)") == "plan-\(f.planner.id)")
        #expect(JobQueue.prominentAsk(asks, keeping: "gone") == "perm-own")
        // Only a request that wasn't there unfolds the block.
        #expect(JobQueue.arrived(["a"], ["a", "b"]) && !JobQueue.arrived(["a", "b"], ["a"]) && !JobQueue.arrived(["a"], ["a"]))
    }
}
