import Foundation
import TrackTasksCore

/// Errands of «Главный» on disk. What lets something begin is written first; what already happened is kept
/// in memory even if it can't be written.
@Observable @MainActor
final class ChiefErrandStore {
    static let shared = ChiefErrandStore()
    nonisolated static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrackTasks/chief-errands.json")
    }

    struct Stopped: LocalizedError {
        var errorDescription: String? { "Файл поручений не прочитан: поручения остановлены" }
    }

    private(set) var errands: ChiefErrands
    /// Nothing begins and nothing is written until a restart.
    let problem: String?
    @ObservationIgnored private let url: URL
    @ObservationIgnored private let now: () -> Date
    /// After the queue changed and the errands followed it: the wake-ups of «Главный» (`ChiefWakes`).
    @ObservationIgnored var onQueueChange: (() -> Void)?

    init(url: URL = ChiefErrandStore.defaultURL, now: @escaping () -> Date = { Date() }) {
        self.url = url
        self.now = now
        let r = ChiefErrands.load(url, now: now())
        errands = r.errands
        problem = r.problem
        if let p = r.problem { StorageIssues.shared.report(p) }
    }

    func attach(_ queue: JobQueue) {
        queue.onErrandsSync = { [weak self, weak queue] in
            guard let self, let queue else { return }
            self.sync(queue)
            self.onQueueChange?()
        }
        queue.onReplaced = { [weak self] old, new in self?.keep { $0.replaced(old, by: new) } }
        queue.chiefErrands = { [weak self] in self?.errands ?? ChiefErrands() }
    }

    // MARK: Writing

    /// Written first, then true.
    private func change(_ body: (inout ChiefErrands) throws -> Void) throws {
        if problem != nil { throw Stopped() }
        var next = errands
        try body(&next)
        guard next != errands else { return }
        if let warning = try next.save(url) { StorageIssues.shared.report(warning) }
        errands = next
    }

    /// It has happened already.
    private func keep(_ body: (inout ChiefErrands) -> Void) {
        guard problem == nil else { return }
        var next = errands
        body(&next)
        guard next != errands else { return }
        do {
            if let warning = try next.save(url) { StorageIssues.shared.report(warning) }
        } catch { StorageIssues.shared.report("Не удалось записать \(url.lastPathComponent): \(error.localizedDescription)") }
        errands = next
    }

    // MARK: Errand

    /// `led`: «Вести задачу» (`ChiefErrand.led`).
    func start(_ message: ChiefErrand.Message, projects: [URL], criterion: String, limit: Double?, session: String?, led: Bool = false) throws -> UUID {
        var e = ChiefErrand(message: message, projects: projects.map(\.path), criterion: criterion, limit: limit, session: session, now: now())
        if led { e.led = true }
        try change { $0.list.append(e) }
        return e.id
    }

    /// The errand is to bring its tasks to the merge: the facts finish it.
    func lead(_ id: UUID) throws {
        try change { try $0.editOpen(id) { e in
            guard !e.isLed else { return }
            e.led = true
            e.note("Ведётся до слияния", now())
        } }
    }

    /// The open led errand that has this task.
    func leading(task path: String) -> ChiefErrand? {
        errands.list.last { $0.state.isOpen && $0.isLed && $0.tasks.contains { $0.path == path } }
    }

    /// The errand this message is already in, open or not.
    func errand(message: String) -> ChiefErrand? { errands.list.last { $0.messages.contains { $0.id == message } } }

    /// Line of the journal, also of a closed errand.
    func note(_ id: UUID, _ text: String) { keep { try? $0.edit(id) { $0.note(text, now()) } } }

    func add(_ message: ChiefErrand.Message, to id: UUID) throws { try change { try $0.editOpen(id) { $0.add(message, now()) } } }

    /// `job`: the run «Главный» has queued for it.
    func track(_ id: UUID, task: URL, folders: [URL], job: UUID?) throws {
        try change { try $0.editOpen(id) { $0.track(.init(path: task.path, folders: folders.map(\.path)), job: job) } }
    }

    /// `message`: the person's message that asks for it.
    func want(_ id: UUID, _ t: ChiefErrand.Target, message: String) throws {
        try change {
            try $0.editOpen(id) { e in
                guard e.messages.contains(where: { $0.id == message && $0.typed }) else { throw ChiefErrands.Refusal.notAPersonsMessage }
                e.want(t)
            }
        }
    }

    /// The person doesn't want it any more.
    func cancelWant(_ id: UUID, _ t: ChiefErrand.Target) throws {
        try change { try $0.editOpen(id) { $0.withdraw(t, now()) } }
    }

    func setSession(_ id: UUID, _ session: String) throws { try change { try $0.editOpen(id) { $0.session = session } } }

    /// The person: nil = no limit.
    func setLimit(_ id: UUID, _ usd: Double?) throws { try change { try $0.editOpen(id) { $0.limit = usd } } }

    func addCost(_ id: UUID, _ usd: Double?) { keep { try? $0.edit(id) { $0.ownCost.add(usd) } } }

    /// A chat turn counts toward the limit of the open errands that hold the message it answered.
    func addTurnCost(_ usd: Double?, message: String) {
        for e in errands.list where e.state.isOpen && e.messages.contains(where: { $0.id == message }) { addCost(e.id, usd) }
    }

    /// Words of the model: only facts finish an errand.
    func claim(_ id: UUID) throws { try change { try $0.editOpen(id) { e in
        e.claimed = true
        e.note("«Главный» считает, что готово", now())
    } } }

    func ask(_ id: UUID, _ question: String) throws { try change { try $0.editOpen(id) { e in
        e.question = question
        e.note("Вопрос: \(question)", now())
    } } }

    /// Before a turn is started: an uncounted wake-up could repeat forever.
    func noteWake(_ id: UUID, _ r: ChiefEngine.Reason) throws { try change { try $0.editOpen(id) { e in
        e.wakes[r.key, default: 0] += 1
        e.told(r)
        e.note("Разбужен: \(r.text)", now())
    } } }

    // MARK: Push and deploy

    /// Not written = must not be done. Only after the rights check (`ChiefErrands.begin`).
    func begin(_ id: UUID, _ t: ChiefErrand.Target) throws -> UUID {
        var made = UUID()
        try change { made = try $0.begin(id, t, now: now()) }
        return made
    }

    func finish(_ action: UUID, ok: Bool, note: String = "") { keep { $0.finish(action, ok: ok, note: note, now: now()) } }

    func watchServer(_ id: UUID, project: String, name: String) throws {
        try change { try $0.editOpen(id) { $0.watch(.init(project: project, name: name)) } }
    }

    func unwatchServer(_ id: UUID, project: String, name: String?) throws {
        try change { try $0.editOpen(id) { $0.unwatch(project: project, name: name) } }
    }

    func resolve(_ action: UUID, happened: Bool) throws { try change { $0.resolve(action, happened: happened, now: now()) } }

    // MARK: Stop

    /// Stops the errand at once and cancels its own runs; branches, worktrees and edits stay. A push or deploy
    /// that has begun ends by itself.
    func stop(_ id: UUID, _ queue: JobQueue) {
        guard let e = errands[id], e.state.isOpen else { return }
        keep { try? $0.edit(id) { e in
            e.state = .stopped
            e.note("Остановлено", now())
        } }
        cancelRuns(Set(e.tasks.flatMap(\.jobs)), queue)
    }

    /// «Продолжить» of the person.
    func resume(_ id: UUID) throws { try change { try $0.edit(id) { e in
        guard e.state != .done else { throw ChiefErrands.Refusal.noErrand }
        e.renew()
        e.note("Продолжено", now())
    } } }

    /// The person gives it up as not done.
    func fail(_ id: UUID, _ why: String) throws { try change { try $0.editOpen(id) { e in
        e.state = .failed
        e.note("Не выполнено: \(why)", now())
    } } }

    /// Takes one task out of the errand and cancels its runs.
    func cancelTask(_ id: UUID, task: URL, _ queue: JobQueue) throws {
        let runs = errands[id]?.tasks.first { $0.path == task.path }?.jobs ?? []
        try change { try $0.editOpen(id) { e in
            e.tasks.removeAll { $0.path == task.path }
            e.claimed = false
            e.note("Задача убрана: \(task.lastPathComponent)", now())
        } }
        cancelRuns(Set(runs), queue)
    }

    private func cancelRuns(_ ids: Set<UUID>, _ queue: JobQueue) {
        // A follow-up may begin when another run is cancelled: every one by its state at that moment.
        let mine = queue.jobs.filter { ids.contains($0.id) || $0.parentID.map(ids.contains) == true }
        for j in mine where j.state == .pending { queue.cancel(j) }
        for j in mine where j.isActive { queue.cancel(j) }
    }

    // MARK: Facts

    /// Remembers what the queue will forget: merges and costs. No disk reads.
    func sync(_ queue: JobQueue) {
        guard problem == nil, errands.list.contains(where: { $0.state != .done }) else { return }
        keep { all in
            for i in all.list.indices where all.list[i].state != .done {
                for k in all.list[i].tasks.indices {
                    let t = all.list[i].tasks[k]
                    guard let j = queue.latestJob(forTask: t.path) else { continue }
                    if j.state != .done || j.awaitsMerge {
                        all.list[i].tasks[k].landed = nil
                    } else if t.landed == nil, queue.errandLanded(j) {
                        all.list[i].seq += 1
                        all.list[i].tasks[k].landed = all.list[i].seq
                    }
                }
                for j in queue.jobs where all.list[i].owns(j.id) || j.parentID.map(all.list[i].owns) == true {
                    if j.cost != AgentCost() { all.list[i].jobCosts[j.id] = j.cost }
                }
            }
        }
    }

    private func serverFacts(_ e: ChiefErrand) -> [String: ChiefEngine.ServerFacts] {
        var out: [String: ChiefEngine.ServerFacts] = [:]
        for w in e.servers ?? [] {
            guard let s = DevServers.shared.servers(in: URL(fileURLWithPath: w.project)).first(where: { $0.command.name == w.name }) else { continue }
            out[w.key] = s.isRunning ? (s.detectedPort == nil ? .starting : .up(s.url?.absoluteString ?? "")) : .down(s.error ?? "код \(s.exitCode ?? 0)")
        }
        return out
    }

    /// Looks at every open errand, keeps its state and says whom to wake. Reads the task files.
    /// Empty while the queue isn't known.
    func review(_ queue: JobQueue) -> [(id: UUID, step: ChiefEngine.Step)] {
        guard problem == nil, queue.isReady, queue.queueRead else { return [] }
        sync(queue)
        let steps = errands.list.filter(\.state.isOpen).map { e in
            (id: e.id, step: ChiefEngine.step(e, Dictionary(uniqueKeysWithValues: e.tasks.map { ($0.path, queue.errandFacts($0.path)) }),
                                              servers: serverFacts(e)))
        }
        keep { all in for s in steps { try? all.edit(s.id) { $0.apply(s.step, now()) } } }
        // Over the limit, or it can't be checked: what waits in the queue doesn't start.
        for s in steps {
            guard case .askHuman(let r) = s.step, r.kind == .limit || r.kind == .costUnknown, let e = errands[s.id] else { continue }
            let waiting = queue.jobs.filter { $0.state == .pending && (e.owns($0.id) || $0.parentID.map(e.owns) == true) }
            guard !waiting.isEmpty else { continue }
            waiting.forEach(queue.cancel)
            note(s.id, "Лимит: отменены ожидавшие запуски (\(waiting.count))")
        }
        return steps
    }
}

extension JobQueue {
    /// Beginnings of `worktreeNote`.
    static let nothingChanged = "Код не изменился", commitFailed = "Не удалось закоммитить"

    func errandFacts(_ path: String) -> ChiefEngine.TaskFacts {
        let url = URL(fileURLWithPath: path)
        let archived = TaskFolder.archive.url(in: url.deletingLastPathComponent()).appendingPathComponent(url.lastPathComponent)
        let job = latestJob(forTask: path)
        let task = Codec.task(at: url) ?? Codec.task(at: archived)
        let file: ChiefEngine.File = task.map { $0.frozenMark ? .frozen : $0.status == .done ? .done : .open } ?? .missing
        return .init(file, job.map(errandWork) ?? .none)
    }

    /// State of the newest run of a task, by what the queue knows.
    func errandWork(_ job: Job) -> ChiefEngine.Work {
        let children = jobs.filter { $0.parentID == job.id }
        if !job.permissions.isEmpty || children.contains(where: { !$0.permissions.isEmpty }) { return .permission }
        if job.answering || job.worktreeBusy || job.members.contains(where: { $0.mergePhase != nil }) || hasActiveChild(job) { return .working }
        if job.questions?.waits == true, !job.fullyMerged, !job.isActive || job.awaitingPlan { return .question }
        switch job.state {
        case .pending:
            if let why = pipelineHold(job) { return .held(why) }
            if lacksRequiredWorktree(job) { return .held("нельзя создать worktree, которого требует проект") }
            return job.awaitingPlan ? .plan : .working
        case .running: return .working
        case .failed: return job.scriptApproval == nil ? .failed(job.lastLine) : .held("команды worktree не подтверждены")
        case .cancelled: return .cancelled
        case .done: break
        }
        if job.pipelineOpen {
            if case .stopped(let g)? = job.pipeline?.status { return .held(g.reason) }
            return .working
        }
        if job.awaitsMerge {
            if let why = job.auto.parked { return .parked(why) }
            if job.isGroup || !job.repos.isEmpty { return .unmerged }
            if onAutopilot(job) { return .autopilot }
            // Led without the right to merge: the autopilot goes up to the merge, the merge is the person's.
            if ledErrandJob(job), let f = autopilotFacts(job), Autopilot.step(f) != .merge { return .autopilot }
            return .unmerged
        }
        return unlanded(job) ?? .landed
    }

    /// The step of the newest run of a task for the card of the errand; nil = it has none. No disk reads.
    func errandStage(_ path: String) -> ChiefCards.Stage? {
        guard let job = latestJob(forTask: path) else { return nil }
        if errandLanded(job) { return .landed }
        if let c = jobs.last(where: { $0.parentID == job.id && $0.isActive }) {
            if c.kind == .review { return .review }
            if c.kind == .fix { return c.resolvesMerge ? .conflict : c.fixesMergeCheck ? .check : .fix }
        }
        if job.members.contains(where: { $0.mergePhase != nil }) { return .check }
        if job.members.contains(where: { $0.mergeFailed && $0.worktree != nil }) { return .conflict }
        return .working
    }

    /// No disk reads.
    func errandLanded(_ job: Job) -> Bool {
        job.state == .done && !job.pipelineOpen && !job.awaitsMerge && !job.worktreeBusy && !hasActiveChild(job) && unlanded(job) == nil
    }

    /// Why a finished run with nothing to merge isn't merged work; nil = it is, or there was nothing.
    private func unlanded(_ job: Job) -> ChiefEngine.Work? {
        if job.verifyFailed { return .failed("проверка не прошла") }
        for m in job.members where !m.merged {
            if m.committed, m.hadWorktree { return .discarded }
            // Edits that couldn't be committed, or were thrown away with the worktree.
            guard m.hadWorktree, !m.worktreeNote.hasPrefix(Self.nothingChanged) else { continue }
            if m.worktreeNote.hasPrefix(Self.commitFailed) { return .failed(m.worktreeNote) }
            if !job.fullyMerged { return m.worktree == nil ? .discarded : .failed(m.worktreeNote) }
        }
        return nil
    }
}
