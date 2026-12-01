import Foundation
import TrackTasksCore

/// Stops an export from another thread; read between sessions.
final class ExportFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Projects whose `sessions/` the user agreed to fill (raw jsonl, may hold keys). Stored outside the projects.
@Observable @MainActor
final class SessionExportConsent {
    static let shared = SessionExportConsent(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TrackTasks/session-export-consent.json"))
    private(set) var projects: Set<String>
    @ObservationIgnored private let url: URL

    init(url: URL) {
        self.url = url
        projects = Set(StorageIssues.shared.load([String].self, from: url, decoder: JSONDecoder()) ?? [])
    }

    func has(_ project: String) -> Bool { projects.contains(project) }

    func grant(_ project: String) {
        guard projects.insert(project).inserted else { return }
        do { StorageIssues.shared.save(try JSONEncoder().encode(projects.sorted()), to: url) }
        catch { StorageIssues.shared.report("Не удалось закодировать согласия на выгрузку сессий: \(error.localizedDescription)") }
    }

    nonisolated static let warning = "Сырые jsonl не вычищаются: в них прочитанные файлы и вывод команд, возможно с ключами. .gitignore не защищает от git add -f, облачной синхронизации и архива папки."
}

/// Exports sessions of projects: one run per project at a time, later requests wait for it. Walking and writing
/// happen off the main thread; here only the state.
@Observable @MainActor
final class SessionExporter {
    static let shared = SessionExporter()

    struct Request: Hashable, Sendable {
        var project: URL
        var name: String
        var scope: SessionExportScope
        /// Write everything again, running and unchanged sessions too.
        var force = false
        /// Started by the app itself (auto export): never asks anything, waits for its turn, low priority.
        var auto = false
        /// Before a cleanup: does not wait for other auto exports.
        var immediate = false
        var key: String { project.path }
    }

    struct Loaded: Sendable {
        var sessions: [SessionDump.Session] = []
        var jobs: [SessionDump.PartialJob] = []
    }

    struct Active {
        var request: Request
        var flag: ExportFlag
        var done = 0
        var total = 0
        var task: Task<Void, Never>?
    }

    struct Report: Equatable {
        var scope: SessionExportScope
        var outcome: SessionDump.Outcome?
        var error: String?
        var finished: Date
        var note: String?
        var isError: Bool { error != nil || !(outcome?.errors.isEmpty ?? true) }

        var text: String {
            if let error { return error }
            if let note { return note }
            guard let o = outcome else { return "" }
            var s = (o.cancelled ? "Остановлено. " : "") + "Записано \(o.written), пропущено \(o.skipped)"
            if !o.errors.isEmpty {
                s += ", ошибок \(o.errors.count): " + o.errors.prefix(3).map { ($0.id.isEmpty ? "" : $0.id.prefix(8) + " — ") + $0.message }
                    .joined(separator: "; ")
            }
            return s
        }
    }

    /// A question before the start: the numbers and/or the consent.
    struct Confirm: Identifiable {
        let id = UUID()
        var request: Request
        var estimate: SessionDump.Estimate?
        var needsConsent: Bool
        /// Runs when the user agrees.
        var after: (() -> Void)?

        var message: String {
            var parts: [String] = []
            if let e = estimate {
                parts.append("Будет записано сессий: \(e.sessions), объём \(ByteCountFormatter.string(fromByteCount: e.bytes, countStyle: .file)).")
            }
            if needsConsent {
                parts.append(SessionExportConsent.warning + " Согласие запоминается для проекта «\(request.name)».")
            }
            return parts.joined(separator: "\n\n")
        }
    }

    struct ReportKey: Hashable { var project: String; var scope: SessionExportScope }

    typealias Load = @Sendable (Request) async -> Loaded
    /// `Loaded` is already cut to the request's scope.
    typealias Run = @Sendable (Request, Loaded, ExportFlag, @escaping @Sendable (Int, Int) -> Void) throws -> SessionDump.Outcome

    private(set) var active: [String: Active] = [:]
    private(set) var queued: [String: [Request]] = [:]
    /// Auto exports of all projects: one at a time, only when nothing else runs.
    private(set) var autoQueue: [Request] = []
    @ObservationIgnored private var waiters: [Request: [CheckedContinuation<Report?, Never>]] = [:]
    private(set) var reports: [ReportKey: Report] = [:]
    /// Grows with every finished export: views that look at the disk refresh by it.
    private(set) var revision = 0
    var confirm: Confirm?
    var consent: SessionExportConsent
    @ObservationIgnored var load: Load
    @ObservationIgnored var run: Run
    /// Called after each export (the auto export follows its result).
    @ObservationIgnored var onFinish: ((Request, Report) -> Void)?

    init(consent: SessionExportConsent? = nil, load: @escaping Load = { _ in Loaded() }, run: @escaping Run = SessionExporter.defaultRun) {
        self.consent = consent ?? .shared
        self.load = load
        self.run = run
    }

    nonisolated static let defaultRun: Run = { r, l, flag, progress in
        try SessionDump.run(project: r.project, name: r.name, sessions: l.sessions, jobs: l.jobs, force: r.force,
                            isCancelled: { flag.isSet }, progress: progress)
    }

    func isBusy(_ project: URL) -> Bool { active[project.path] != nil }
    func report(_ project: URL, _ scope: SessionExportScope) -> Report? { reports[.init(project: project.path, scope: scope)] }

    // MARK: - Asking

    /// «Выгрузить все»: the numbers first. Nothing to write is told at once.
    func askAll(_ project: URL, name: String) async {
        let r = Request(project: project, name: name, scope: .project)
        let load = load
        let est = await Task.detached(priority: .userInitiated) {
            SessionDump.estimate(project: project, sessions: SessionExportPlan.select(await load(r).sessions, r.scope))
        }.value
        guard est.sessions > 0 else {
            reports[.init(project: r.key, scope: .project)] = Report(scope: .project, outcome: nil, error: nil, finished: Date(),
                                                                   note: "Новых и изменившихся сессий нет")
            revision += 1
            return
        }
        confirm = Confirm(request: r, estimate: est, needsConsent: !consent.has(r.key))
    }

    /// Everything else: no questions unless the project has not agreed yet.
    func submit(_ r: Request) {
        guard consent.has(r.key) else {
            if !r.auto { confirm = Confirm(request: r, estimate: nil, needsConsent: true) }
            return
        }
        enqueue(r)
    }

    func accept(_ c: Confirm) {
        confirm = nil
        if c.needsConsent { consent.grant(c.request.key) }
        c.after?()
        enqueue(c.request)
    }

    // MARK: - Queue

    /// Runs at once (after the export of the project that may be running) and tells how it ended.
    /// nil: not allowed — no consent.
    func runAndWait(_ r: Request) async -> Report? {
        guard consent.has(r.key) else { return nil }
        return await withCheckedContinuation { c in
            waiters[r, default: []].append(c)
            enqueue(r)
        }
    }

    /// The project's auto exports are off: what waits for its turn is dropped.
    func dropAuto(_ project: String) {
        autoQueue.removeAll { $0.key == project && !$0.immediate }
        queued[project]?.removeAll { $0.auto && !$0.immediate }
        if queued[project]?.isEmpty == true { queued[project] = nil }
    }

    private func pumpAuto() {
        guard active.isEmpty, !autoQueue.isEmpty else { return }
        start(autoQueue.removeFirst())
    }

    private func enqueue(_ r: Request) {
        if r.auto, !r.immediate {
            if !autoQueue.contains(r), !(queued[r.key] ?? []).contains(r), active[r.key]?.request != r { autoQueue.append(r) }
            return pumpAuto()
        }
        guard active[r.key] != nil else { return start(r) }
        if !(queued[r.key] ?? []).contains(r) { queued[r.key, default: []].append(r) }
    }

    func cancel(_ project: URL) {
        // What a cleanup waits for stays: its waiter must be answered.
        let kept = (queued[project.path] ?? []).filter(\.immediate)
        queued[project.path] = kept.isEmpty ? nil : kept
        active[project.path]?.flag.set()
    }

    /// For tests: until nothing runs and nothing waits.
    func waitIdle() async {
        while let t = active.values.compactMap(\.task).first { await t.value }
    }

    private func start(_ r: Request) {
        let flag = ExportFlag()
        active[r.key] = Active(request: r, flag: flag)
        let load = load, run = run
        let task = Task { [weak self] in
            let result: Result<SessionDump.Outcome, Error> = await Task.detached(priority: r.auto ? .utility : .userInitiated) {
                let all = await load(r)
                let cut = Loaded(sessions: SessionExportPlan.select(all.sessions, r.scope), jobs: SessionExportPlan.select(all.jobs, r.scope))
                return Result { try run(r, cut, flag) { done, total in Task { @MainActor in self?.progressed(r.key, done, total) } } }
            }.value
            self?.finish(r, result)
        }
        active[r.key]?.task = task
    }

    private func progressed(_ key: String, _ done: Int, _ total: Int) {
        guard active[key] != nil else { return }
        active[key]?.done = done
        active[key]?.total = total
    }

    private func finish(_ r: Request, _ result: Result<SessionDump.Outcome, Error>) {
        let report: Report
        switch result {
        case .success(let o): report = Report(scope: r.scope, outcome: o, error: nil, finished: Date(), note: nil)
        case .failure(let e): report = Report(scope: r.scope, outcome: nil, error: e.localizedDescription, finished: Date(), note: nil)
        }
        reports[.init(project: r.key, scope: r.scope)] = report
        active[r.key] = nil
        revision += 1
        onFinish?(r, report)
        for w in waiters.removeValue(forKey: r) ?? [] { w.resume(returning: report) }
        if var next = queued[r.key], !next.isEmpty {
            let n = next.removeFirst()
            queued[r.key] = next.isEmpty ? nil : next
            start(n)
        } else {
            pumpAuto()
        }
    }
}
