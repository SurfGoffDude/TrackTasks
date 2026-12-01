import Foundation
import TrackTasksCore

/// Background runs of tasks of «Файлы» folders. Its own type, not a part of `JobQueue`: that one is built on git
/// (worktrees, merges, verify, review), a folder has none. Shared with it: `QueuePlanner` (via `FilesQueuePlan`),
/// the limit guard (`JobQueue.limitHold`), `PowerWatch`, `SleepGuard`. One run per folder (and folders inside it), a copy
/// (`FilesBackup`) before every run, a comparison after it. The state is in `files-queue.json` next to `queue.json`.
@Observable @MainActor
final class FilesQueue {
    private(set) var jobs: [FilesJobRecord] = []
    /// Open permission requests of `asking` jobs.
    private(set) var permissions: [UUID: [PermissionRequest]] = [:]
    /// Own pause: the pause of «Код» doesn't hold «Файлы», and the other way round.
    var paused: Bool {
        didSet {
            if isMain { UserDefaults.standard.set(paused, forKey: Self.pausedKey) }
            save()
            if !paused { pump() }
        }
    }
    /// `RestartGate`: nothing new starts.
    @ObservationIgnored var frozen = false {
        didSet { if !frozen { pump() } }
    }
    /// Folders where a chat answers now: their jobs wait.
    @ObservationIgnored var chatFolders: @MainActor () -> [String] = { [] }
    /// A job let its folder go: waiting chats may send.
    @ObservationIgnored var onFolderFree: (() -> Void)?
    /// How many runs go at once over all folders.
    @ObservationIgnored var limit: () -> Int = { FilesQueue.parallelLimit }

    nonisolated static var storeURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrackTasks/files-queue.json")
    }
    static let parallelKey = "filesParallel"
    static let pausedKey = "filesQueuePaused"
    static let kept = 100
    static var copyRetry: TimeInterval = 3
    static let copyBusyWait = "ждёт: копию папки держит чат или восстановление"

    static var parallelLimit: Int {
        let v = UserDefaults.standard.integer(forKey: parallelKey)
        return v == 0 ? 2 : min(max(v, JobQueue.parallelRange.lowerBound), JobQueue.parallelRange.upperBound)
    }

    @ObservationIgnored let storeURL: URL
    @ObservationIgnored private let backup: FilesChatBackup
    @ObservationIgnored private let executable: String?
    @ObservationIgnored private let makeProcess: @MainActor () -> ClaudeProcess
    @ObservationIgnored private let office: OfficeStore?
    @ObservationIgnored private let limits: @MainActor () -> Limits.Snapshot
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let recordSpend: @MainActor (ClaudeRunStats, _ project: String, _ kind: String, _ task: SpendTask?) -> Void
    @ObservationIgnored private let sleep: SleepGuard?
    @ObservationIgnored let power: PowerWatch
    @ObservationIgnored private var procs: [UUID: ClaudeProcess] = [:]
    @ObservationIgnored private var copies: [UUID: FilesBackup.Backup] = [:]
    @ObservationIgnored private var flags: [UUID: BackupFlag] = [:]
    @ObservationIgnored private var stopAsked = Set<UUID>()
    /// Pending jobs whose copy was refused because a chat or a restore holds it: they try again a bit later.
    @ObservationIgnored private var copyBusy = Set<UUID>()
    /// Only while the limit holds a pending job: its reset comes without an event.
    @ObservationIgnored private(set) var holdTimer: Timer?
    private var isMain: Bool { storeURL == Self.storeURL }

    /// `sleep`: nil — `SleepGuard.shared` for the app's own queue, none for a queue with its own store (tests).
    /// `power`: nil — `PowerWatch.shared` for the app's own queue, «от сети» for one with its own store.
    init(storeURL: URL = FilesQueue.storeURL, backup: FilesChatBackup = .live(), executable: String? = nil,
         makeProcess: @escaping @MainActor () -> ClaudeProcess = { ClaudeProcess() }, office: OfficeStore? = nil,
         limits: @escaping @MainActor () -> Limits.Snapshot = { Limits.shared.snapshot }, now: @escaping () -> Date = { Date() },
         recordSpend: @escaping @MainActor (ClaudeRunStats, String, String, SpendTask?) -> Void = { Spend.shared.add($0, project: $1, kind: $2, task: $3) },
         sleep: SleepGuard? = nil, power: PowerWatch? = nil) {
        self.storeURL = storeURL
        self.backup = backup
        self.executable = executable
        self.makeProcess = makeProcess
        self.office = office
        self.limits = limits
        self.now = now
        self.recordSpend = recordSpend
        let main = storeURL == Self.storeURL
        self.sleep = sleep ?? (main ? .shared : nil)
        self.power = power ?? (main ? .shared : PowerWatch(read: { PowerPolicy.State(source: .ac) }))
        paused = main && UserDefaults.standard.bool(forKey: Self.pausedKey)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        // SafeJSON (R4): a broken file is moved aside, an unreadable one blocks the writes.
        if var recs = StorageIssues.shared.load([FilesJobRecord].self, from: storeURL, decoder: dec) {
            for i in recs.indices where recs[i].holdsFolder {
                recs[i].state = .failed
                recs[i].interrupted = true
                recs[i].lastLine = "Прервано перезапуском приложения — «Повторить» запустит заново"
            }
            jobs = recs
        }
        self.power.onFilesChange = { [weak self] in self?.pump() }
    }

    // MARK: State

    func job(_ id: UUID) -> FilesJobRecord? { jobs.first { $0.id == id } }
    private func index(_ id: UUID) -> Int? { jobs.firstIndex { $0.id == id } }

    /// A run goes or its copy is being compared (for `RestartGate`).
    var busy: Bool { !runningTitles.isEmpty }
    var runningTitles: [String] { jobs.filter(\.holdsFolder).map(\.title) }

    /// A job runs in this folder, inside it or around it: the chat of the folder waits.
    func holds(_ folder: String) -> Bool { jobs.contains { $0.holdsFolder && FilesFolders.overlap($0.folder, folder) } }

    func save() {
        sleep?.update(files: !paused && jobs.contains(where: \.holdsFolder))
        let finished = Set(jobs.filter { !$0.isActive }.suffix(Self.kept).map(\.id))
        let keep = jobs.filter { $0.isActive || finished.contains($0.id) }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        do { StorageIssues.shared.save(try enc.encode(keep), to: storeURL) } catch {
            StorageIssues.shared.report("Не удалось закодировать очередь «Файлов»: \(error.localizedDescription)")
        }
    }

    // MARK: Planning

    private var hold: String? { JobQueue.limitHold(limits(), now: now()) }

    /// Power and heat as in «Код» (`JobQueue.plannerSettings`): a lower limit on battery, a hold on low charge or heat.
    private func decisions() -> [UUID: FilesQueuePlan.Decision] {
        let user = limit(), d = power.decision(userLimit: user)
        return FilesQueuePlan.decide(jobs: jobs, chats: chatFolders(), limit: d.hold == nil ? d.limit : user, paused: paused,
                                     hold: paused ? nil : hold, powerHold: power.holdText(userLimit: user))
    }

    /// Why a pending job hasn't started yet — from the same plan as `pump`.
    func waitReason(_ id: UUID) -> String {
        guard job(id)?.state == .pending else { return "" }
        switch decisions()[id] {
        case .wait(let r): return r
        case .start: return copyBusy.contains(id) ? Self.copyBusyWait : "запускается…"
        case .cancel(let line): return line
        case nil: return ""
        }
    }

    /// `targets` — tasks of `folder` to run; `all` — all its tasks (`FilesStore.tasks`), for `depends`.
    /// Unfinished dependencies go first. nil — put in; otherwise why not (a cycle, a missing file).
    @discardableResult
    func enqueue(_ targets: [TaskItem], all: [TaskItem], folder: String) -> String? {
        let byName = Dictionary(all.map { ($0.fileName, $0) }, uniquingKeysWith: { a, _ in a })
        let nodes = byName.mapValues { DependencyPlan.Node(done: $0.status == .done, depends: $0.depends) }
        func name(_ j: FilesJobRecord) -> String { (j.taskPath as NSString).lastPathComponent }
        let queued = Set(jobs.filter { $0.isActive && $0.folder == folder }.map(name))
        let order: [String]
        switch DependencyPlan.order(targets: targets.map(\.fileName), nodes: nodes, queued: queued) {
        case .failure(let f): return f.message
        case .success(let o): order = o
        }
        let t = now()
        for (k, n) in order.enumerated() {
            guard let item = byName[n] else { continue }
            let deps = item.depends.compactMap { d in jobs.last { $0.isActive && $0.folder == folder && name($0) == d }?.id }
            let (model, why): (String, String) = switch ModelPick.heuristic(title: item.title, body: item.body, size: item.size) {
            case .sonnet(let r): ("sonnet", r)
            case .opus(let r): ("opus", r)
            // The classification run of «Код» goes through its agents; here the cheaper model is enough.
            case .ask: ("sonnet", "неясно — Sonnet")
            }
            jobs.append(FilesJobRecord(folder: folder, taskPath: item.url.path, title: item.title, priority: item.priority.rank,
                                       size: item.size, depends: deps, enqueuedAt: t.addingTimeInterval(Double(k) / 1000),
                                       model: model, modelReason: why))
        }
        save()
        pump()
        return nil
    }

    /// Carries out `FilesQueuePlan`: starts, cancels broken chains. On events only (R6); a timer only while the limit holds.
    func pump() {
        guard !frozen else { return }
        updateHoldTimer()
        guard !paused else { return save() }
        let d = decisions()
        for j in jobs where j.state == .pending {
            switch d[j.id] {
            case .start: start(j.id)
            case .cancel(let line):
                if let i = index(j.id) {
                    jobs[i].state = .cancelled
                    jobs[i].lastLine = line
                }
            case .wait, nil: break
            }
        }
        save()
    }

    private func updateHoldTimer() {
        let held = !paused && hold != nil && jobs.contains { $0.state == .pending }
        if held, holdTimer == nil {
            holdTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pump() }
            }
        } else if !held, let t = holdTimer {
            t.invalidate()
            holdTimer = nil
        }
    }

    // MARK: Run

    /// The copy first (never on the main thread), then the task becomes `doing`, then Claude. No copy — no run.
    private func start(_ id: UUID) {
        guard let i = index(id) else { return }
        copyBusy.remove(id)
        jobs[i].state = .running
        jobs[i].refusal = nil
        jobs[i].interrupted = false
        jobs[i].result = nil
        jobs[i].lastLine = "Копия папки…"
        let job = jobs[i], flag = BackupFlag(), service = backup
        flags[id] = flag
        let folder = URL(fileURLWithPath: job.folder, isDirectory: true), task = URL(fileURLWithPath: job.taskPath)
        Task { [weak self] in
            let r = await Task.detached(priority: .userInitiated) {
                Result {
                    if flag.isSet { throw FilesBackup.Refusal.cancelled }
                    return try service.create(folder) { flag.isSet }
                }
            }.value
            guard let self else { if case .success(let b) = r { _ = try? service.finish(b) }; return }
            flags[id] = nil
            guard let i = index(id), jobs[i].state == .running else {
                // Stopped meanwhile: the copy is let go, nothing is compared.
                if case .success(let b) = r { _ = await Task.detached { try? service.finish(b) }.value }
                return pump()
            }
            switch r {
            case .failure(let e):
                if (e as? FilesBackup.Refusal) == .running {
                    // A chat or a restore holds the copy of this folder: not a failure, waits for it.
                    // A restore sends no event when it ends, so it is tried again in a few seconds.
                    jobs[i].state = .pending
                    jobs[i].lastLine = Self.copyBusyWait
                    copyBusy.insert(id)
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.copyRetry) { [weak self] in
                        MainActor.assumeIsolated { self?.pump() }
                    }
                    return save()
                }
                jobs[i].state = .failed
                jobs[i].refusal = e.localizedDescription
                jobs[i].lastLine = "Копия папки не сделана: \(e.localizedDescription). Claude не запущен"
                save()
                pump()
                onFolderFree?()
            case .success(let b):
                copies[id] = b
                jobs[i].backupID = b.id
                if !b.skipped.isEmpty { jobs[i].lastLine = FilesChatBackup.skippedNote(b.skipped) }
                save()
                _ = await TaskWrites.run { try TaskFile.change(task) { if $0.status != .done { $0.status = .doing } } }
                guard let i = index(id), jobs[i].state == .running else { return finishCopy(id, final: nil) }
                launch(id)
            }
        }
    }

    private func launch(_ id: UUID) {
        guard let job = job(id) else { return }
        let p = makeProcess()
        p.onPermission = { [weak self] r in self?.asked(id, r) }
        p.onExit = { [weak self] s in self?.exited(id, s) }
        p.onEvent = { [weak self] e in
            guard let self, case .text(let t) = e, let i = index(id) else { return }
            let line = t.split(separator: "\n").last.map(String.init) ?? ""
            if !line.isEmpty { jobs[i].lastLine = line }
        }
        let name = (job.folder as NSString).lastPathComponent
        let office = office?.access(for: job.folder)
        let prompt = job.reply ?? "Выполни задачу из файла \(job.taskPath). Итог — коротко в ответе и заметкой в задаче."
        let system = [ClaudePrompts.filesTask(name: name, path: job.folder, taskPath: job.taskPath), office?.prompt]
            .compactMap { $0 }.joined(separator: "\n\n")
        do {
            try p.start(ClaudeOptions(cwd: URL(fileURLWithPath: job.folder, isDirectory: true), prompt: prompt, systemPrompt: system,
                                      model: job.model, resume: job.resume, permissionMode: .ask,
                                      allowedTools: ChatProfile.files.allowedTools + (office?.tools ?? []), tools: ChatProfile.files.tools,
                                      restricted: ChatProfile.files.restricted, mcpConfig: office?.mcpConfig),
                        executable: executable)
            procs[id] = p
            if let i = index(id) { jobs[i].lastLine = "Claude работает…" }
            save()
        } catch {
            if let i = index(id) { jobs[i].lastLine = error.localizedDescription }
            finishCopy(id, final: .failed)
        }
    }

    /// The run doesn't fail: it waits for the person, other folders go on.
    /// A stopped or finished run is not brought back to `asking` by a late request.
    func asked(_ id: UUID, _ r: PermissionRequest) {
        guard let i = index(id), jobs[i].holdsFolder, !stopAsked.contains(id) else { return }
        permissions[id, default: []].append(r)
        jobs[i].state = .asking
        jobs[i].lastLine = "ждёт ответа: " + r.title
        Attention.request()
        save()
    }

    /// The answer goes to the same process, so the run goes on in its session.
    func answer(_ id: UUID, _ r: PermissionRequest, allow: Bool) {
        procs[id]?.respond(r, allow: allow, always: false)
        permissions[id]?.removeAll { $0.id == r.id }
        if permissions[id]?.isEmpty == true { permissions[id] = nil }
        if let i = index(id), jobs[i].state == .asking, permissions[id] == nil {
            jobs[i].state = .running
            jobs[i].lastLine = (allow ? "Разрешено: " : "Отклонено: ") + r.title
        }
        save()
    }

    private func exited(_ id: UUID, _ s: ClaudeRunStats) {
        procs[id] = nil
        permissions[id] = nil
        guard let i = index(id) else { return }
        let stopped = stopAsked.remove(id) != nil || s.stopped
        jobs[i].sessionID = s.sessionID ?? jobs[i].sessionID
        jobs[i].resume = nil
        jobs[i].reply = nil
        let job = jobs[i]
        recordSpend(s, (job.folder as NSString).lastPathComponent, ChatProfile.files.spendKind, SpendTask(title: job.title, file: job.taskPath))
        if stopped { jobs[i].lastLine = "Остановлено" } else if s.failed { jobs[i].lastLine = s.errorText }
        finishCopy(id, final: stopped ? .cancelled : s.failed ? .failed : .done)
    }

    /// Compares the folder with its copy, then sets the end state: the folder stays held until then,
    /// so the next copy doesn't meet this one. `final` nil — the state was set already (a stop).
    private func finishCopy(_ id: UUID, final: FilesJobRecord.State?) {
        let b = copies.removeValue(forKey: id), service = backup
        Task { [weak self] in
            var result: FilesResult?
            var note: String?
            if let b {
                switch await Task.detached(priority: .utility, operation: { Result { try service.finish(b) } }).value {
                case .success(let c): result = FilesResult(backup: b.id, changes: c)
                case .failure(let e): note = "Не удалось сверить с копией: \(e.localizedDescription)"
                }
            }
            guard let self, let i = index(id) else { return }
            if let result { jobs[i].result = result }
            if let final {
                if final == .done { jobs[i].lastLine = await taskDone(jobs[i]) ?? result?.summary ?? "Готово" }
                guard let i = index(id) else { return }
                jobs[i].state = final
            }
            if let note { jobs[i].lastLine += (jobs[i].lastLine.isEmpty ? "" : ". ") + note }
            save()
            pump()
            onFolderFree?()
        }
    }

    /// `done` and `completed` when every criterion is checked; otherwise it stays `doing` with a note why.
    /// A task without criteria is done on success: criteria are optional in «Файлы» tasks, nothing is left unchecked.
    /// The status is the tracker's; the agent checks items and writes notes itself. nil — done.
    private func taskDone(_ job: FilesJobRecord) async -> String? {
        let url = URL(fileURLWithPath: job.taskPath), today = Codec.today(), at = now()
        let r = await TaskWrites.run { () throws -> String? in
            var open: [String] = []
            try TaskFile.change(url) { t in
                open = MD.checklist(t.body, in: .criteria).filter { !$0.done }.map(\.text)
                if open.isEmpty {
                    t.status = .done
                    t.completed = today
                } else {
                    t.status = .doing
                    t.body = MD.appendNote(t.body, "Фоновый запуск закончен, но не отмечены критерии: " + open.joined(separator: "; "), date: at)
                }
            }
            return open.isEmpty ? nil : "Не все критерии готовности отмечены: задача осталась в работе"
        }
        switch r {
        case .success(let line): return line
        case .failure(let e): return "Статус задачи не записан: \(TaskFile.message(e))"
        }
    }

    // MARK: The person

    /// Stops a run (or its copy); the copy and the card of changes stay, the session too.
    func stop(_ id: UUID) {
        guard let i = index(id) else { return }
        switch jobs[i].state {
        case .pending:
            jobs[i].state = .cancelled
            jobs[i].lastLine = "Отменено"
        case .running, .asking:
            if let p = procs[id] {
                stopAsked.insert(id)
                p.stop()
            } else if let f = flags[id] {
                // The copy is being made: it is let go when it ends (`start`), Claude never starts.
                f.cancel()
                flags[id] = nil
                jobs[i].state = .cancelled
                jobs[i].lastLine = "Остановлено до запуска"
            } else if copies[id] != nil {
                // Between the copy and Claude: `start` sees the state and lets the copy go.
                jobs[i].state = .cancelled
                jobs[i].lastLine = "Остановлено до запуска"
            }
        case .done, .failed, .cancelled: return
        }
        save()
        pump()
        if jobs[i].state == .cancelled { onFolderFree?() }
    }

    /// The person's answer: the job goes on in the same session, with a new copy before it.
    func reply(_ id: UUID, _ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let i = index(id), !jobs[i].isActive, let session = jobs[i].sessionID, !t.isEmpty else { return }
        jobs[i].state = .pending
        jobs[i].resume = session
        jobs[i].reply = t
        jobs[i].interrupted = false
        jobs[i].lastLine = "Ответ получен — продолжит ту же сессию"
        save()
        pump()
    }

    /// A new run from the start (also of one stopped by a restart).
    func retry(_ id: UUID) {
        guard let i = index(id), !jobs[i].isActive else { return }
        jobs[i].state = .pending
        jobs[i].resume = nil
        jobs[i].reply = nil
        jobs[i].sessionID = nil
        jobs[i].interrupted = false
        jobs[i].refusal = nil
        jobs[i].lastLine = ""
        save()
        pump()
    }
}
