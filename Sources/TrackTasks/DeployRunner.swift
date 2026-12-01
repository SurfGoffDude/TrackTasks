import Foundation
import os
import TrackTasksCore

/// `deploy:` of about.md, from the main folder: one deploy per project, `verify` of the commit first, written down before
/// the command starts. The button of the project and «Главный» both come here.
@Observable @MainActor
final class DeployRunner {
    static let shared = DeployRunner()
    nonisolated static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("TrackTasks/deploys.json")
    }

    struct Failure: LocalizedError { var errorDescription: String? }

    /// What goes on in a project now.
    struct Live {
        var target: String
        var phase: String
        /// Shown and given to «Главный»: `raw` through `Redactor`.
        var log = ""
        /// Not cleaned yet: a secret may be cut by chunks.
        var raw = ""
        var record: UUID?
        var pid: pid_t?
        var stopped = false
    }

    /// What the folder looks like now; collected off the main thread.
    struct Observed: Sendable {
        var targets: [DeployTarget]
        var files: [String: String]
        var dirty: [String]
        var operation: String?
        var commit: String
        var verify: String
    }

    private(set) var ledger: DeployLedger
    private(set) var live: [String: Live] = [:]
    /// The last word about a project's deploy that isn't in the ledger: a refusal after the check.
    private(set) var notes: [String: String] = [:]
    let problem: String?
    @ObservationIgnored let approvals: DeployStore
    @ObservationIgnored private let url: URL
    @ObservationIgnored private let timeout: TimeInterval
    @ObservationIgnored private let isContainer: @Sendable (URL) -> Bool
    /// «Остановить» for the thread that waits for the check.
    @ObservationIgnored private let stopFlags = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    init(url: URL = DeployRunner.defaultURL, approvals: DeployStore = .shared, timeout: TimeInterval = DeployCommands.timeout,
         isContainer: @escaping @Sendable (URL) -> Bool = { ContainerStore.shared.isContainer($0) }) {
        self.url = url
        self.approvals = approvals
        self.timeout = timeout
        self.isContainer = isContainer
        let r = DeployLedger.load(url)
        ledger = r.ledger
        problem = r.problem
        if let p = r.problem { StorageIssues.shared.report(p) }
    }

    static func key(_ project: URL) -> String { DeployLedger.key(project) }

    /// For `RestartGate`.
    var busy: [UpdatePolicy.Busy] {
        live.keys.sorted().map { .deploy("«\(live[$0]!.target)» \(($0 as NSString).lastPathComponent)") }
    }

    func isRunning(_ project: URL) -> Bool { live[Self.key(project)] != nil }

    // MARK: Facts

    nonisolated static func observe(_ project: URL) -> Observed {
        let targets = DeployCommands.load(projectAt: project)
        let files = Set(targets.flatMap { DeployCommands.namedFiles($0.command, in: project) }).sorted()
        let commit = Git.run(["rev-parse", "HEAD"], in: project)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let status = Git.run(["status", "--porcelain", "-z", "-uall"], in: project)
        return Observed(targets: targets, files: DeployCommands.fingerprint(files, in: project),
                        dirty: DirtyFiles.significant(DirtyFiles.parsePorcelainZ(status ?? "")) + (status == nil && !commit.isEmpty ? ["git status не ответил"] : []),
                        operation: commit.isEmpty ? nil : GitBranches.operation(project, git: DiffLoader.runEnv),
                        commit: commit, verify: MergeRunner.command(project))
    }

    /// Files of this target only.
    static func files(_ o: Observed, _ t: DeployTarget, _ project: URL) -> [String: String] {
        o.files.filter { DeployCommands.namedFiles(t.command, in: project).contains($0.key) }
    }

    func status(_ t: DeployTarget, project: URL, _ o: Observed) -> DeployApprovals.Status {
        approvals.approvals.status(t, project: project, files: Self.files(o, t, project))
    }

    func facts(_ t: DeployTarget, project: URL, _ o: Observed, ignoringLive: Bool = false) -> DeployGate.Facts {
        DeployGate.Facts(status: status(t, project: project, o), container: isContainer(project), dirty: o.dirty, operation: o.operation,
                         commit: o.commit, verify: o.verify, verifyPassed: ledger.verifyPassed(project, commit: o.commit, command: o.verify),
                         running: !ignoringLive && isRunning(project), unknown: ledger.isUnknown(project, t.name))
    }

    /// The person confirms the text and the files as they are now.
    func approve(_ t: DeployTarget, project: URL) async {
        let o = await OwnThread.run { Self.observe(project) }
        guard let now = o.targets.first(where: { $0.name == t.name }), now == t else { return }
        approvals.approve(t, project: project, files: Self.files(o, t, project))
    }

    // MARK: Run

    /// nil = started; the end comes to `onEnd` (ok, text). `onBegin` is called right before the command and may refuse.
    func start(_ target: String, project: URL, onBegin: @escaping @MainActor () throws -> Void = {},
               onEnd: @escaping @MainActor (Bool, String) -> Void = { _, _ in }) async -> String? {
        if let p = problem { return p }
        let key = Self.key(project)
        guard live[key] == nil else { return "деплой проекта уже идёт" }
        live[key] = Live(target: target, phase: "подготовка")
        stopFlags.withLock { _ = $0.remove(key) }
        notes[key] = nil
        let o = await OwnThread.run { Self.observe(project) }
        guard let t = o.targets.first(where: { $0.name == target }) else {
            live[key] = nil
            return "в about.md нет цели deploy «\(target)»"
        }
        switch DeployGate.check(facts(t, project: project, o, ignoringLive: true)) {
        case .refuse(let why):
            live[key] = nil
            return why
        case .allow, .needsVerify: break
        }
        Task { await run(t, project: project, o, onBegin: onBegin, onEnd: onEnd) }
        return nil
    }

    private func run(_ t: DeployTarget, project: URL, _ o: Observed,
                     onBegin: @MainActor () throws -> Void, onEnd: @MainActor (Bool, String) -> Void) async {
        let key = Self.key(project)
        func end(_ ok: Bool, _ text: String) {
            live[key] = nil
            notes[key] = text
            onEnd(ok, text)
        }
        var o = o
        if case .needsVerify = DeployGate.check(facts(t, project: project, o, ignoringLive: true)) {
            live[key]?.phase = "проверка verify"
            let command = o.verify, commit = o.commit
            let flags = stopFlags
            let r: Verify.Result? = await OwnThread.run {
                guard let lock = Verify.acquire(project, cancelled: { flags.withLock { $0.contains(key) } }) else { return nil }
                defer { lock.unlock() }
                return Verify.execute(command, in: project)
            }
            guard let r else { return end(false, "остановлено до деплоя") }
            live[key]?.log = Redactor().clean(r.output).text
            guard r.ok else { return end(false, "verify для этого коммита не прошла") }
            change { $0.passed(project, commit: commit, command: command) }
            // The folder may have changed while the check went on.
            o = await OwnThread.run { Self.observe(project) }
        }
        guard let now = o.targets.first(where: { $0.name == t.name }), now == t else { return end(false, "команда deploy изменилась") }
        if case .refuse(let why) = DeployGate.check(facts(t, project: project, o, ignoringLive: true)) { return end(false, why) }
        if case .needsVerify = DeployGate.check(facts(t, project: project, o, ignoringLive: true)) { return end(false, "коммит изменился во время проверки") }
        if live[key]?.stopped != false { return end(false, "остановлено до деплоя") }
        do { try onBegin() } catch { return end(false, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription) }
        let record = DeployLedger.Record(project: key, target: t.name, command: t.command, commit: o.commit, started: Date())
        // Not written = not started.
        do { try save { $0.begin(record) } } catch { return end(false, "журнал деплоя не записан: \(error.localizedDescription)") }
        live[key]?.record = record.id
        live[key]?.phase = "деплой"
        live[key]?.log = ""
        live[key]?.raw = ""

        let command = t.command, timeout = timeout, flags = stopFlags
        let result = await OwnThread.run { [weak self] () -> Worktrees.Result in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", command]
            p.currentDirectoryURL = project
            return TimedProcess.run(p, timeout: timeout, killTree: true, outputLimit: 200_000, onStart: { p in
                let pid = p.processIdentifier
                // «Остановить» before the pid was known.
                if flags.withLock({ $0.contains(key) }) { Self.kill(pid) }
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    self?.live[key]?.pid = pid
                    if self?.live[key]?.stopped == true { Self.kill(pid) }
                } }
            }, onOutput: { chunk in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.append(key, chunk) } }
            })
        }
        let stopped = live[key]?.stopped == true
        let log = RunCommands.trimLog(Redactor().clean(RunCommands.plain(result.out + (result.err.isEmpty ? "" : "\n" + result.err))).text, limit: 20_000)
            + (stopped ? "\n[остановлено человеком]" : "")
        let ok = result.ok && !stopped
        keep { $0.finish(record.id, ok: ok, log: log, now: Date()) }
        end(ok, ok ? "деплой «\(t.name)» выполнен" : stopped ? "деплой «\(t.name)» остановлен" : "деплой «\(t.name)» не удался")
    }

    private func append(_ key: String, _ chunk: String) {
        guard live[key] != nil else { return }
        live[key]!.raw = RunCommands.trimLog(live[key]!.raw + RunCommands.plain(chunk), limit: 40_000)
        live[key]!.log = Redactor().clean(live[key]!.raw).text
    }

    /// With its children.
    func stop(_ project: URL) {
        let key = Self.key(project)
        guard live[key] != nil else { return }
        live[key]!.stopped = true
        stopFlags.withLock { _ = $0.insert(key) }
        if let pid = live[key]!.pid { Self.kill(pid) }
    }

    nonisolated private static func kill(_ pid: pid_t) {
        ProcessTree.killTree(pid)
        Darwin.kill(pid, SIGTERM)
    }

    /// The person says what came of a deploy cut off by a restart.
    func resolve(_ id: UUID, happened: Bool) throws { try save { $0.resolve(id, happened: happened, now: Date()) } }

    // MARK: Ledger

    /// Written first, then kept.
    private func save(_ body: (inout DeployLedger) -> Void) throws {
        if let p = problem { throw Failure(errorDescription: p) }
        var next = ledger
        body(&next)
        if let warning = try next.save(url) { StorageIssues.shared.report(warning) }
        ledger = next
    }

    /// It has happened already.
    private func keep(_ body: (inout DeployLedger) -> Void) {
        do { try save(body) } catch {
            body(&ledger)
            StorageIssues.shared.report("Не удалось записать \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func change(_ body: (inout DeployLedger) -> Void) { keep(body) }
}
