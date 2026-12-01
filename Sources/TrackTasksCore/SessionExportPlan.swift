import Foundation

/// What an export of a project, a task or one session takes. Pure: the lists come as arguments.
public enum SessionExportScope: Hashable, Sendable {
    case project
    /// File name of the task.
    case task(String)
    case session(String)
}

public enum SessionExportPlan {
    /// Sessions of the project, each with its task: the same binding as the «Сессии» screen.
    public static func sessions(of project: Project, in all: [ClaudeSessionInfo], projects: [String: Project], worktreesRoot: String,
                                manual links: [String: String], queue jobTask: [String: String]) -> [SessionDump.Session] {
        all.compactMap { s in
            let b = SessionBinding.resolve(s, projects: projects, worktreesRoot: worktreesRoot, manual: links, queue: jobTask)
            guard b.project?.id == project.id else { return nil }
            return SessionDump.Session(s, task: b.task?.fileName)
        }
    }

    public static func select(_ sessions: [SessionDump.Session], _ scope: SessionExportScope) -> [SessionDump.Session] {
        switch scope {
        case .project: sessions
        case .task(let t): sessions.filter { $0.task == t }
        case .session(let id): sessions.filter { $0.info.id == id }
        }
    }

    public static func select(_ jobs: [SessionDump.PartialJob], _ scope: SessionExportScope) -> [SessionDump.PartialJob] {
        switch scope {
        case .project: jobs
        case .task(let t): jobs.filter { $0.task == t }
        case .session: []
        }
    }
}
