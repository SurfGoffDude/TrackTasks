import Foundation
import Testing
@testable import TrackTasksCore
@testable import TrackTasks

@MainActor final class FakeClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var delays: [TimeInterval] = []
    var work: (@MainActor () -> Void)?
    var armed: Bool { work != nil }
    lazy var arm: SessionAutoExport.Arm = { [unowned self] delay, w in
        delays.append(delay)
        work = { [weak self] in
            self?.work = nil
            w()
        }
        return { [weak self] in self?.work = nil }
    }
}

@MainActor @Suite struct SessionAutoExportTests {
    let root = URL(fileURLWithPath: "/private" + FileManager.default.temporaryDirectory.path)
        .appendingPathComponent("tt-auto-\(UUID().uuidString)")
    var a: URL { root.appendingPathComponent("A") }
    var b: URL { root.appendingPathComponent("B") }
    var settings: URL { root.appendingPathComponent("auto.json") }
    var consentURL: URL { root.appendingPathComponent("consent.json") }

    init() throws {
        for d in [a, b] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    }

    struct Rig {
        var auto: SessionAutoExport
        var exporter: SessionExporter
        var clock: FakeClock
        var runs: SessionExporterTests.Counter
        var requests: Requests
    }

    final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [SessionExporter.Request] = []
        var all: [SessionExporter.Request] { lock.withLock { list } }
        func add(_ r: SessionExporter.Request) { lock.withLock { list.append(r) } }
    }

    func rig(consent: [URL] = [], enabled: [URL] = [], tag: String = "", run: SessionExporter.Run? = nil) throws -> Rig {
        let settings = tag.isEmpty ? settings : root.appendingPathComponent("auto\(tag).json")
        let c = SessionExportConsent(url: tag.isEmpty ? consentURL : root.appendingPathComponent("consent\(tag).json"))
        for p in consent { c.grant(p.path) }
        if !enabled.isEmpty { try JSONEncoder().encode(enabled.map(\.path)).write(to: settings) }
        let runs = SessionExporterTests.Counter(), reqs = Requests()
        let ex = SessionExporter(consent: c, load: { _ in .init() }, run: run ?? { r, _, _, _ in runs.add(); reqs.add(r); return .init() })
        let clock = FakeClock()
        let auto = SessionAutoExport(url: settings, exporter: ex, now: { clock.now }, arm: clock.arm)
        let (ua, ub) = (a, b)
        auto.project = { p in p == ua.path ? (ua, "A") : p == ub.path ? (ub, "B") : nil }
        auto.projectOf = { cwd in [ua, ub].map(\.path).first { cwd == $0 || cwd.hasPrefix($0 + "/") } }
        return Rig(auto: auto, exporter: ex, clock: clock, runs: runs, requests: reqs)
    }

    @Test func offOrWithoutConsentNothingIsWritten() async throws {
        // Off, though agreed to.
        let off = try rig(consent: [a])
        // On, but the consent is missing.
        let noConsent = try rig(enabled: [a], tag: "-x")
        for r in [off, noConsent] {
            r.auto.changed(a.path)
            r.auto.filesChanged(cwds: [a.path + "/wt"], rescan: true)
            r.auto.submit(a.path)
            await r.auto.flush(project: a.path, task: "t.md")
            r.auto.attached()
            r.auto.projectsLoaded()
            await r.exporter.waitIdle()
            #expect(r.runs.count == 0 && !r.clock.armed && !r.auto.timerArmed && r.exporter.confirm == nil)
            #expect(!r.auto.wants(a.path))
        }
        #expect(!FileManager.default.fileExists(atPath: a.appendingPathComponent("sessions").path))
    }

    @Test func aSeriesIsOneExportAndIdleHasNoTimer() async throws {
        let r = try rig(consent: [a], enabled: [a])
        #expect(!r.auto.timerArmed)
        for _ in 0..<5 {
            r.auto.changed(a.path)
            r.clock.now += 10
        }
        // The last change was 10 s ago: 20 s are left of the pause.
        #expect(r.clock.delays.last == 30 && r.auto.timerArmed)
        r.clock.now += 20
        r.auto.fire()
        await r.exporter.waitIdle()
        #expect(r.runs.count == 1 && r.requests.all[0].auto && !r.requests.all[0].force && r.requests.all[0].scope == .project)
        #expect(!r.auto.timerArmed && !r.clock.armed)
    }

    @Test func continuousWritingIsExportedAtTheLimit() async throws {
        let r = try rig(consent: [a], enabled: [a])
        for _ in 0..<15 {
            r.auto.changed(a.path)
            r.clock.now += 20
        }
        // The last change was 280 s after the first: the 30 s pause would end after the 300 s limit.
        #expect(r.clock.delays.last == 20)
        r.auto.fire()
        await r.exporter.waitIdle()
        #expect(r.runs.count == 1 && !r.auto.timerArmed)
    }

    @Test func eventsGoToTheirProject() async throws {
        let r = try rig(consent: [a, b], enabled: [a, b])
        r.auto.changed(a.path)
        r.clock.now += 40
        r.auto.fire()
        await r.exporter.waitIdle()
        #expect(r.requests.all.map(\.key) == [a.path])
        // A file of a worktree session: its cwd is inside the project B's worktree folder.
        r.auto.filesChanged(cwds: [b.path + "/wt", "/elsewhere"], rescan: false)
        r.clock.now += 40
        r.auto.fire()
        await r.exporter.waitIdle()
        #expect(r.requests.all.map(\.key) == [a.path, b.path])
        // Lost events: everything that is on.
        r.auto.filesChanged(cwds: [], rescan: true)
        r.clock.now += 40
        r.auto.fire()
        await r.exporter.waitIdle()
        #expect(Set(r.requests.all.suffix(2).map { $0.key }) == [a.path, b.path])
    }

    @Test func launchCatchesUpEveryEnabledProjectOnce() async throws {
        let r = try rig(consent: [a, b], enabled: [a, b])
        var watching: [Bool] = []
        r.auto.watching = { watching.append($0) }
        r.auto.attached()
        await r.exporter.waitIdle()
        #expect(r.runs.count == 0)
        r.auto.projectsLoaded()
        r.auto.projectsLoaded()
        await r.exporter.waitIdle()
        #expect(r.requests.all.map(\.key).sorted() == [a.path, b.path] && watching == [true])
    }

    @Test func oneAutoExportAtATime() async throws {
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let reqs = Requests()
        let r = try rig(consent: [a, b], enabled: [a, b], run: { r, _, _, _ in
            reqs.add(r)
            if reqs.all.count == 1 { started.signal(); release.wait() }
            return .init()
        })
        r.auto.submit(a.path)
        r.auto.submit(b.path)
        await withCheckedContinuation { c in DispatchQueue.global().async { started.wait(); c.resume() } }
        #expect(r.exporter.active.count == 1 && r.exporter.autoQueue.map(\.key) == [b.path])
        release.signal()
        await r.exporter.waitIdle()
        #expect(reqs.all.map(\.key) == [a.path, b.path])
    }

    @Test func failureIsNotRepeatedUntilANewEvent() async throws {
        struct Boom: LocalizedError { var errorDescription: String? { "нет места" } }
        let runs = SessionExporterTests.Counter()
        let r = try rig(consent: [a], enabled: [a], run: { _, _, _, _ in runs.add(); throw Boom() })
        r.auto.changed(a.path)
        r.clock.now += 40
        r.auto.fire()
        await r.exporter.waitIdle()
        #expect(runs.count == 1 && r.auto.last[a.path]?.isError == true && r.auto.last[a.path]?.text == "нет места")
        // Nothing waits: no timer, no queue, no second attempt.
        #expect(!r.auto.timerArmed && !r.clock.armed && r.exporter.autoQueue.isEmpty && r.exporter.active.isEmpty)
        r.clock.now += 3600
        await r.exporter.waitIdle()
        #expect(runs.count == 1)
        // A new event or the button tries again.
        r.auto.changed(a.path)
        r.clock.now += 40
        r.auto.fire()
        await r.exporter.waitIdle()
        r.auto.retry(a.path)
        await r.exporter.waitIdle()
        #expect(runs.count == 3)
    }

    @Test func enablingAsksTheConsentAndQueuesAFullExport() async throws {
        let r = try rig()
        r.auto.enable(a, name: "A")
        let c = try #require(r.exporter.confirm)
        #expect(c.needsConsent && !r.auto.isEnabled(a.path) && r.runs.count == 0)
        r.exporter.accept(c)
        await r.exporter.waitIdle()
        #expect(r.auto.isEnabled(a.path) && r.exporter.consent.has(a.path) && r.runs.count == 1)
        #expect(SessionAutoExport(url: settings, exporter: r.exporter).isEnabled(a.path))

        // Off: events are ignored, the waiting ones are dropped, the setting is stored.
        r.auto.changed(a.path)
        r.auto.disable(a.path)
        #expect(!r.auto.timerArmed)
        r.clock.now += 40
        r.auto.fire()
        r.auto.changed(a.path)
        await r.exporter.waitIdle()
        #expect(r.runs.count == 1 && !SessionAutoExport(url: settings, exporter: r.exporter).isEnabled(a.path))
    }

    /// Each end of a job reaches its project, through the real queue; only the agent is fake.
    @Test func doneFailedAndCancelledJobsExportTheirProject() async throws {
        let r = try rig(consent: [a, b], enabled: [a, b])
        let agent = FakeAgent()
        let q = JobQueue(storeURL: root.appendingPathComponent("queue.json"), agents: AgentRegistry([agent]),
                         profiles: { AgentProfiles(custom: [AgentProfile(id: "fake", title: "F", agent: agent.id, model: "m")], defaultID: "fake") },
                         dangerMode: { DangerMode() }, recordSpend: { _, _, _, _ in })
        q.paused = false
        q.onFinished = { r.auto.jobEnded($0) }
        let ends: [(URL, Job.State, (inout AgentRunResult) -> Void)] = [
            (a, .done, { _ in }),
            (b, .failed, { $0.isError = true; $0.resultText = "сбой" }),
            (a, .cancelled, { $0.stopped = true }),
        ]
        for (n, (project, state, edit)) in ends.enumerated() {
            let j = Job(kind: .runTask, title: "x", projectID: project.path, projectName: "p", cwd: project, prompt: "x", systemPrompt: "")
            j.mustUseMain = true
            q.add(j)
            for _ in 0..<500 where agent.runs.count <= n || agent.runs[n].request == nil { try await Task.sleep(for: .milliseconds(10)) }
            try #require(agent.runs.count > n)
            agent.runs[n].finish(edit)
            for _ in 0..<500 where j.isActive { try await Task.sleep(for: .milliseconds(10)) }
            #expect(j.state == state && r.clock.armed)
            r.clock.now += 40
            r.auto.fire()
            await r.exporter.waitIdle()
            #expect(r.requests.all.map(\.key) == ends.prefix(n + 1).map { $0.0.path })
        }
        // No project — nothing to export.
        r.auto.jobEnded(Job(kind: .runTask, title: "x", projectID: nil, projectName: "", cwd: root, prompt: "", systemPrompt: ""))
        #expect(!r.clock.armed)
    }
}
