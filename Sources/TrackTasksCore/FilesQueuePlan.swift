import Foundation

/// A background run of a task of a «Файлы» folder. No git: the folder itself, a copy before the run and a comparison after.
public struct FilesJobRecord: Codable, Equatable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable {
        case pending, running
        /// Claude waits for the person's answer to a permission request; the process lives, the folder stays held.
        case asking
        case done, failed, cancelled
    }

    public var id: UUID
    /// Path of the folder.
    public var folder: String
    /// Path of the task file.
    public var taskPath: String
    public var title: String
    /// 0 low, 1 medium, 2 high.
    public var priority: Int
    public var size: String
    /// Ids of the jobs it waits for.
    public var depends: [UUID]
    public var enqueuedAt: Date
    public var state: State
    /// Stopped by a restart of the app: «Повторить» is offered.
    public var interrupted = false
    public var sessionID: String?
    /// The next run goes on in this session (the person's answer).
    public var resume: String?
    /// What the person answered: the prompt of the next run.
    public var reply: String?
    /// `claude --model`.
    public var model: String
    public var modelReason: String
    /// Id of the copy made before the last run.
    public var backupID: String?
    public var result: FilesResult?
    public var lastLine = ""
    /// Why the copy wasn't made: Claude was not started.
    public var refusal: String?

    public init(id: UUID = UUID(), folder: String, taskPath: String, title: String, priority: Int = 1, size: String = "",
                depends: [UUID] = [], enqueuedAt: Date = Date(), state: State = .pending, model: String = "sonnet", modelReason: String = "") {
        self.id = id
        self.folder = folder
        self.taskPath = taskPath
        self.title = title
        self.priority = priority
        self.size = size
        self.depends = depends
        self.enqueuedAt = enqueuedAt
        self.state = state
        self.model = model
        self.modelReason = modelReason
    }

    public var isActive: Bool { state == .pending || state == .running || state == .asking }
    /// Holds its folder: no other run of it, inside it or around it.
    public var holdsFolder: Bool { state == .running || state == .asking }
}

/// What the «Файлы» queue does with each pending job. The decisions of `QueuePlanner` with folders instead of projects:
/// each job runs in its folder (`mustUseMain`, never a worktree), one run per folder group, a limit over all folders.
public enum FilesQueuePlan {
    public enum Decision: Equatable, Sendable {
        case start
        case wait(String)
        case cancel(String)
    }

    public static let chatWait = "ждёт чат этой папки"
    public static let folderWait = "ждёт другую задачу этой папки"

    /// Queue order: priority (high first), then the time it was put in.
    public static func ordered(_ jobs: [FilesJobRecord]) -> [FilesJobRecord] {
        jobs.enumerated().sorted { a, b in
            if a.element.priority != b.element.priority { return a.element.priority > b.element.priority }
            if a.element.enqueuedAt != b.element.enqueuedAt { return a.element.enqueuedAt < b.element.enqueuedAt }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Folders that overlap (one inside the other, also through a third one) share a key: one run per key at a time.
    /// Through a third folder it is stricter than needed (`/a/x` and `/a/y` wait for each other while `/a` is queued).
    public static func groups(_ folders: [String]) -> [String: String] {
        let list = Array(Set(folders)).sorted()
        var parent = Array(list.indices)
        func root(_ i: Int) -> Int { var i = i; while parent[i] != i { i = parent[i] }; return i }
        for i in list.indices {
            for j in list.indices where j > i && FilesFolders.overlap(list[i], list[j]) { parent[root(j)] = root(i) }
        }
        var out: [String: String] = [:]
        for (i, f) in list.enumerated() { out[f] = list[root(i)] }
        return out
    }

    /// - `chats`: folders where a chat answers now: a job of an overlapping folder waits and takes no slot.
    /// - `hold`: the limit guard's message (R24): every job waits.
    /// - `powerHold`: power or heat (`PowerWatch.holdText`): every job waits, as in «Код».
    public static func decide(jobs input: [FilesJobRecord], chats: [String], limit: Int, paused: Bool = false,
                              hold: String? = nil, powerHold: String? = nil) -> [UUID: Decision] {
        let jobs = ordered(input)
        let active = jobs.filter(\.isActive).map(\.folder)
        let keys = groups(active)
        let planned = jobs.map { j in
            // Stopped by a restart: not a failure of the chain — its dependents wait for «Повторить» instead of being cancelled.
            // Planned as a frozen pending job; `pump` starts only real pending ones.
            let cut = j.state == .failed && j.interrupted
            var p = QueuePlanner.Job(id: j.id, title: j.title, state: cut ? .pending : state(j.state), lane: .code,
                                     cwd: keys[j.folder] ?? j.folder, depends: j.depends, mustUseMain: true, guardedLimit: true)
            p.priority = j.priority
            p.isFrozen = cut || j.state == .pending && chats.contains { FilesFolders.overlap($0, j.folder) }
            return p
        }
        var settings = QueuePlanner.Settings(limit: limit, paused: paused, hold: hold, worktreesEnabled: false)
        settings.powerHold = powerHold
        return QueuePlanner.decide(jobs: planned, settings: settings).mapValues { d in
            switch d {
            case .start: .start
            // Never happens with `mustUseMain`; a folder has no worktree, so it waits rather than goes elsewhere.
            case .needWorktree: .wait(folderWait)
            case .cancel(let line): .cancel(line)
            case .wait(.frozenTask): .wait(chatWait)
            case .wait(.sameFolder): .wait(folderWait)
            case .wait(let r): .wait(r.text)
            }
        }
    }

    static func state(_ s: FilesJobRecord.State) -> QueuePlanner.State {
        switch s {
        case .pending: .pending
        case .running, .asking: .running
        case .done: .done
        case .failed: .failed
        case .cancelled: .cancelled
        }
    }
}
