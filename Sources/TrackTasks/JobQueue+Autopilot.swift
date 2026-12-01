import Foundation
import TrackTasksCore

struct AutoSteps: Codable, Equatable {
    var reviews = 0, fixes = 0, repairs = 0, merges = 0
    var parked: String?
}

extension JobQueue {
    /// The project may merge by itself and the task is the person's own.
    /// A task with a pipeline is merged by the person only.
    func onAutopilot(_ job: Job) -> Bool { job.pipeline == nil && !job.fromPipeline && (allows(.merge, job) || trusted(job)) }

    /// The same limits as the danger mode's merge. Gives nothing else: rights of agents stay with `allows`.
    /// Only a job of an open errand of «Главный»: the rest of a trusted project is as without trust.
    private func trusted(_ job: Job) -> Bool {
        trustedErrandJob(job) && folders(job).count == 1 && !isForeign(job) && !isScheduled(job)
    }

    private func trustedErrandJob(_ job: Job) -> Bool {
        chiefTrust().isTrusted(job.cwd.path, now: Date()) && chiefErrands().list.contains { $0.state.isOpen && $0.owns(job.id) }
    }

    /// A job of an open errand the person asked to lead to the merge («Вести с «Главным»»): its review, fixes and
    /// conflicts go on by themselves also without trust; the merge needs `onAutopilot`.
    func ledErrandJob(_ job: Job) -> Bool {
        job.pipeline == nil && !job.fromPipeline && chiefErrands().list.contains { $0.state.isOpen && $0.isLed && $0.owns(job.id) }
            && folders(job).count == 1 && !isForeign(job) && !isScheduled(job)
    }

    /// The check the person saw when turning on what lets this job merge: of two, the one that matches.
    private func approvedVerify(_ job: Job, now verify: String) -> String? {
        let seen = [allows(.merge, job) ? dangerMode().grant(job.cwd.path, now: Date())?.verify : nil,
                    trusted(job) ? chiefTrust().grant(job.cwd.path, now: Date())?.verify : nil].compactMap { $0 }
        return seen.first { $0 == verify } ?? seen.first
    }

    /// Why an automatic merge must stop: what allowed it may have changed while the check ran. nil = go on.
    func autopilotRefusal(_ job: Job) -> String? {
        if paused || !onAutopilot(job) { return "автопилот выключен" }
        let verify = MergeRunner.command(job.cwd)
        return verify.isEmpty || approvedVerify(job, now: verify) != verify ? Autopilot.verifyChangedReason : nil
    }

    /// Trust was given, confirmed anew or taken back.
    func chiefTrustChanged() {
        for job in jobs where trustedErrandJob(job) { unpark(job, [Autopilot.verifyChangedReason]) }
        save()
        pump()
    }

    /// Moves every finished branch one step on. Called from `pump`, i.e. after every queue event.
    func autopilot() {
        guard !autopiloting, mergeBatch == nil else { return }
        autopiloting = true
        defer { autopiloting = false }
        for job in jobs where job.kind == .runTask && job.parentID == nil && job.state == .done && job.awaitsMerge
            && job.auto.parked == nil && !job.worktreeBusy {
            if let h = job.autoHold, h > Date() { continue }
            if !job.repos.isEmpty || job.isGroup {
                // Merging several repositories isn't atomic: the person does it.
                if dangerMode().grant(job.cwd.path, now: Date())?.autopilot == true
                    || trustedErrandJob(job) {
                    job.auto.parked = "несколько репозиториев — слей вручную"
                    autoNote(job, "отложено: несколько репозиториев")
                    save()
                }
                continue
            }
            guard onAutopilot(job) || ledErrandJob(job), !isFrozen(job) else { continue }
            autopilotStep(job)
        }
        reportAutopilot()
    }

    /// nil: the task is frozen.
    func autopilotFacts(_ job: Job) -> Autopilot.Facts? {
        var f = Autopilot.Facts()
        f.ready = !hasActiveChild(job) && !job.isActive
        let task = job.taskPath.flatMap { Codec.task(at: URL(fileURLWithPath: $0)) }
        // Right after a launch the projects aren't read yet.
        if task?.frozenMark == true { return nil }
        f.taskDone = task?.status == .done
        f.awaitsAnswers = awaitsAnswers(job) || task.map { !AgentQuestions.open(in: $0.body, done: f.taskDone).isEmpty } ?? false
        f.livePR = job.hasLivePR
        f.rolledBack = !job.rolledBack.isEmpty
        f.verify = MergeRunner.command(job.cwd)
        f.needsMac = job.worktree.map { MergeRunner.needsMac(f.verify, in: $0.path) } ?? false
        f.approvedVerify = approvedVerify(job, now: f.verify)
        // Nothing merges without the right: up to the merge the check isn't needed (`autopilotStep`).
        if !onAutopilot(job), ledErrandJob(job) { f.approvedVerify = f.verify }
        f.taskCheck = taskGate(job)?.decide().refusal?.why
        f.verdict = job.verdict.map { $0 == .ok ? .ok : .issues }
        f.reviewFixed = job.reviewFixed
        f.mergeConflict = job.mergeFailed
        f.checkRed = job.mergeCheck?.state == .red
        f.reviews = job.auto.reviews
        f.fixes = job.auto.fixes
        f.repairs = job.auto.repairs
        f.merges = job.auto.merges
        return f
    }

    private func autopilotStep(_ job: Job) {
        guard let f = autopilotFacts(job) else { return }
        switch Autopilot.step(f) {
        case .wait: break
        case .park(let why):
            job.auto.parked = why
            job.worktreeNote = Self.parkedNote(why)
            autoNote(job, "отложено: " + why)
            if f.taskCheck != nil { refreshTaskCheck(job) }
            save()
        case .review:
            job.auto.reviews += 1
            autoNote(job, "ревью")
            requestReview(job)
        case .fixReview:
            job.auto.fixes += 1
            autoNote(job, "исправление замечаний ревью \(job.auto.fixes)/\(Autopilot.maxFixes)")
            requestFix(job)
        case .resolveConflict where !canResolve(job):
            job.auto.parked = "конфликт с main: агент на сервере его не разрешает"
            job.worktreeNote = "Автопилот отложил: " + job.auto.parked!
            autoNote(job, "отложено: " + job.auto.parked!)
        case .resolveConflict:
            job.auto.repairs += 1
            autoNote(job, "разрешение конфликта с main")
            requestResolve(job)
        case .fixCheck:
            job.auto.repairs += 1
            autoNote(job, "исправление проверки вместе с main")
            requestMergeFix(job)
        case .merge:
            // A led job of a project without trust: the person merges.
            if onAutopilot(job) { startAutoMerge(job) }
        }
    }

    /// One branch of a project at a time. False: another merge or a git operation goes there.
    @discardableResult
    func startAutoMerge(_ job: Job) -> Bool {
        let folder = job.cwd.standardizedFileURL.path
        guard !gitBusy(around: job.cwd), !jobs.contains(where: { $0.mergePhase != nil && $0.cwd.standardizedFileURL.path == folder }),
              autoMerging.insert(folder).inserted else { return false }
        Task { @MainActor in
            let ok = await self.mergeNow(job, ask: false, automatic: true)
            self.autoMerging.remove(folder)
            self.autopilotMerged(job, ok)
        }
        return true
    }

    private func autopilotMerged(_ job: Job, _ ok: Bool) {
        if ok {
            autoNote(job, "слито в main")
            autoReport[job.cwd.path, default: []].append(job.title)
        } else if job.mergeCheck?.state != .red, !job.mergeFailed {
            if job.mergeWaits {
                // Uncommitted files in main are the person's or another agent's: never touched, tried again later.
                job.autoHold = Date().addingTimeInterval(60)
                DispatchQueue.main.asyncAfter(deadline: .now() + 61) { [weak self] in self?.pump() }
            } else {
                job.auto.merges += 1
            }
        }
        save()
        pump()
    }

    /// The person wants it tried again.
    func resumeAutopilot(_ job: Job) {
        job.auto = AutoSteps()
        job.autoHold = nil
        job.worktreeNote = ""
        save()
        pump()
    }

    static func parkedNote(_ why: String) -> String { "Автопилот отложил: " + why }

    private func autoNote(_ job: Job, _ text: String) { job.log.append("⚙︎ Автопилот: " + text) }

    /// One notification when a project has nothing left to do.
    private func reportAutopilot() {
        for (path, merged) in autoReport {
            let mine = jobs.filter { $0.cwd.path == path }
            guard !mine.contains(where: { $0.isActive || $0.mergePhase != nil }), !autoMerging.contains(URL(fileURLWithPath: path).standardizedFileURL.path),
                  !mine.contains(where: { $0.awaitsMerge && $0.auto.parked == nil && $0.state == .done && onAutopilot($0) && !isFrozen($0) }) else { continue }
            autoReport[path] = nil
            let parked = mine.filter { $0.awaitsMerge && $0.auto.parked != nil }
            let failed = mine.filter { $0.state == .failed && $0.parentID == nil }
            var body = parked.map { "\($0.title): \($0.auto.parked ?? "")" } + failed.map { "\($0.title): не выполнена" }
            if body.isEmpty { body = merged }
            Notifier.shared.post(title: "Автопилот: слито \(merged.count), отложено \(parked.count + failed.count)",
                                 body: body.prefix(6).joined(separator: "\n"))
        }
    }
}
