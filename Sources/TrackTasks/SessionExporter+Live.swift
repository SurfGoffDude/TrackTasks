import Foundation
import TrackTasksCore

extension JobQueue {
    /// Claude session id → task path of the queue job (handoffs too).
    func sessionTasks() -> [String: String] {
        var out: [String: String] = [:]
        for j in jobs {
            for h in j.handoffs where h.from.agent == .claude {
                if let sid = h.session, let t = j.taskPath { out[sid] = t }
            }
            if j.agentID == .claude, let sid = j.sessionID, let t = j.taskPath { out[sid] = t }
        }
        return out
    }
}

extension JobQueue {
    /// Before a worktree, a container volume or a job card is removed: the sessions of these jobs are exported now.
    /// A failed export does not stop the removal.
    func flushSessions(_ list: [Job]) async {
        guard let wanted = sessionsWanted, let save = saveSessions else { return }
        var seen = Set<String>()
        for j in list where wanted(j) && seen.insert((j.projectID ?? "") + "|" + (j.taskPath ?? "")).inserted { await save(j) }
    }
}

extension SessionExporter {
    /// The sessions of a project from the shared library, bound like on the «Сессии» screen.
    static func live(store: Store) -> Load {
        { r in
            struct Context: Sendable {
                var projects: [String: Project]
                var links: [String: String]
                var jobTask: [String: String]
                var root: String
                var dumps: [Job.DumpSource]
            }
            let ctx = await MainActor.run {
                Context(projects: Dictionary(store.projects.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
                        links: SessionLinks.shared.items, jobTask: store.jobs.sessionTasks(), root: store.jobs.worktreesRoot.path,
                        dumps: store.jobs.jobs.filter { $0.projectID == r.project.path }
                            .map { $0.dumpSource(agent: store.jobs.agentTitle($0), kind: store.jobs.kindTitle($0.kind)) })
            }
            guard let project = ctx.projects[r.project.path] else { return Loaded() }
            await SessionBrowser.library.refreshed()
            let all = await SessionBrowser.library.sessions()
            return Loaded(sessions: SessionExportPlan.sessions(of: project, in: all, projects: ctx.projects, worktreesRoot: ctx.root,
                                                               manual: ctx.links, queue: ctx.jobTask),
                          jobs: ctx.dumps.compactMap { $0.make() })
        }
    }
}
