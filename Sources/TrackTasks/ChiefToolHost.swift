import Foundation
import os
import TrackTasksCore

/// Carries out the tools of «Главный». Order of a call: disk and git off the main thread → facts and
/// `ChiefPolicy` → the action, with nothing awaited between the last two.
@MainActor
final class ChiefToolHost {
    private let queue: JobQueue
    private let errands: ChiefErrandStore
    private let roots: @MainActor () -> (root: URL, extras: [String])
    /// A message of the chat by id: its text and who wrote it come from the app, never from the model.
    private let message: @MainActor (String) -> ChiefErrand.Message?
    private let ensureGit: @MainActor (_ projectID: String) -> String?
    private let deploys: DeployRunner
    /// The commands the person confirmed.
    private let approvals: @MainActor () -> ScriptApprovals
    private let startServers: @MainActor ([RunCommand], URL) -> Void
    private let stop: ChiefStopStore
    private let journal: ChiefJournal

    init(queue: JobQueue, errands: ChiefErrandStore, roots: @escaping @MainActor () -> (root: URL, extras: [String]),
         message: @escaping @MainActor (String) -> ChiefErrand.Message?,
         ensureGit: @escaping @MainActor (_ projectID: String) -> String? = { _ in nil }, deploys: DeployRunner? = nil,
         approvals: @escaping @MainActor () -> ScriptApprovals = { ScriptStore.approvals },
         startServers: @escaping @MainActor ([RunCommand], URL) -> Void = { DevServers.shared.start($0, in: $1, main: $1) },
         stop: ChiefStopStore? = nil, journal: ChiefJournal = ChiefJournal(url: ChiefStopStore.journalURL)) {
        self.stop = stop ?? .shared
        self.journal = journal
        self.deploys = deploys ?? .shared
        self.queue = queue
        self.errands = errands
        self.roots = roots
        self.message = message
        self.ensureGit = ensureGit
        self.approvals = approvals
        self.startServers = startServers
    }

    var tools: [ChiefTool] { ChiefTools.make { try await self.run($0) } }
    var channel: ChiefChannel { ChiefChannel(tools: tools) }

    private var tasks: ChiefTasks {
        let r = roots()
        return ChiefTasks(root: r.root, extras: r.extras)
    }

    private func run(_ c: ChiefCall) async throws -> ChiefAnswer {
        let errand = c.tool == .errandStart || c.tool == .leadTask ? nil : c.string("errand").flatMap { UUID(uuidString: $0) }
        // Stopped: nothing is changed, not even the errand's journal.
        if !c.tool.readOnly, stop.stopped { throw ChiefRefusal.human(ChiefGuard.stoppedText) }
        let journal = journal
        do {
            let a = try await ChiefGuard.run(c.tool, stop: stop.state, errand: errand.flatMap { errands.errands[$0] }, action: c.summary,
                                             now: { Date() }, write: { try journal.append($0) },
                                             lost: { t in Task { @MainActor in StorageIssues.shared.report(t) } }) {
                // «Стоп всё» pressed while the line «before» was written.
                if !c.tool.readOnly, stop.stopped { throw ChiefRefusal.human(ChiefGuard.stoppedText) }
                return try await perform(c, errand)
            }
            if let errand, !c.tool.readOnly || !stop.stopped { errands.note(errand, "\(c.tool.rawValue): выполнено") }
            return a
        } catch {
            if let errand, !stop.stopped { errands.note(errand, "\(c.tool.rawValue): \(Self.text(error))") }
            throw error
        }
    }

    private static func text(_ e: Error) -> String { (e as? QueueFailure)?.message ?? e.localizedDescription }

    private func perform(_ c: ChiefCall, _ errand: UUID?) async throws -> ChiefAnswer {
        // These make the errand themselves.
        if !c.tool.readOnly, c.tool != .errandStart, c.tool != .leadTask { _ = try open(errand) }
        switch c.tool {
        case .listProjects, .listTasks, .showTask, .readAbout, .readSpec, .gitStatus, .gitLog: return try await read(c)
        case .queueList: return try await queueList(c)
        case .queueLog: return try await queueLog(c)
        case .diffStat: return try await diffStat(c)
        case .createTask, .updateTask, .completeTask: return try await editTask(c, errand!)
        case .editDoc: return try await editDoc(c, errand!)
        case .errandStart: return try await startErrand(c)
        case .leadTask: return try await leadTool(c)
        case .serverStatus: return try await serverStatus(c)
        case .serverStart, .serverStop: return try await servers(c, errand!)
        case .push: return try await push(c, errand!)
        case .errandAdd, .errandFinish, .askHuman:
            let keys = await off { $0.knownKeys() }
            return try changeErrand(c, errand!, keys)
        case .queueAdd: return try await queueAdd(c, errand!)
        case .deploy: return try await deploy(c, errand!)
        case .deployStatus: return try await deployStatus(c)
        case .queueRetry, .queueCancel, .replyAgent, .answerQuestions, .approvePlan, .reworkPlan, .answerPermission,
             .review, .fix, .resolveConflict, .merge:
            let known = await off { $0.known() }
            return try await act(c, errand!, known)
        }
    }

    // MARK: Facts

    private func off<T: Sendable>(_ work: @escaping @Sendable (ChiefTasks) throws -> T) async throws -> T {
        let t = tasks
        return try await OwnThread.run { Result { try work(t) } }.get()
    }

    private func off<T: Sendable>(_ work: @escaping @Sendable (ChiefTasks) -> T) async -> T {
        let t = tasks
        return await OwnThread.run { work(t) }
    }

    @discardableResult
    private func open(_ id: UUID?) throws -> ChiefErrand {
        // Nothing may begin when it can't be written down.
        if errands.problem != nil { throw ChiefErrandStore.Stopped() }
        // «Стоп всё» pressed while the call waited.
        if stop.stopped { throw ChiefRefusal.human(ChiefGuard.stoppedText) }
        guard let id, let e = errands.errands[id], e.state.isOpen else { throw ChiefErrands.Refusal.noErrand }
        return e
    }

    /// What isn't about a run is given as the forbidding one.
    private func facts(known: Bool, folders: [URL] = [], errand: UUID? = nil, _ job: Job? = nil) -> ChiefPolicy.Facts {
        let trust = queue.chiefTrust(), now = Date()
        func trusted(_ list: [URL]) -> Bool { !list.isEmpty && list.allSatisfy { trust.isTrusted($0.path, now: now) } }
        guard let job else {
            return .init(knownProject: known, ownRun: false, trusted: trusted(folders), verifyApproved: false, foreign: true, scheduled: true,
                         pipeline: true, ownWorktree: false, severalRepos: true, reviewOK: false, verifyPassed: false, commandConfirmed: false,
                         request: .notAsked("не проверяется"), permission: .ask("не проверяется"))
        }
        let task = queue.group(job), all = queue.folders(job)
        let own = errand.flatMap { errands.errands[$0] }.map { e in e.owns(job.id) || job.parentID.map(e.owns) == true } ?? false
        return .init(knownProject: known, ownRun: own, trusted: trusted(all),
                     verifyApproved: trust.mayMerge(task.cwd.path, verify: MergeRunner.command(task.cwd), now: now),
                     foreign: queue.isForeign(job) || queue.isForeign(task), scheduled: queue.isScheduled(job) || queue.isScheduled(task),
                     pipeline: task.pipeline != nil || task.fromPipeline || !job.pipelineStep.isEmpty,
                     ownWorktree: job.worktree != nil, severalRepos: all.count > 1 || task.isGroup || !task.repos.isEmpty,
                     reviewOK: reviewOK(task), verifyPassed: !task.verifyFailed && task.mergeCheck?.state != .red, commandConfirmed: false,
                     request: .notAsked("не проверяется"), permission: .ask("не проверяется"))
    }

    /// «ОК» about the code as it is: a review that isn't in the queue any more, or is older than a fix, says nothing.
    private func reviewOK(_ task: Job) -> Bool {
        guard task.verdict == .ok, let last = queue.jobs.lastIndex(where: { $0.parentID == task.id && $0.kind == .review && $0.state == .done }) else { return false }
        return !queue.jobs[last...].contains { $0.parentID == task.id && $0.kind == .fix }
    }

    private func gate(_ action: ChiefPolicy.Action, _ f: ChiefPolicy.Facts) throws {
        if let r = ChiefRefusal(ChiefPolicy.decide(action, f)) { throw r }
    }

    private func isKnown(_ job: Job, _ known: Set<String>) -> Bool { known.contains(job.realCwd) }

    private func find(_ ref: String, _ errand: UUID?) throws -> Job {
        if let id = UUID(uuidString: ref) {
            if let j = queue.job(id) { return j }
            // Replaced by its repeat.
            let chain = errand.flatMap { errands.errands[$0] }?.tasks.first { $0.jobs.contains(id) }?.jobs ?? []
            if let j = chain.reversed().lazy.compactMap({ self.queue.job($0) }).first { return j }
        }
        return try queue.queueFind(ref)
    }

    // MARK: Reading

    private func read(_ c: ChiefCall) async throws -> ChiefAnswer {
        var entry: ProjectScan.Entry?
        if let ref = c.string("project") { entry = await off { $0.entry(ref) } }
        try gate(.read, facts(known: entry != nil || c.string("project") == nil))
        switch c.tool {
        case .listProjects: return await off { $0.projects() }
        case .listTasks: return try await off { try $0.list(c) }
        case .showTask: return try await off { try $0.show(c) }
        case .gitStatus:
            let url = entry!.url
            return try await off { _ in try Self.status(url) }
        case .gitLog:
            let url = entry!.url, limit = c.int("limit") ?? 20
            return try await off { _ in try Self.log(url, limit) }
        default:
            let url = entry!.url
            return try await off { try $0.doc(c, url) }
        }
    }

    nonisolated private static func status(_ url: URL) throws -> ChiefAnswer {
        guard let i = Git.info(url) else { throw ChiefRefusal.failed("в папке проекта нет git или он не отвечает") }
        let st = Git.run(["status", "--porcelain", "-z"], in: url)
        return ChiefAnswer(["branch": i.branch, "ahead": i.ahead, "behind": i.behind, "upstream": i.hasUpstream, "lastCommit": i.lastCommit,
                            "dirty": i.dirty, "files": Array(DirtyFiles.parsePorcelainZ(st ?? "").prefix(100))])
    }

    private func json(_ j: Job, reason: Bool = true) -> [String: Any] {
        let q = queue.queueJob(j, reason: reason)
        var o: [String: Any] = ["id": q.id, "kind": q.kind, "state": q.state, "title": q.title, "project": q.project, "awaitsMerge": q.awaitsMerge]
        func put(_ k: String, _ s: String) { if !s.isEmpty { o[k] = String(s.prefix(2000)) } }
        put("task", q.taskFile ?? "")
        put("lastLine", q.lastLine)
        put("waitReason", q.waitReason)
        put("parent", j.parentID?.uuidString ?? "")
        put("verdict", j.verdict?.rawValue ?? "")
        put("note", j.worktreeNote)
        put("parked", j.auto.parked ?? "")
        put("mergePhase", j.mergePhase == nil ? "" : "слияние идёт")
        if j.awaitingPlan { o["awaitingPlan"] = true }
        if j.merged { o["merged"] = true }
        if j.verifyFailed { o["verifyFailed"] = true }
        if j.mergeFailed { o["conflict"] = true }
        if queue.isFrozen(j) { o["frozen"] = true }
        if !j.permissions.isEmpty { o["requests"] = j.permissions.map { ["id": $0.id, "tool": $0.tool, "title": $0.title, "note": $0.note] } }
        if let q = j.questions, !q.open.isEmpty {
            o["questions"] = q.open.map { ["text": $0.text, "options": $0.options, "recommended": $0.recommended] as [String: Any] }
        }
        return o
    }

    private func queueList(_ c: ChiefCall) async throws -> ChiefAnswer {
        var entry: ProjectScan.Entry?
        if let ref = c.string("project") { entry = await off { $0.entry(ref) } }
        let known = await off { $0.known() }
        try gate(.read, facts(known: entry != nil || c.string("project") == nil))
        let url = entry?.url, real = await off { _ in url.map(TaskRepos.canonical) }
        let list = queue.jobs.filter { j in
            isKnown(j, known) && (real == nil || j.realCwd == real) && (c.bool("all") == true || j.isActive || j.awaitsMerge || queue.awaitsAnswers(j) || j.state == .failed)
        }
        return ChiefAnswer(["jobs": list.suffix(100).map { json($0) }, "total": list.count, "paused": queue.paused])
    }

    private func queueLog(_ c: ChiefCall) async throws -> ChiefAnswer {
        let known = await off { $0.known() }
        let job = try find(c.string("job") ?? "", nil)
        try gate(.read, facts(known: isKnown(job, known)))
        let log = job.log, review = job.review, head = json(job), n = c.int("tail") ?? 50
        let text = await OwnThread.run {
            // Cleaned whole: half of a key, or a key without its first line, isn't recognized.
            Redactor().clean(log.joined(separator: "\n")).text.split(separator: "\n", omittingEmptySubsequences: false).suffix(n).joined(separator: "\n")
        }
        var out: [String: Any] = ["job": head, "log": text]
        if !review.isEmpty { out["review"] = review }
        return ChiefAnswer(out)
    }

    /// Subjects only: `ChiefTools` cleans them.
    nonisolated private static func log(_ url: URL, _ limit: Int) throws -> ChiefAnswer {
        let r = DiffLoader.run(["-c", "core.quotepath=off", "log", "-n", String(limit), "--no-color", "--format=%h %cs %s"], in: url, max: 64 << 10)
        guard r.ok else { throw ChiefRefusal.failed("git log: \(r.err.prefix(500))") }
        let lines = r.out.split(separator: "\n").map { String($0.prefix(300)) }
        return ChiefAnswer(["commits": lines])
    }

    private func diffStat(_ c: ChiefCall) async throws -> ChiefAnswer {
        guard (c.string("project") == nil) != (c.string("job") == nil) else { throw ChiefRefusal.failed("нужен project или job") }
        if let ref = c.string("project") {
            let entry = await off { $0.entry(ref) }
            try gate(.read, facts(known: entry != nil))
            let url = entry!.url
            return try await off { _ in ChiefAnswer(["repos": [try Self.numstat(url, ["HEAD"])]]) }
        }
        let known = await off { $0.known() }
        let job = queue.group(try find(c.string("job")!, nil))
        try gate(.read, facts(known: isKnown(job, known)))
        let sites = job.members.compactMap { m in m.worktree.map { ($0.path, m.baseCommit.isEmpty ? "HEAD" : m.baseCommit) } }
        guard !sites.isEmpty else { return ChiefAnswer(["stat": job.diffStat, "repos": [Any]()]) }
        // Against the base: commits of the branch and what isn't committed yet.
        return try await off { _ in ChiefAnswer(["repos": try sites.map { try Self.numstat($0.0, [$0.1]) }]) }
    }

    nonisolated private static func numstat(_ dir: URL, _ what: [String]) throws -> [String: Any] {
        let r = DiffLoader.run(["-c", "core.quotepath=off"] + DiffCollector.diffArgs + ["--numstat"] + what + ["--"], in: dir, max: 1 << 20)
        guard r.ok else { throw ChiefRefusal.failed("git diff: \(r.err.prefix(500))") }
        let lines = r.out.split(separator: "\n")
        let files: [[String: Any]] = lines.prefix(300).map { l in
            let p = l.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            return ["file": p.last ?? "", "added": Int(p.first ?? "") ?? 0, "removed": p.count > 1 ? Int(p[1]) ?? 0 : 0]
        }
        return ["repo": dir.lastPathComponent, "files": files, "total": lines.count]
    }

    // MARK: Tasks

    private func editTask(_ c: ChiefCall, _ errand: UUID) async throws -> ChiefAnswer {
        let ref = c.string("project") ?? ""
        let entry = await off { $0.entry(ref) }
        try gate(.editTask, facts(known: entry != nil, folders: entry.map { [$0.url] } ?? []))
        let t = tasks
        if c.tool == .createTask {
            try open(errand)
            let r = try await TaskWrites.run { try t.create(c) }.get()
            guard !r.path.isEmpty else { throw ChiefRefusal.failed("задача создана, но путь не прочитан") }
            let path = URL(fileURLWithPath: r.path), folders = await taskFolders(Codec.task(at: path)?.repos ?? [], entry!.url)
            try errands.track(errand, task: path, folders: folders ?? [entry!.url], job: nil)
            return r.answer
        }
        let queue = queue, order = c.list("depends") != nil || c.list("files") != nil
        try open(errand)
        return try await TaskWrites.run {
            guard c.tool == .updateTask else { return try t.complete(c) }
            if order {
                // Asked here, not before the wait for other writes: a run could begin meanwhile.
                let path = try t.path(c)
                guard Self.onMain({ !queue.jobs.contains { $0.isActive && $0.taskPath == path } }) == true else {
                    throw ChiefRefusal.failed("у задачи идёт запуск: depends и files сейчас не меняются")
                }
            }
            return try t.update(c)
        }.get()
    }

    /// about.md or spectrack.md: written like a task, under the same gate.
    private func editDoc(_ c: ChiefCall, _ errand: UUID) async throws -> ChiefAnswer {
        let ref = c.string("project") ?? ""
        let entry = await off { $0.entry(ref) }
        try gate(.editTask, facts(known: entry != nil, folders: entry.map { [$0.url] } ?? []))
        let t = tasks, url = entry!.url
        try open(errand)
        return try await TaskWrites.run { try t.editDoc(c, url) }.get()
    }

    /// For the thread of `TaskWrites` only. nil = the main thread didn't answer: on quit it waits for the writes itself.
    nonisolated private static func onMain(_ ask: @escaping @MainActor @Sendable () -> Bool) -> Bool? {
        let answer = OSAllocatedUnfairLock<Bool?>(initialState: nil), done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            let a = MainActor.assumeIsolated(ask)
            answer.withLock { $0 = a }
            done.signal()
        }
        guard done.wait(timeout: .now() + 1) == .success else { return nil }
        return answer.withLock { $0 }
    }

    /// Project first; nil = `repos:` can't be resolved.
    private func taskFolders(_ repos: [String], _ project: URL) async -> [URL]? {
        guard !repos.isEmpty else { return [project] }
        let root = queue.projectsRoot()
        return await OwnThread.run {
            guard case .success(let f) = TaskRepos.resolve(repos, root: root, project: project) else { return nil }
            return [project] + f
        }
    }

    // MARK: Deploy

    private final class Box: @unchecked Sendable { var action: UUID? }

    private func deploy(_ c: ChiefCall, _ errand: UUID) async throws -> ChiefAnswer {
        let ref = c.string("project") ?? ""
        let entry = await off { $0.entry(ref) }
        let names = await off { t in ProjectScan.entries(root: t.root, extras: t.extras).map(\.url.lastPathComponent) }
        // Not a task's: no text from outside, no schedule, no pipeline. A request is the person's typed words only.
        var f = facts(known: entry != nil, folders: entry.map { [$0.url] } ?? [])
        f.foreign = false
        f.scheduled = false
        f.pipeline = false
        guard let url = entry?.url else { try gate(.deploy, f); throw ChiefRefusal.failed("проект не найден") }
        let o = await OwnThread.run { DeployRunner.observe(url) }
        let name = c.string("target") ?? DeployCommands.defaultName
        let e = try open(errand)
        if let t = o.targets.first(where: { $0.name == name }) { f.commandConfirmed = deploys.status(t, project: url, o).isConfirmed }
        f.request = ChiefRequest.check(quote: c.string("quote") ?? "", messageID: c.string("message") ?? "", errand: errand.uuidString,
                                       messages: e.requests, action: .deploy, project: url.lastPathComponent,
                                       current: e.projects.count == 1 ? (e.projects[0] as NSString).lastPathComponent : nil, projects: names)
        try gate(.deploy, f)
        guard o.targets.contains(where: { $0.name == name }) else { throw ChiefRefusal.failed("в about.md нет цели deploy «\(name)»") }
        let target = ChiefErrand.Target(.deploy, project: url.path, name: name)
        // What ChiefErrands.begin would say, before the check takes its time.
        for a in errands.errands.list.flatMap(\.actions) where a.target == target && a.isUnsettled {
            throw a.outcome == .unknown ? ChiefErrands.Refusal.unknown(target.title) : ChiefErrands.Refusal.busy(target.title)
        }
        try open(errand)
        let box = Box(), errands = errands
        if let why = await deploys.start(name, project: url, onBegin: { box.action = try errands.begin(errand, target) },
                                         onEnd: { ok, text in
                                             if let a = box.action { errands.finish(a, ok: ok, note: text) } else { errands.note(errand, "deploy: \(text)") }
                                         }) {
            throw ChiefRefusal.failed(why)
        }
        return ChiefAnswer(["result": "деплой «\(name)» начат: сначала verify, итог — в deploy_status"])
    }

    private func deployStatus(_ c: ChiefCall) async throws -> ChiefAnswer {
        let ref = c.string("project") ?? ""
        let entry = await off { $0.entry(ref) }
        try gate(.read, facts(known: entry != nil))
        let url = entry!.url
        let o = await OwnThread.run { DeployRunner.observe(url) }
        let live = deploys.live[DeployRunner.key(url)]
        let targets: [[String: Any]] = o.targets.map { t in
            var x: [String: Any] = ["name": t.name, "command": t.command, "confirmation": deploys.status(t, project: url, o).text]
            if let r = deploys.ledger.last(url, t.name) {
                x["last"] = ["outcome": r.outcome.rawValue, "commit": r.commit, "started": r.started.formatted(.iso8601),
                             "log": String(r.log.suffix(4000))] as [String: Any]
            }
            return x
        }
        var out: [String: Any] = ["targets": targets, "note": "содержимое скриптов, которые зовёт команда, не отслеживается"]
        if let live { out["running"] = ["target": live.target, "phase": live.phase, "log": String(live.log.suffix(4000))] }
        if let n = deploys.notes[DeployRunner.key(url)] { out["lastResult"] = n }
        return ChiefAnswer(out)
    }

    // MARK: Errands

    private func startErrand(_ c: ChiefCall) async throws -> ChiefAnswer {
        let id = c.string("message") ?? "", refs = c.list("projects") ?? []
        let entries = await off { t in refs.map { t.entry($0) } }
        try gate(.errand, facts(known: !entries.isEmpty && !entries.contains { $0 == nil }))
        if let e = errands.errand(message: id) { return errandAnswer(e.id) }
        guard let m = message(id) else { throw ChiefErrands.Refusal.notAPersonsMessage }
        let new = try errands.start(m, projects: entries.compactMap { $0?.url }, criterion: c.string("criterion") ?? "", limit: nil, session: nil)
        return errandAnswer(new)
    }

    private func errandAnswer(_ id: UUID) -> ChiefAnswer {
        ChiefAnswer(["errand": id.uuidString, "state": errands.errands[id]?.state.rawValue ?? ""])
    }

    private func changeErrand(_ c: ChiefCall, _ errand: UUID, _ keys: Set<String>) throws -> ChiefAnswer {
        let e = try open(errand)
        try gate(.errand, facts(known: keys.isSuperset(of: e.projects)))
        switch c.tool {
        case .errandAdd:
            let id = c.string("message") ?? ""
            if let other = errands.errand(message: id) {
                // A request of one errand must not become a right in another.
                guard other.id == errand else { throw ChiefRefusal.denied("сообщение уже в другом поручении") }
            } else {
                guard let m = message(id) else { throw ChiefErrands.Refusal.notAPersonsMessage }
                try errands.add(m, to: errand)
            }
        case .errandFinish:
            if !e.claimed { try errands.claim(errand) }
        default:
            let q = (c.string("question") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { throw ChiefRefusal.failed("пустой вопрос") }
            if e.question != q { try errands.ask(errand, q) }
        }
        return errandAnswer(errand)
    }

    // MARK: Queue

    private func queueAdd(_ c: ChiefCall, _ errand: UUID) async throws -> ChiefAnswer {
        let ref = c.string("project") ?? ""
        let entry = await off { $0.entry(ref) }
        // Not read before the app knows it.
        let project = await off { _ in entry.map { Codec.project(at: $0.url, category: $0.category ?? Store.extraCategory) } }
        var names: [String] = []
        for n in c.list("tasks") ?? [] where !names.contains(n) { names.append(n) }
        guard !names.isEmpty else { throw ChiefRefusal.failed("не указаны задачи") }
        // Dependencies may be queued too: every repository of all of them.
        var folders: [URL]? = entry.map { [$0.url] }
        if let project {
            let byName = Dictionary(project.tasks.map { ($0.fileName, $0) }, uniquingKeysWith: { a, _ in a })
            var seen = Set<String>(), stack = names
            while let n = stack.popLast() {
                guard seen.insert(n).inserted, let t = byName[n], t.status != .done else { continue }
                stack += t.depends
                guard let f = await taskFolders(t.repos, project.url) else { folders = nil; break }
                folders?.append(contentsOf: f)
            }
        }

        try open(errand)
        try gate(.enqueue, facts(known: entry != nil, folders: folders ?? []))
        guard let project else { throw ChiefRefusal.failed("проект не прочитан") }
        func path(_ name: String) -> String? { project.tasks.first { $0.fileName == name }?.id }
        var found: [Job] = [], missing: [String] = []
        for n in names {
            if let j = path(n).flatMap({ queue.blockingJob(forTask: $0) }) { found.append(j) } else { missing.append(n) }
        }
        let added = missing.isEmpty ? [] : try queue.queueAdd(missing, project: project, withDeps: c.bool("with_deps") == true, ensureGit: { self.ensureGit($0) })
        do {
            for j in added { try track(errand, j, own: true) }
            // Somebody else's run stays theirs: the errand follows the task, but may not cancel it.
            for j in found { try track(errand, j, own: false) }
        } catch {
            for j in added.reversed() { queue.cancel(j) }
            throw error
        }
        return ChiefAnswer(["jobs": (found + added).map { json($0) }, "added": added.map(\.id.uuidString)])
    }

    // MARK: Lead

    private func leadTool(_ c: ChiefCall) async throws -> ChiefAnswer {
        // The name as the app knows it: also an unambiguous part of it.
        let path = (try? await off { try $0.path(c) }) ?? ""
        let name = path.isEmpty ? c.string("task") ?? "" : URL(fileURLWithPath: path).lastPathComponent
        let r = try await lead(project: c.string("project") ?? "", task: name, message: c.string("message") ?? "", given: nil)
        return ChiefAnswer(["errand": r.errand.uuidString, "state": errands.errands[r.errand]?.state.rawValue ?? "", "jobs": r.jobs.map { json($0) }])
    }

    /// The person's «Вести с «Главным»» in the card of a task or in the queue: through the stop, the limit and the journal
    /// as a tool of the model. The press is the confirmation: no trust is asked for, but the message isn't typed,
    /// so it gives no right to push or deploy.
    func leadByPerson(project: URL, task: URL) async throws -> UUID {
        let m = ChiefErrand.Message(id: "lead-\(UUID().uuidString)", text: "Вести задачу \(task.lastPathComponent) до слияния", typed: false)
        if stop.stopped { throw ChiefRefusal.human(ChiefGuard.stoppedText) }
        let journal = journal
        return try await ChiefGuard.run(.leadTask, stop: stop.state, errand: nil, action: "кнопка: project=\(project.lastPathComponent); task=\(task.lastPathComponent)",
                                        now: { Date() }, write: { try journal.append($0) },
                                        lost: { t in Task { @MainActor in StorageIssues.shared.report(t) } }) {
            if stop.stopped { throw ChiefRefusal.human(ChiefGuard.stoppedText) }
            return try await lead(project: project.path, task: task.lastPathComponent, message: m.id, given: m).errand
        }
    }

    /// «Вести задачу»: an errand that ends by the merge of the task, with its dependencies that aren't done; what is
    /// missing goes to the queue, what is there already becomes the errand's. The autopilot does the rest.
    /// `given`: the person pressed the button, nil: the model asks with the id of the person's message.
    func lead(project ref: String, task name: String, message id: String, given: ChiefErrand.Message?) async throws -> (errand: UUID, jobs: [Job]) {
        let entry = await off { $0.entry(ref) }
        let project = await off { _ in entry.map { Codec.project(at: $0.url, category: $0.category ?? Store.extraCategory) } }
        guard let project else {
            try gate(.errand, facts(known: false))
            throw ChiefRefusal.failed("проект не прочитан")
        }
        guard let main = project.tasks.first(where: { $0.fileName == name }) else { throw ChiefRefusal.failed("нет задачи \(name) в проекте \(project.displayName)") }
        // The task and the dependencies that aren't done, with every repository of them.
        let byName = Dictionary(project.tasks.map { ($0.fileName, $0) }, uniquingKeysWith: { a, _ in a })
        var order: [TaskItem] = [], folders: [URL] = [], seen = Set<String>(), stack = [name]
        while let n = stack.popLast() {
            guard seen.insert(n).inserted, let t = byName[n], t.status != .done || n == name else { continue }
            order.append(t)
            stack += t.depends
            guard let f = await taskFolders(t.repos, project.url) else { throw ChiefRefusal.failed("\(n): repos не найдены") }
            folders += f
        }
        if given == nil {
            // The model: only where it may queue by itself.
            try gate(.errand, facts(known: true))
            try gate(.enqueue, facts(known: true, folders: folders))
        }
        if errands.problem != nil { throw ChiefErrandStore.Stopped() }

        var made = false
        let errand: UUID
        if let e = errands.leading(task: main.id) {
            errand = e.id
        } else if let e = errands.errand(message: id) {
            guard e.state.isOpen else { throw ChiefRefusal.failed("поручение этого сообщения уже закрыто") }
            try errands.lead(e.id)
            errand = e.id
        } else {
            guard let m = given ?? message(id) else { throw ChiefErrands.Refusal.notAPersonsMessage }
            errand = try errands.start(m, projects: [project.url], criterion: "Задача «\(main.title)» слита в main", limit: nil, session: nil, led: true)
            made = true
        }
        do {
            try open(errand)
            errands.note(errand, "Вести до слияния: \(name)")
            var found: [Job] = [], missing: [String] = []
            for t in order {
                if let j = queue.blockingJob(forTask: t.id) { found.append(j) } else if t.status != .done { missing.append(t.fileName) }
            }
            let added = missing.isEmpty ? [] : try queue.queueAdd(missing, project: project, withDeps: true, ensureGit: { self.ensureGit($0) })
            do {
                // Asked for this very task: a run already there becomes the errand's, also one queued by hand.
                for j in added + found { try track(errand, j, own: true) }
                if added.isEmpty, found.isEmpty {
                    try errands.track(errand, task: main.url, folders: [project.url], job: nil)
                }
            } catch {
                for j in added.reversed() { queue.cancel(j) }
                throw error
            }
            return (errand, found + added)
        } catch {
            // Nothing to lead: the new errand ends at once instead of waking «Главный».
            if made { try? errands.fail(errand, Self.text(error)) }
            throw error
        }
    }

    private func track(_ errand: UUID, _ j: Job, own: Bool) throws {
        guard let path = j.taskPath else { return }
        try errands.track(errand, task: URL(fileURLWithPath: path), folders: queue.folders(j), job: own ? j.id : nil)
    }

    private func act(_ c: ChiefCall, _ errand: UUID, _ known: Set<String>) async throws -> ChiefAnswer {
        try open(errand)
        let job = try find(c.string("job") ?? "", errand)
        var f = facts(known: isKnown(job, known), errand: errand, job)
        func done(_ note: String, _ j: Job? = nil) -> ChiefAnswer { ChiefAnswer(["result": note, "job": json(j ?? job)]) }
        func no(_ why: String) -> ChiefRefusal { .failed(why) }
        /// Its own run of a task: the rest are its reviews, fixes and replies.
        func task() throws {
            guard job.kind == .runTask, job.parentID == nil else { throw no("это не запуск задачи") }
        }
        func thawed() throws {
            if queue.isFrozen(job) || queue.frozenOnDisk(job) { throw ChiefRefusal.human("задача заморожена") }
        }
        func child(_ ok: (Job) -> Bool) -> Job? { queue.jobs.last { $0.parentID == job.id && $0.isActive && ok($0) } }

        switch c.tool {
        case .queueRetry:
            try gate(.enqueue, f)
            if job.isActive { return done("уже идёт") }
            if job.kind == .runTask, let j = job.taskPath.flatMap({ queue.blockingJob(forTask: $0) }) { return done("уже есть запуск", j) }
            if f.pipeline { throw ChiefRefusal.human("шаг пайплайна решает человек") }
            if job.state == .cancelled { throw ChiefRefusal.human("запуск отменён") }
            guard job.state == .failed, job.kind != .reply, !job.answering, !job.worktreeBusy, !queue.hasActiveChild(job), !job.hasLivePR else {
                throw no("запуск сейчас не повторить")
            }
            try thawed()
            queue.retry(job)
            guard let j = queue.jobs.last, !queue.jobs.contains(where: { $0 === job }) else { throw no("запуск не повторён") }
            if j.kind == .runTask {
                do { try track(errand, j, own: true) } catch {
                    queue.cancel(j)
                    throw error
                }
            }
            return done("повторён", j)

        case .queueCancel:
            try gate(.cancelRun, f)
            guard job.isActive else { return done("уже не выполняется") }
            queue.cancel(job)
            return done("отменяется")

        case .replyAgent:
            try gate(.answerAgent, f)
            try task()
            let text = (c.string("text") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let r = job.replies.last(where: { $0.text == text && $0.state == .active }), let j = queue.job(r.id) { return done("уже отправлено", j) }
            // It would write code without approval.
            if job.planPhase == .planning || job.planPhase == .awaiting { throw no("план не одобрен: для плана есть rework_plan") }
            if job.state == .cancelled { throw ChiefRefusal.human("запуск отменён") }
            try thawed()
            if let why = queue.replyBlocked(job) { throw no(why) }
            guard queue.sendReply(job, text: text), let j = queue.jobs.last else { throw no("пустое сообщение") }
            return done("отправлено", j)

        case .answerQuestions:
            try gate(.answerAgent, f)
            try task()
            // It would start the run anew, or repeat a step the person decides about.
            if job.state == .cancelled { throw ChiefRefusal.human("запуск отменён") }
            if job.pipeline?.gate?.kind == .trouble { throw ChiefRefusal.human("шаг пайплайна решает человек") }
            return try await answer(c, job)

        case .approvePlan:
            try gate(.approvePlan, f)
            try task()
            if job.planPhase == .approved { return done("план уже одобрен") }
            guard job.state == .pending, job.awaitingPlan, !job.answering else { throw no("план не ждёт одобрения") }
            try thawed()
            guard queue.refreshQuestions(job) else { throw no("файл задачи не прочитан") }
            if job.questions?.waits == true { throw no("в задаче есть вопросы без ответа") }
            let plan = job.taskPath.flatMap { Codec.task(at: URL(fileURLWithPath: $0)) }.map { MD.plan($0.body) } ?? ""
            guard !plan.isEmpty, ChiefTasks.planRev(plan) == c.string("plan_rev") else { throw no("план изменился: посмотри его через show_task") }
            queue.approvePlan(job)
            job.log.append("⚙︎ План одобрил «Главный»")
            return done("план одобрен")

        case .reworkPlan:
            try gate(.answerAgent, f)
            try task()
            if f.pipeline { throw ChiefRefusal.human("шаг пайплайна решает человек") }
            let comment = (c.string("comment") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if job.planPhase == .planning, job.planFeedback == comment, !comment.isEmpty { return done("план уже дорабатывается") }
            guard job.state == .pending, job.awaitingPlan, !job.answering, !comment.isEmpty else { throw no("план не ждёт согласования или комментарий пуст") }
            try thawed()
            queue.reworkPlan(job, comment: comment)
            return done("план на доработке")

        case .answerPermission:
            let allow = c.bool("allow") == true, request = job.permissions.first { $0.id == c.string("request") }
            if allow, let request {
                f.permission = ChiefPermission.check(agent: job.agentID, request, worktree: job.worktree?.path, foreign: f.foreign)
            }
            try gate(allow ? .approvePermission : .answerAgent, f)
            guard let request else { throw no("такого запроса уже нет") }
            queue.answer(job, request, allow: allow)
            return done(allow ? "разрешено один раз" : "отклонено")

        case .review:
            try gate(.followUp, f)
            try task()
            if let r = child({ $0.kind == .review }) { return done("ревью уже идёт", r) }
            try thawed()
            guard job.state == .done, !job.fullyMerged, job.hasWorktree || job.committed, !queue.hasActiveChild(job), queue.requestReview(job, step: nil),
                  let j = queue.jobs.last else { throw no("ревью сейчас не начать") }
            return done("ревью начато", j)

        case .fix:
            try gate(.followUp, f)
            try task()
            if let r = child({ $0.kind == .fix }) { return done("исправление уже идёт", r) }
            try thawed()
            guard job.state == .done, !job.fullyMerged, job.verdict == .issues, !job.reviewFixed else { throw no("неисправленных замечаний ревью нет") }
            guard queue.requestFix(job, step: nil), let j = queue.jobs.last else { throw no("исправление сейчас не начать") }
            return done("исправление начато", j)

        case .resolveConflict:
            try gate(.resolveConflict, f)
            try task()
            if let r = child({ $0.kind == .fix && $0.resolvesMerge }) { return done("конфликт уже разрешается", r) }
            try thawed()
            guard let repo = job.members.first(where: \.mergeFailed) else { throw no("конфликта с main нет") }
            let before = queue.jobs.count
            if !job.pipelineOpen { queue.requestResolve(repo) }
            guard queue.jobs.count > before, let j = queue.jobs.last else { throw no("конфликт сейчас не разрешить") }
            return done("агент разрешает конфликт", j)

        default:
            return try merge(job, f, done, task)
        }
    }

    private func merge(_ job: Job, _ f: ChiefPolicy.Facts, _ done: (String, Job?) -> ChiefAnswer, _ task: () throws -> Void) throws -> ChiefAnswer {
        // The branch is gone after it, so before the rights: nothing is done here.
        if f.knownProject, job.merged { return done("уже слита", nil) }
        try gate(.merge, f)
        try task()
        if job.mergePhase != nil { return done("слияние идёт", nil) }
        if queue.isFrozen(job) { throw ChiefRefusal.human("задача заморожена") }
        // Put off by the autopilot: the person resumes it.
        if let why = job.auto.parked { throw ChiefRefusal.human("автопилот отложил: \(why)") }
        guard !queue.paused, queue.onAutopilot(job), queue.mergeBatch == nil, job.state == .done, job.awaitsMerge, !job.worktreeBusy else {
            throw ChiefRefusal.failed("ветку сейчас не слить: пауза очереди, другая операция или нет готовой ветки")
        }
        guard let a = queue.autopilotFacts(job) else { throw ChiefRefusal.human("задача заморожена") }
        switch Autopilot.step(a) {
        case .merge: break
        case .park(let why): throw ChiefRefusal.human(why)
        case .wait: throw ChiefRefusal.failed("на ветке ещё идёт работа")
        case .review: throw ChiefRefusal.failed("нужно ревью")
        case .fixReview: throw ChiefRefusal.failed("есть замечания ревью")
        case .resolveConflict: throw ChiefRefusal.failed("конфликт с main")
        case .fixCheck: throw ChiefRefusal.failed("проверка вместе с main красная")
        }
        guard queue.startAutoMerge(job) else { throw ChiefRefusal.failed("в проекте уже идёт слияние или операция git") }
        return done("слияние началось, итог — в queue_list", nil)
    }

    // MARK: Servers and push

    private func serverJSON(_ s: DevServer, tail: Int) -> [String: Any] {
        var o: [String: Any] = ["name": s.command.name, "running": s.isRunning, "port": s.port]
        if s.isRunning, s.detectedPort != nil, let u = s.url { o["url"] = u.absoluteString }
        if let code = s.exitCode { o["exitCode"] = Int(code) }
        if let e = s.error { o["error"] = e }
        if tail > 0 { o["log"] = WorktreeScripts.tail(s.log, limit: 4000).split(separator: "\n", omittingEmptySubsequences: false).suffix(tail).joined(separator: "\n") }
        return o
    }

    private func serverStatus(_ c: ChiefCall) async throws -> ChiefAnswer {
        var entry: ProjectScan.Entry?
        if let ref = c.string("project") { entry = await off { $0.entry(ref) } }
        let known = await off { $0.known() }
        try gate(.read, facts(known: entry != nil || c.string("project") == nil))
        let tail = c.int("tail") ?? 20
        let all = DevServers.shared.servers.filter { path, _ in
            let url = URL(fileURLWithPath: path)
            return entry.map { TaskRepos.canonical($0.url) == TaskRepos.canonical(url) } ?? known.contains(TaskRepos.canonical(url))
        }
        let list = all.keys.sorted().map { path in
            ["project": path, "servers": all[path]!.map { serverJSON($0, tail: tail) }] as [String: Any]
        }
        return ChiefAnswer(["projects": list])
    }

    private func servers(_ c: ChiefCall, _ errand: UUID) async throws -> ChiefAnswer {
        try open(errand)
        let ref = c.string("project") ?? ""
        let entry = await off { $0.entry(ref) }
        var f = facts(known: entry != nil, folders: entry.map { [$0.url] } ?? [])
        guard c.tool == .serverStart else {
            try gate(.errand, f)
            let url = entry!.url, name = c.string("name")
            for s in DevServers.shared.servers(in: url) where name == nil || s.command.name == name { s.stop() }
            try errands.unwatchServer(errand, project: url.path, name: name)
            return ChiefAnswer(["result": "останавливается"])
        }
        let url = entry?.url
        let run = await off { _ in url.map { RunCommands.load(projectAt: $0) } }
        // Confirmed = the person saw exactly this text of the field: the commands are taken from the same reading.
        if let url, let run { f.commandConfirmed = !run.isEmpty && approvals().isRunApproved(run.field, project: url) }
        try gate(.startServer, f)
        guard let url, let run else { throw ChiefRefusal.failed("проект не найден") }
        if ContainerStore.shared.isContainer(url) { throw ChiefRefusal.denied("код контейнерной папки запускается только в контейнере") }
        let name = c.string("name")
        let commands = run.commands.filter { name == nil || $0.name == name }
        guard !commands.isEmpty else { throw ChiefRefusal.failed(name.map { "в run: нет команды \($0)" } ?? "в about.md нет run:") }
        startServers(commands, url)
        for cmd in commands { try errands.watchServer(errand, project: url.path, name: cmd.name) }
        let list = DevServers.shared.servers(in: url).filter { s in commands.contains { $0.name == s.command.name } }
        return ChiefAnswer(["result": "запущено, о готовности приложение разбудит само", "servers": list.map { serverJSON($0, tail: 0) }])
    }

    private func push(_ c: ChiefCall, _ errand: UUID) async throws -> ChiefAnswer {
        let e = try open(errand)
        let ref = c.string("project") ?? ""
        let entry = await off { $0.entry(ref) }
        let names = await off { $0.names() }
        let url = entry?.url
        var plan: GitOps.Outcome<GitBranches.PushPlan>?
        if let url { plan = await GitOps.pushPlan(url) }
        var f = facts(known: entry != nil, folders: url.map { [$0] } ?? [])
        // No run to ask about: what is known of the errand's own runs decides. The person's own messages aren't foreign.
        f.foreign = false; f.scheduled = false; f.pipeline = false
        for job in e.tasks.flatMap(\.jobs).compactMap({ queue.job($0) }) {
            let task = queue.group(job)
            f.foreign = f.foreign || queue.isForeign(job) || queue.isForeign(task)
            f.scheduled = f.scheduled || queue.isScheduled(job) || queue.isScheduled(task)
            f.pipeline = f.pipeline || task.pipeline != nil || task.fromPipeline || !job.pipelineStep.isEmpty
        }
        if let url {
            let name = url.lastPathComponent
            f.request = ChiefRequest.check(quote: c.string("quote") ?? "", messageID: c.string("message") ?? "", errand: errand.uuidString,
                                           messages: e.requests, action: .push, project: name,
                                           current: e.projects.count == 1 ? (e.projects[0] as NSString).lastPathComponent : nil,
                                           projects: names)
        }
        try gate(.push, f)
        guard let url, let plan else { throw ChiefRefusal.failed("проект не найден") }
        let p: GitBranches.PushPlan
        switch plan {
        case .failure(let x): throw ChiefRefusal.failed(x.message)
        case .success(let x): p = x
        }
        if let r = c.string("remote"), r != p.remote { throw ChiefRefusal.human("push пошёл бы в \(p.title), а не в \(r)") }
        if let b = c.string("branch"), b != p.branch { throw ChiefRefusal.human("push пошёл бы в \(p.title), а не из ветки \(b)") }
        // Nothing awaited since the check.
        let action = try errands.begin(errand, .init(.push, project: url.path))
        let result = await GitOps.push(p, in: url)
        switch result {
        case .failure(let x):
            errands.finish(action, ok: false, note: x.message)
            throw ChiefRefusal.failed("push не выполнен: \(x.message)")
        case .success:
            // «Pushed» is what the remote says, not what git printed.
            let seen = await Self.remoteHas(p, in: url)
            errands.finish(action, ok: seen == nil, note: seen ?? "")
            if let seen { throw ChiefRefusal.failed("push отработал, но remote его не подтвердил: \(seen). Проверь вручную, повтор безопасен") }
            return ChiefAnswer(["result": "отправлено и подтверждено remote: \(p.title)", "commits": p.commits])
        }
    }

    /// Nil = the remote branch is the local one; otherwise why that isn't known.
    private static func remoteHas(_ p: GitBranches.PushPlan, in dir: URL) async -> String? {
        await GitOps.background {
            let local = GitOps.git(["rev-parse", "--verify", "-q", "refs/heads/\(p.branch)"], dir, ["GIT_OPTIONAL_LOCKS": "0"], nil)
            let remote = GitOps.network(["ls-remote", p.remote, "refs/heads/\(p.target)"], dir)
            guard local.ok, remote.ok else { return "remote не ответил" }
            let want = String(decoding: local.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let got = String(decoding: remote.out, as: UTF8.self).split(whereSeparator: \.isWhitespace).first.map(String.init)
            return got == want ? nil : "на remote другой коммит"
        }
    }

    private func answer(_ c: ChiefCall, _ job: Job) async throws -> ChiefAnswer {
        guard let path = job.taskPath, queue.refreshQuestions(job), let t = Codec.task(at: URL(fileURLWithPath: path)) else {
            throw ChiefRefusal.failed("файл задачи не прочитан")
        }
        if queue.isFrozen(job) || t.frozenMark { throw ChiefRefusal.human("задача заморожена") }
        let all = AgentQuestions.parse(t.body)
        var left: JobQueue.Answers = []
        for p in c.pairs {
            guard let q = all.first(where: { AgentQuestions.sameQuestion($0.text, p.question) }) else { throw ChiefRefusal.failed("такого вопроса нет: \(p.question)") }
            if let old = q.answer {
                // An answer already given, maybe by the person, is never replaced.
                guard AgentQuestions.sameQuestion(old, p.answer) else { throw ChiefRefusal.failed("на вопрос уже есть ответ: \(q.text)") }
            } else { left.append(p) }
        }
        if left.isEmpty, job.questions?.written.isEmpty != false { return ChiefAnswer(["result": "уже отвечено", "job": json(job)]) }
        let r = left.isEmpty ? queue.continueWithAnswers(job) : await queue.submitAnswers(job, left)
        switch r {
        case .saved(let n): return ChiefAnswer(["result": n > 0 ? "записано, без ответа ещё \(n)" : "записано", "job": json(job)])
        case .continued: return ChiefAnswer(["result": "записано, агент продолжает"])
        case .refused(let why): throw ChiefRefusal.failed("ответы записаны, но агент не продолжил: \(why)")
        case .writeFailed(let why): throw ChiefRefusal.failed("ответы не записаны: \(why)")
        case .busy: throw ChiefRefusal.failed("агент работает или ответы уже отправляются")
        }
    }
}
