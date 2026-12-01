import Foundation
import Testing
@testable import TrackTasksCore
@testable import TrackTasks

@MainActor @Suite struct SessionExporterTests {
    let root = URL(fileURLWithPath: "/private" + FileManager.default.temporaryDirectory.path)
        .appendingPathComponent("tt-exporter-\(UUID().uuidString)")
    var project: URL { root.appendingPathComponent("App") }
    var source: URL { root.appendingPathComponent("claude") }
    var consentURL: URL { root.appendingPathComponent("consent.json") }
    static let started = Date(timeIntervalSince1970: 1_790_000_000)

    init() throws {
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    }

    func session(_ id: String, task: String? = nil) throws -> SessionDump.Session {
        let path = source.appendingPathComponent(id + ".jsonl")
        try (#"{"type":"user","message":{"content":[{"type":"text","text":"привет \#(id)"}]}}"# + "\n").write(to: path, atomically: true, encoding: .utf8)
        return .init(ClaudeSessionInfo(id: id, path: path.path, cwd: project.path, title: "Т", firstPrompt: "", started: Self.started,
                                       updated: Self.started, turns: 1, taskFile: nil), task: task)
    }

    func request(_ scope: SessionExportScope = .project, force: Bool = false, auto: Bool = false) -> SessionExporter.Request {
        .init(project: project, name: "App", scope: scope, force: force, auto: auto)
    }

    func exporter(consent: Bool = true, _ sessions: [SessionDump.Session] = [], loads: Counter = Counter(),
                  run: SessionExporter.Run? = nil) -> SessionExporter {
        let c = SessionExportConsent(url: consentURL)
        if consent { c.grant(project.path) }
        return SessionExporter(consent: c, load: { _ in loads.add(); return .init(sessions: sessions) }, run: run ?? SessionExporter.defaultRun)
    }

    /// Dumps by folder in `sessions/`: the jsonl files.
    func dumps() -> [String: [String]] {
        let dir = project.appendingPathComponent("sessions")
        var out: [String: [String]] = [:]
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where !f.hasPrefix(".") {
            out[f] = ((try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent(f).path)) ?? [])
                .filter { $0.hasSuffix(".jsonl") }.map { String($0.dropLast(6)) }.sorted()
        }
        return out
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        private var log: [String] = []
        var count: Int { lock.withLock { n } }
        var events: [String] { lock.withLock { log } }
        func add(_ e: String = "") { lock.withLock { n += 1; if !e.isEmpty { log.append(e) } } }
    }

    @Test func forcedSaveDuringExportRunsAfterIt() async throws {
        let events = Counter(), started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let ex = exporter(run: { r, _, _, _ in
            events.add("start \(r.force)")
            if !r.force { started.signal(); release.wait() }
            events.add("end \(r.force)")
            return .init()
        })
        ex.submit(request())
        await withCheckedContinuation { c in DispatchQueue.global().async { started.wait(); c.resume() } }
        ex.submit(request(force: true))
        ex.submit(request(force: true))
        #expect(ex.queued[project.path]?.count == 1)
        #expect(events.events == ["start false"])
        release.signal()
        await ex.waitIdle()
        #expect(events.events == ["start false", "end false", "start true", "end true"])
        #expect(ex.queued.isEmpty && ex.active.isEmpty)
    }

    @Test func taskScopeTakesItsSessionsAndRowTakesOne() async throws {
        let all = [try session("a1", task: "t1.md"), try session("a2", task: "t1.md"), try session("b1", task: "t2.md"), try session("c1")]
        let ex = exporter(all)
        ex.submit(request(.task("t1.md"), force: true))
        await ex.waitIdle()
        #expect(dumps().keys.sorted() == ["t1"])
        #expect(dumps()["t1"]?.count == 2)
        ex.submit(request(.session("c1"), force: true))
        await ex.waitIdle()
        #expect(dumps().keys.sorted() == ["chats", "t1"])
        #expect(dumps()["chats"]?.count == 1 && dumps()["chats"]?.first?.hasSuffix("c1") == true)
        #expect(dumps()["t1"]?.count == 2)
    }

    @Test func nothingIsWrittenWithoutConsent() async throws {
        let loads = Counter(), runs = Counter()
        let ex = exporter(consent: false, [try session("a")], loads: loads, run: { _, _, _, _ in runs.add(); return .init() })
        ex.submit(request(force: true))
        #expect(ex.confirm?.needsConsent == true)
        ex.submit(request(auto: true))
        ex.confirm = nil
        ex.submit(request(auto: true))
        #expect(ex.confirm == nil)
        await ex.waitIdle()
        #expect(loads.count == 0 && runs.count == 0 && ex.active.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: project.appendingPathComponent("sessions").path))

        // The consent is remembered for the project, for the next launch too.
        ex.run = SessionExporter.defaultRun
        ex.submit(request(force: true))
        let c = try #require(ex.confirm)
        ex.accept(c)
        await ex.waitIdle()
        #expect(dumps()["chats"]?.count == 1)
        #expect(SessionExportConsent(url: consentURL).has(project.path))
        #expect(!SessionExportConsent(url: consentURL).has(project.path + "-other"))
    }

    @Test func cancelStopsAndKeepsWhatIsWritten() async throws {
        let all = [try session("s1"), try session("s2"), try session("s3")]
        let started = DispatchSemaphore(value: 0)
        let project = project
        let ex = exporter(all, run: { r, l, flag, _ in
            var o = try SessionDump.run(project: project, name: "App", sessions: [l.sessions[0]], isCancelled: { false })
            started.signal()
            while !flag.isSet { Thread.sleep(forTimeInterval: 0.001) }
            let rest = try SessionDump.run(project: project, name: "App", sessions: Array(l.sessions.dropFirst()), isCancelled: { flag.isSet })
            o.cancelled = rest.cancelled
            o.written += rest.written
            return o
        })
        ex.submit(request())
        await withCheckedContinuation { c in DispatchQueue.global().async { started.wait(); c.resume() } }
        #expect(ex.isBusy(project))
        ex.cancel(project)
        await ex.waitIdle()
        let r = try #require(ex.report(project, .project))
        #expect(r.outcome?.cancelled == true && r.outcome?.written == 1)
        #expect(dumps()["chats"]?.count == 1 && dumps()["chats"]?.first?.hasSuffix("s1") == true)
    }

    /// A cleanup waits for its export: «Отмена» of the running one must not leave it waiting forever.
    @Test func cancelAnswersTheWaitingCleanup() async throws {
        let started = DispatchSemaphore(value: 0)
        let ex = exporter(run: { r, _, flag, _ in
            guard !r.immediate else { return .init(written: 1) }
            started.signal()
            while !flag.isSet { Thread.sleep(forTimeInterval: 0.001) }
            return .init(cancelled: true)
        })
        ex.submit(request())
        await withCheckedContinuation { c in DispatchQueue.global().async { started.wait(); c.resume() } }
        var r = request(auto: true)
        r.immediate = true
        let cleanup = Task { await ex.runAndWait(r) }
        while ex.queued[project.path] == nil { await Task.yield() }
        ex.submit(request(force: true))
        ex.cancel(project)
        #expect(await cleanup.value?.outcome?.written == 1)
        #expect(ex.queued.isEmpty && ex.active.isEmpty)
    }

    @Test func errorIsShownAndTheQueueGoesOn() async throws {
        struct Boom: LocalizedError { var errorDescription: String? { "диск полон" } }
        let ran = Counter()
        let ex = exporter(run: { r, _, _, _ in
            ran.add("x")
            if !r.force { throw Boom() }
            return .init(written: 2)
        })
        ex.submit(request())
        ex.submit(request(.session("s"), force: true))
        await ex.waitIdle()
        #expect(ran.count == 2)
        let e = try #require(ex.report(project, .project))
        #expect(e.isError && e.text == "диск полон")
        #expect(ex.report(project, .session("s"))?.text == "Записано 2, пропущено 0")
    }

    @Test func buttonsHaveVoiceOverLabels() {
        let all: [SessionExportAction] = [.all, .force(.project), .force(.task("t.md")), .force(.session("s")),
                                          .open(.project), .open(.task("t.md")), .cancel]
        for a in all { #expect(!a.voiceOver.isEmpty && !a.title.isEmpty && !a.help.isEmpty) }
        #expect(Set(all.map(\.voiceOver)).count == all.count)
    }
}
