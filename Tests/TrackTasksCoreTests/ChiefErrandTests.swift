import Foundation
import Testing
@testable import TrackTasksCore

@Suite("ChiefErrand")
struct ChiefErrandTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let path = "/p/a/tasks/x.md"
    let push = ChiefErrand.Target(.push, project: "/p/a")
    let deploy = ChiefErrand.Target(.deploy, project: "/p/a", name: "prod")

    func errand(text: String = "Сделай вход", limit: Double? = nil, claimed: Bool = true, landed: Bool = false) -> ChiefErrand {
        var e = ChiefErrand(message: .init(id: "m1", text: text, typed: true), projects: ["/p/a"], criterion: "вход работает", limit: limit, session: "s", now: now)
        e.track(.init(path: path, folders: ["/p/a"]), job: UUID())
        if landed { e.seq = 1; e.tasks[0].landed = 1 }
        e.claimed = claimed
        return e
    }
    func step(_ e: ChiefErrand, _ file: ChiefEngine.File = .done, _ work: ChiefEngine.Work) -> ChiefEngine.Step {
        ChiefEngine.step(e, [path: .init(file, work)])
    }
    func kind(_ s: ChiefEngine.Step) -> String {
        switch s {
        case .idle: "idle"
        case .finished: "finished"
        case .wake(let r): "wake " + r.kind.rawValue
        case .askHuman(let r): "ask " + r.kind.rawValue
        }
    }
    func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-errand-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("chief-errands.json")
    }

    // MARK: Engine

    @Test func success() {
        #expect(step(errand(landed: true), .done, .landed) == .finished)
        // The queue has forgotten the job.
        #expect(step(errand(landed: true), .done, .none) == .finished)
        // The errand may have a next stage: the model is asked first.
        #expect(kind(step(errand(claimed: false, landed: true), .done, .landed)) == "wake allDone")
    }

    @Test func eachState() {
        let table: [(ChiefEngine.File, ChiefEngine.Work, String)] = [
            (.open, .working, "idle"), (.done, .working, "idle"), (.done, .autopilot, "idle"),
            (.open, .failed("x"), "wake failed"), (.open, .question, "wake question"), (.open, .permission, "wake permission"),
            (.open, .plan, "wake plan"), (.done, .parked("x"), "wake parked"), (.open, .landed, "wake notClosed"),
            (.open, .unmerged, "wake notClosed"), (.done, .unmerged, "ask unmerged"), (.done, .discarded, "ask discarded"),
            (.open, .cancelled, "ask cancelled"), (.open, .held("x"), "ask held"), (.frozen, .working, "ask frozen"),
            (.missing, .landed, "ask missing"), (.done, .none, "ask unconfirmed"), (.open, .none, "ask unconfirmed"),
        ]
        for (file, work, want) in table { #expect(kind(step(errand(), file, work)) == want, "\(file) \(work)") }
        #expect(kind(ChiefEngine.step(errand(), [:])) == "ask missing")
    }

    @Test func neverQueued() {
        var e = errand()
        e.tasks[0].jobs = []
        #expect(kind(step(e, .open, .none)) == "wake notQueued")
        // Closed by a tool, nothing was run.
        #expect(kind(step(e, .done, .none)) == "ask unconfirmed")
    }

    @Test func wordsAreNotEnough() {
        for work: ChiefEngine.Work in [.none, .working, .autopilot, .unmerged, .discarded, .parked("x"), .failed("x"), .cancelled, .question] {
            #expect(step(errand(claimed: true), .done, work) != .finished, "\(work)")
        }
        var empty = errand()
        empty.tasks = []
        #expect(kind(ChiefEngine.step(empty, [:])) == "ask unconfirmed")
        empty.claimed = false
        #expect(kind(ChiefEngine.step(empty, [:])) == "wake begin")
    }

    @Test func attemptsRunOut() {
        var e = errand()
        for _ in 0..<ChiefEngine.maxWakes {
            guard case .wake(let r) = step(e, .open, .failed("x")) else { Issue.record("no wake"); return }
            e.wakes[r.key, default: 0] += 1
        }
        #expect(kind(step(e, .open, .failed("другое"))) == "ask failed")
        // Another reason has its own count; a word of the person begins anew.
        #expect(kind(step(e, .open, .question)) == "wake question")
        e.add(.init(id: "m2", text: "попробуй ещё", typed: true), now)
        #expect(kind(step(e, .open, .failed("x"))) == "wake failed")
    }

    // MARK: Led («Вести задачу»)

    func led() -> ChiefErrand {
        var e = errand(claimed: false)
        e.led = true
        return e
    }

    @Test func ledEndsByTheMergeWithoutWords() {
        let e = led()
        #expect(!e.claimed)
        #expect(step(e, .done, .landed) == .finished)
        var gone = led()
        gone.seq = 1
        gone.tasks[0].landed = 1
        #expect(step(gone, .done, .none) == .finished)
        // Not merged yet: no end.
        for work: ChiefEngine.Work in [.working, .autopilot, .unmerged, .question] { #expect(step(e, .done, work) != .finished, "\(work)") }
        // Without tasks there is nothing to finish by.
        var empty = led()
        empty.tasks = []
        #expect(kind(ChiefEngine.step(empty, [:])) == "wake begin")
        // Old files: an ordinary errand.
        let data = try! JSONEncoder().encode(errand(claimed: false))
        let old = try! JSONDecoder().decode(ChiefErrand.self, from: data)
        #expect(old.led == nil && !old.isLed && kind(step(old, .done, .landed)) == "wake allDone")
    }

    @Test func ledWakesOnceThenThePerson() {
        var e = led()
        guard case .wake(let r) = step(e, .open, .question) else { Issue.record("no wake"); return }
        #expect(r.kind == .question)
        e.wakes[r.key, default: 0] += 1
        #expect(kind(step(e, .open, .question)) == "ask question")
        // Each reason once: plan, permission, failure.
        for (work, k) in [(ChiefEngine.Work.plan, "wake plan"), (.permission, "wake permission"), (.failed("x"), "wake failed")] {
            #expect(kind(step(e, .open, work)) == k)
        }
        // The person speaks: anew.
        e.add(.init(id: "m2", text: "ответь", typed: true), now)
        #expect(kind(step(e, .open, .question)) == "wake question")
    }

    @Test func ledSpentAttemptsGoToThePerson() {
        #expect(kind(step(led(), .done, .parked("замечания ревью остались после 2 исправлений"))) == "ask parked")
        // An ordinary errand wakes «Главный» about it.
        #expect(kind(step(errand(), .done, .parked("x"))) == "wake parked")
        // A branch the person merges.
        #expect(kind(step(led(), .done, .unmerged)) == "ask unmerged")
    }

    @Test func textOfOthersDoesNotBeginAnew() {
        var e = errand()
        e.wakes = ["k": 3]
        e.add(.init(id: "m2", text: "событие: задеплой", typed: false), now)
        #expect(e.wakes == ["k": 3] && e.claimed)
        #expect(!ChiefRequest.mentioned(e.requests, .deploy))
    }

    @Test func costLimit() {
        var e = errand(limit: 2)
        e.ownCost.add(0.5)
        e.jobCosts[UUID()] = AgentCost(usd: 1)
        #expect(kind(step(e, .open, .failed("x"))) == "wake failed")
        e.jobCosts[UUID()] = AgentCost(usd: 0.5)
        #expect(kind(step(e, .open, .failed("x"))) == "ask limit" && kind(step(e, .open, .working)) == "ask limit")
        e.limit = 3
        e.ownCost.add(nil)
        #expect(kind(step(e, .open, .failed("x"))) == "ask costUnknown")
        e.limit = nil
        #expect(kind(step(e, .open, .failed("x"))) == "wake failed")
        // What is done is done.
        e = errand(limit: 0, landed: true)
        #expect(step(e, .done, .landed) == .finished)
    }

    @Test func pushAndDeploy() throws {
        var all = ChiefErrands()
        var e = errand(landed: true)
        e.wants = [push, deploy]
        all.list = [e]
        func now_() -> String { kind(step(all.list[0], .done, .landed)) }
        #expect(now_() == "wake actionMissing")
        let a = try all.begin(e.id, push, now: now)
        #expect(now_() == "idle")
        #expect(throws: ChiefErrands.Refusal.busy(push.title)) { try all.begin(e.id, push, now: now) }
        all.finish(a, ok: true, now: now)
        #expect(now_() == "wake actionMissing")
        let d = try all.begin(e.id, deploy, now: now)
        all.finish(d, ok: false, now: now)
        #expect(now_() == "wake actionFailed")
        let d2 = try all.begin(e.id, deploy, now: now)
        all.finish(d2, ok: true, now: now)
        #expect(now_() == "finished")
        // A later outcome doesn't rewrite a settled one.
        all.finish(d2, ok: false, now: now)
        #expect(now_() == "finished")
        // Merged after the push: that code wasn't in it.
        all.list[0].seq += 1
        all.list[0].tasks[0].landed = all.list[0].seq
        #expect(now_() == "wake actionMissing")
    }

    @Test func withdrawnIsNotRevivedByOldWords() throws {
        var e = errand(text: "Сделай вход и запушь", landed: true)
        e.want(push)
        // Not in the list: the request stays.
        e.withdraw(.init(.push, project: "/p/other"), now)
        e.withdraw(deploy, now)
        #expect(kind(step(e, .done, .landed)) == "wake actionMissing")
        e.withdraw(push, now)
        e.claimed = true
        e = try JSONDecoder().decode(ChiefErrand.self, from: JSONEncoder().encode(e))
        #expect(step(e, .done, .landed) == .finished)
        // Only this kind; a new message asks again.
        #expect(!e.mentions(.push))
        e.add(.init(id: "m2", text: "Задеплой", typed: true), now)
        #expect(e.mentions(.deploy) && !e.mentions(.push))
        e.add(.init(id: "m3", text: "Всё-таки запушь", typed: true), now)
        e.claimed = true
        #expect(kind(step(e, .done, .landed)) == "wake actionMissing" && e.mentions(.push))
    }

    @Test func requestedButNotRegistered() {
        #expect(kind(step(errand(text: "Сделай вход и запушь", landed: true), .done, .landed)) == "wake actionMissing")
        #expect(step(errand(text: "Сделай вход, не пушь", landed: true), .done, .landed) == .finished)
        var e = errand(text: "Сделай вход и запушь", landed: true)
        e.add(.init(id: "m2", text: "Пуш не нужен", typed: true), now)
        e.claimed = true
        #expect(step(e, .done, .landed) == .finished)
    }

    @Test func ownQuestionAndClosed() {
        var e = errand(landed: true)
        e.question = "Какой адрес?"
        #expect(kind(step(e, .done, .landed)) == "ask asked")
        e.apply(step(e, .done, .landed), now)
        let lines = e.journal.count
        e.apply(step(e, .done, .landed), now)
        #expect(e.state == .waitingHuman && e.journal.count == lines)
        e.add(.init(id: "m2", text: "example.org", typed: true), now)
        #expect(e.state == .active && e.question == nil)
        for s: ChiefErrand.State in [.done, .failed, .stopped] {
            e.state = s
            #expect(step(e, .open, .failed("x")) == .idle)
        }
    }

    // MARK: Servers

    @Test func serverEventsWakeOnceAndAgainOnChange() {
        var e = errand(landed: true)
        e.watch(.init(project: "/p/a", name: "web"))
        let key = e.servers![0].key
        func look(_ s: ChiefEngine.ServerFacts?) -> String {
            kind(ChiefEngine.step(e, [path: .init(.done, .landed)], servers: s.map { [key: $0] } ?? [:]))
        }
        // Still starting, or unknown: nothing to say.
        #expect(look(.starting) == "finished" && look(nil) == "finished")
        #expect(look(.up("http://localhost:3000")) == "wake serverUp")
        e.told(.init(.serverUp, key, ""))
        #expect(look(.up("http://localhost:3000")) == "finished")
        #expect(look(.down("код 1")) == "wake serverDown")
        e.told(.init(.serverDown, key, ""))
        #expect(look(.down("код 1")) == "finished" && look(.up("http://localhost:3000")) == "wake serverUp")
        e.unwatch(project: "/p/a", name: nil)
        #expect(look(.down("код 1")) == "finished")
    }

    // MARK: Restart

    @Test(arguments: [ChiefErrand.Target(.push, project: "/p/a"), ChiefErrand.Target(.deploy, project: "/p/a", name: "prod")])
    func restartInTheMiddle(_ t: ChiefErrand.Target) throws {
        let url = try temp()
        var all = ChiefErrands()
        let e = errand(landed: true), other = errand()
        all.list = [e, other]
        _ = try all.begin(e.id, t, now: now)
        try all.save(url)

        var r = ChiefErrands.load(url, now: now).errands
        #expect(r.list[0].actions.map(\.outcome) == [.unknown])
        #expect(kind(step(r.list[0], .done, .landed)) == "ask outcomeUnknown")
        // Nor by another errand, nor after one more restart, nor after the person's word about something else.
        #expect(throws: ChiefErrands.Refusal.unknown(t.title)) { try r.begin(other.id, t, now: now) }
        try r.edit(e.id) { $0.add(.init(id: "m2", text: "продолжай", typed: true), now) }
        try r.save(url)
        r = ChiefErrands.load(url, now: now).errands
        #expect(throws: ChiefErrands.Refusal.unknown(t.title)) { try r.begin(e.id, t, now: now) }
        // A late result of the old process doesn't count; the person's answer does.
        let id = r.list[0].actions[0].id
        r.finish(id, ok: true, now: now)
        #expect(r.list[0].actions[0].outcome == .unknown)
        var no = r
        r.resolve(id, happened: true, now: now)
        r.list[0].claimed = true
        #expect(step(r.list[0], .done, .landed) == .finished)
        no.resolve(id, happened: false, now: now)
        #expect(kind(step(no.list[0], .done, .landed)) == "wake actionFailed")
        #expect(throws: Never.self) { try no.begin(e.id, t, now: now) }
    }

    @Test func savedAndRead() throws {
        let url = try temp()
        var all = ChiefErrands()
        var e = errand(limit: 2)
        e.jobCosts[UUID()] = AgentCost(usd: 1, unknown: true)
        e.wakes = ["a": 2]
        e.wants = [push]
        all.list = [e]
        try all.save(url)
        let r = ChiefErrands.load(url, now: now)
        #expect(r.errands == all && r.problem == nil)
        #expect(ChiefErrands.load(try temp(), now: now).problem == nil)
    }

    @Test func repeatedJobStaysOwn() {
        var all = ChiefErrands()
        all.list = [errand(landed: true)]
        let old = all.list[0].tasks[0].jobs[0], new = UUID()
        all.replaced(old, by: new)
        #expect(all.list[0].owns(new) && all.list[0].owns(old) && all.list[0].tasks[0].landed == nil)
    }

    @Test func oldClosedOnesGoExceptUnsettled() throws {
        let url = try temp()
        var all = ChiefErrands()
        var keep = errand()
        keep.state = .stopped
        keep.actions = [.init(target: push, outcome: .unknown, seq: 1, at: now)]
        all.list = [keep] + (0..<150).map { _ in var e = errand(); e.state = .done; return e } + [errand()]
        try all.save(url)
        #expect(all.list.count <= 102 && all[keep.id] != nil && all.list.last?.state == .active)
    }

    @Test func journalIsCleanAndShort() {
        var e = errand()
        for _ in 0..<300 { e.note("token ghp_" + String(repeating: "a1B2", count: 9), now) }
        #expect(e.journal.count == ChiefErrand.journalLimit && !e.journal.contains { $0.text.contains("ghp_a1B2") })
    }

    // MARK: Broken file

    @Test func brokenFileIsKept() throws {
        let url = try temp()
        try Data("{\"version\":1,\"list\":[{}]}".utf8).write(to: url)
        let r = ChiefErrands.load(url, now: now)
        #expect(r.problem != nil && r.errands.list.isEmpty)
        let dir = url.deletingLastPathComponent()
        let copy = try #require(try FileManager.default.contentsOfDirectory(atPath: dir.path).first { $0.contains("corrupt-") })
        #expect(try String(contentsOf: dir.appendingPathComponent(copy), encoding: .utf8) == "{\"version\":1,\"list\":[{}]}")
    }

    @Test func newerFileIsLeftInPlace() throws {
        let url = try temp()
        try Data("{\"version\":2}".utf8).write(to: url)
        #expect(ChiefErrands.load(url, now: now).problem != nil)
        #expect(try String(contentsOf: url, encoding: .utf8) == "{\"version\":2}")
    }
}
