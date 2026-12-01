import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// The real queue with a fake agent and a fake power source: events are `power.refresh()`.
@MainActor @Suite(.serialized) struct PowerQueueTests {
    final class Box {
        var state = PowerPolicy.State(source: .ac, chargePercent: 80)
        var settings = PowerPolicy.Settings(userLimit: 0, batteryLimit: 1, minCharge: 20)
        var limits = Limits.Snapshot()
        var reads = 0
    }
    let dir: URL
    let box = Box()
    let a = FakeAgent("claude", [.resume, .guardedLimit, .permissions])
    let power: PowerWatch
    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-power-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let box = box
        power = PowerWatch(read: { box.reads += 1; return box.state }, config: { box.settings }, userLimit: { 3 })
    }

    private func queue() -> JobQueue {
        let box = box
        return JobQueue(storeURL: dir.appendingPathComponent("queue.json"), agents: AgentRegistry([a]),
                        profiles: { AgentProfiles(custom: [AgentProfile(id: "fake", title: "Fake", agent: .claude, model: "m1")], defaultID: "fake") },
                        dangerMode: { DangerMode() }, limits: { box.limits }, power: power, sleepGuard: SleepGuard(),
                        recordSpend: { _, _, _, _ in })
    }
    /// Every job in its own folder: only the limit holds them.
    private func job(_ n: Int) throws -> Job {
        let d = dir.appendingPathComponent("p\(n)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return Job(kind: .runTask, title: "Задача \(n)", projectID: nil, projectName: "p\(n)", cwd: d, prompt: "сделай", systemPrompt: "sys")
    }
    private func running(_ q: JobQueue) -> Int { q.jobs.filter { $0.state == .running }.count }
    private func event(_ change: (Box) -> Void) {
        change(box)
        power.refresh()
    }

    @Test func batteryLimitsNewStartsAndSettingWorksAtOnce() throws {
        let key = JobQueue.parallelKey, saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.set(3, forKey: key)
        let q = queue()
        q.add(try job(0))
        #expect(running(q) == 1)
        event { $0.state.source = .battery }
        let rest = try (1...4).map(job)
        for j in rest { q.add(j) }
        // The first one goes on; on battery one at a time.
        #expect(running(q) == 1 && q.jobs[0].state == .running)
        #expect(q.waitReason(rest[0]).contains("1 параллельно"))
        // The setting changed: at once, without restarting anything.
        event { $0.settings.batteryLimit = 2 }
        #expect(running(q) == 2 && q.jobs[0].state == .running)
        // «как от сети»: the user's limit.
        event { $0.settings.batteryLimit = nil }
        #expect(running(q) == 3 && q.jobs[0].state == .running)
        for r in a.runs { r.finish() }
    }

    @Test func asOnACChangesNothing() throws {
        box.settings.batteryLimit = nil
        let q = queue()
        let jobs = try (0..<4).map(job)
        for j in jobs { q.add(j) }
        let onAC = running(q)
        event { $0.state.source = .battery }
        #expect(running(q) == onAC && power.decision(userLimit: 3).limit == 3)
        for r in a.runs { r.finish() }
    }

    @Test func lowChargeHoldsNewJobsUntilAC() throws {
        let q = queue()
        let first = try job(0)
        q.add(first)
        event { $0.state = .init(source: .battery, chargePercent: 15) }
        // Running job isn't stopped.
        #expect(first.state == .running)
        let next = try job(1)
        q.add(next)
        #expect(next.state == .pending)
        #expect(q.waitReason(next).contains("батарея 15 %"))
        a.runs[0].finish()
        // A free slot doesn't help.
        #expect(next.state == .pending && a.runs.count == 1)
        event { $0.state = .init(source: .ac, chargePercent: 16) }
        #expect(next.state == .running && a.runs.count == 2)
        a.runs[1].finish()
    }

    @Test func heatHoldsWithItsReason() throws {
        let q = queue()
        event { $0.state.thermal = .critical }
        let j = try job(0)
        q.add(j)
        #expect(j.state == .pending && q.waitReason(j).contains("перегрет"))
        event { $0.state.thermal = .nominal }
        #expect(j.state == .running)
        a.runs[0].finish()
    }

    @Test func powerAndLimitHoldTogether() throws {
        let key = JobQueue.limitGuardKey, saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.set(10, forKey: key)
        let reset = Date().addingTimeInterval(86_400)
        box.limits.weekly = .init(utilization: 0.95, resetsAt: reset, status: "allowed")
        let q = queue()
        event { $0.state = .init(source: .battery, chargePercent: 10) }
        let j = try job(0)
        q.add(j)
        let why = q.waitReason(j)
        #expect(why.contains("батарея 10 %") && why.contains("недельного лимита"))
        // Back on AC: the limit still holds.
        event { $0.state = .init(source: .ac, chargePercent: 10) }
        #expect(j.state == .pending && q.waitReason(j).contains("недельного лимита") && !q.waitReason(j).contains("батарея"))
        // The limit is gone, the battery holds again: still waits, for the battery.
        event { $0.state = .init(source: .battery, chargePercent: 10) }
        box.limits.weekly = nil
        q.pump()
        #expect(j.state == .pending && q.waitReason(j).contains("батарея") && !q.waitReason(j).contains("лимит"))
        event { $0.state = .init(source: .ac, chargePercent: 10) }
        #expect(j.state == .running)
        a.runs[0].finish()
    }

    @Test func lowChargeLetsTheMacSleep() throws {
        let q = queue()
        q.add(try job(0))
        #expect(q.sleepGuard.isHeld)
        event { $0.state = .init(source: .battery, chargePercent: 15) }
        #expect(!q.sleepGuard.isHeld && q.jobs[0].state == .running)
        event { $0.state = .init(source: .ac, chargePercent: 15) }
        #expect(q.sleepGuard.isHeld)
        a.runs[0].finish()
        #expect(!q.sleepGuard.isHeld)
    }

    @Test func refreshTellsOnlyAboutChangedDecision() {
        var calls = 0
        power.onChange = { calls += 1 }
        event { $0.state.chargePercent = 70 }
        event { $0.state.thermal = .fair }
        #expect(calls == 0)
        event { $0.state.source = .battery }
        #expect(calls == 1)
        event { $0.state.chargePercent = 60 }
        #expect(calls == 1)
    }
}
