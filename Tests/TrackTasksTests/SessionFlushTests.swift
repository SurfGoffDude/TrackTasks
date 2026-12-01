import Foundation
import Testing
@testable import TrackTasksCore
@testable import TrackTasks

/// The sessions of a task are exported before its worktree, volume or card goes.
@MainActor @Suite(.serialized) struct SessionFlushTests {
    let base: URL, root: URL, app: URL, wts: URL, store: URL
    let fm = FileManager.default

    init() throws {
        let tmp = fm.temporaryDirectory.appendingPathComponent("tt-flush-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        base = URL(fileURLWithPath: TaskRepos.canonical(tmp))
        root = base.appendingPathComponent("Projects")
        app = root.appendingPathComponent("app")
        wts = base.appendingPathComponent("worktrees")
        store = base.appendingPathComponent("queue.json")
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        for args in [["init", "-q", "-b", "main", TestGit.template], ["add", "-A"], ["commit", "-q", "-m", "base", "--allow-empty"]] {
            #expect(Worktrees.git(args, in: app).ok)
        }
    }

    private func queue() -> JobQueue {
        let r = root
        return JobQueue(storeURL: store, agents: AgentRegistry([FakeAgent()]), profiles: { AgentProfiles(custom: [], defaultID: "") },
                        dangerMode: { DangerMode() }, projectsRoot: { r }, worktreesRoot: wts, now: { Date() }, recordSpend: { _, _, _, _ in })
    }

    private func task(_ q: JobQueue, worktree: Bool = true) throws -> Job {
        let j = Job(kind: .runTask, title: "Задача", projectID: app.path, projectName: "app", cwd: app, prompt: "", systemPrompt: "",
                    taskPath: app.path + "/tasks/x.md")
        j.state = .done
        j.finishedAt = Date()
        if worktree {
            let made = try JobQueue.makeGroup(cwd: app, title: "t", id: j.id, repos: [], expected: [], projectsRoot: root, worktrees: wts).get()
            j.worktree = made[0].info
            j.baseCommit = made[0].base
        }
        q.jobs.append(j)
        return j
    }

    private func auto(run: @escaping SessionExporter.Run) -> SessionAutoExport {
        let c = SessionExportConsent(url: base.appendingPathComponent("consent.json"))
        c.grant(app.path)
        let ex = SessionExporter(consent: c, load: { _ in .init() }, run: run)
        let a = SessionAutoExport(url: base.appendingPathComponent("auto.json"), exporter: ex)
        a.project = { [app] p in p == app.path ? (app, "app") : nil }
        return a
    }

    private func wire(_ q: JobQueue, _ a: SessionAutoExport) {
        q.sessionsWanted = { a.wants($0.projectID) }
        q.saveSessions = { job in await a.flush(project: job.projectID, task: job.taskPath.map { ($0 as NSString).lastPathComponent }) }
    }

    @Test func exportedBeforeTheWorktreeGoesAndAFailureDoesNotBlock() async throws {
        struct Boom: LocalizedError { var errorDescription: String? { "диск полон" } }
        let q = queue(), j = try task(q)
        let w = try #require(j.worktree)
        let seen = SessionExporterTests.Counter()
        let a = auto(run: { r, _, _, _ in
            seen.add("\(r.scope) immediate=\(r.immediate) folder=\(FileManager.default.fileExists(atPath: w.path.path))")
            throw Boom()
        })
        a.enable(app, name: "app")
        await a.exporter.waitIdle()
        let before = seen.count
        wire(q, a)
        let why = await q.cleanUp(try #require(await q.cleanupGroups().first))
        #expect(why == nil)
        #expect(seen.count == before + 1 && seen.events.last == "task(\"x.md\") immediate=true folder=true")
        #expect(j.worktree == nil && !fm.fileExists(atPath: w.path.path))
        #expect(a.last[app.path]?.text == "диск полон")
    }

    @Test func nothingIsExportedWhenAutoExportIsOff() async throws {
        let q = queue(), j = try task(q)
        let w = try #require(j.worktree)
        let seen = SessionExporterTests.Counter()
        let a = auto(run: { _, _, _, _ in seen.add("x"); return .init() })
        wire(q, a)
        let why = await q.cleanUp(try #require(await q.cleanupGroups().first))
        #expect(why == nil && seen.count == 0 && j.worktree == nil && !fm.fileExists(atPath: w.path.path))
    }

    @Test func cardIsRemovedAfterItsLogIsExported() async throws {
        let q = queue(), j = try task(q, worktree: false)
        let order = SessionExporterTests.Counter()
        let a = auto(run: { r, _, _, _ in order.add("export"); return .init() })
        a.enable(app, name: "app")
        await a.exporter.waitIdle()
        wire(q, a)
        let save = try #require(q.saveSessions)
        q.saveSessions = { job in
            order.add("card kept=\(q.jobs.contains { $0 === j })")
            await save(job)
        }
        q.clearFinished()
        #expect(q.jobs.contains { $0 === j })
        for _ in 0..<10_000 where q.jobs.contains(where: { $0 === j }) { await Task.yield() }
        #expect(!q.jobs.contains { $0 === j })
        // The first export is the one made when the setting was turned on.
        #expect(order.events == ["export", "card kept=true", "export"])
    }
}
