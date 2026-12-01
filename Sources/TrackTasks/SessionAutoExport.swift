import Foundation
import TrackTasksCore

/// «Автовыгрузка сессий» of projects: the setting, the events that call for an export and their joining.
/// No polling: a one-shot timer exists only while some change waits.
@Observable @MainActor
final class SessionAutoExport {
    static let shared = SessionAutoExport(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TrackTasks/session-auto-export.json"))

    /// Starts `work` after `delay` seconds, once; the result cancels it.
    typealias Arm = @MainActor (_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> () -> Void

    private(set) var enabled: Set<String>
    /// The last auto export of each project (also the one before a cleanup).
    private(set) var last: [String: SessionExporter.Report] = [:]
    @ObservationIgnored private let url: URL
    @ObservationIgnored let exporter: SessionExporter
    @ObservationIgnored private(set) var debounce: ExportDebounce
    @ObservationIgnored private var cancelTimer: (() -> Void)?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let arm: Arm
    /// Project path → its URL and name; nil = not a known project.
    @ObservationIgnored var project: (String) -> (url: URL, name: String)? = { _ in nil }
    /// Folder of a session (cwd) → path of its project, worktrees included.
    @ObservationIgnored var projectOf: (String) -> String? = { _ in nil }
    /// Called when the first project turns the export on or the last turns it off.
    @ObservationIgnored var watching: ((Bool) -> Void)?
    @ObservationIgnored private var attached = false
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var started = false

    var timerArmed: Bool { cancelTimer != nil }

    init(url: URL, exporter: SessionExporter? = nil, debounce: ExportDebounce = ExportDebounce(), now: @escaping () -> Date = Date.init,
         arm: Arm? = nil) {
        self.url = url
        let exporter = exporter ?? .shared
        self.exporter = exporter
        self.debounce = debounce
        self.now = now
        self.arm = arm ?? Self.sleepArm
        enabled = Set(StorageIssues.shared.load([String].self, from: url, decoder: JSONDecoder()) ?? [])
        exporter.onFinish = { [weak self] r, report in
            if r.auto { self?.last[r.key] = report }
        }
    }

    nonisolated(unsafe) static let sleepArm: Arm = { delay, work in
        let t = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            if !Task.isCancelled { work() }
        }
        return { t.cancel() }
    }

    func isEnabled(_ project: String) -> Bool { enabled.contains(project) }

    /// Auto export is allowed for the project: on and agreed to.
    private func allowed(_ project: String) -> Bool { enabled.contains(project) && exporter.consent.has(project) }

    // MARK: - Setting

    /// Asks the same consent as the manual export; the first export is queued at once.
    func enable(_ project: URL, name: String) {
        let request = SessionExporter.Request(project: project, name: name, scope: .project, auto: true)
        guard exporter.consent.has(project.path) else {
            exporter.confirm = .init(request: request, estimate: nil, needsConsent: true, after: { [weak self] in self?.add(project.path) })
            return
        }
        add(project.path)
        exporter.submit(request)
    }

    private func add(_ path: String) {
        guard enabled.insert(path).inserted else { return }
        save()
        if enabled.count == 1 { watching?(true) }
    }

    func disable(_ project: String) {
        guard enabled.remove(project) != nil else { return }
        debounce.drop(project)
        exporter.dropAuto(project)
        rearm()
        save()
        if enabled.isEmpty { watching?(false) }
    }

    private func save() {
        do { StorageIssues.shared.save(try JSONEncoder().encode(enabled.sorted()), to: url) }
        catch { StorageIssues.shared.report("Не удалось закодировать список автовыгрузки сессий: \(error.localizedDescription)") }
    }

    // MARK: - Events

    /// A job of the queue ended, a chat turn ended, a session file changed: the project's export is due soon.
    func changed(_ project: String) {
        guard allowed(project) else { return }
        debounce.note(project, at: now())
        rearm()
    }

    func jobEnded(_ job: Job) {
        if let p = job.projectID { changed(p) }
    }

    /// Session folders (cwd) whose files changed; `rescan`: the watcher lost events, everything may have changed.
    func filesChanged(cwds: Set<String>, rescan: Bool) {
        if rescan { for p in enabled { changed(p) } }
        for cwd in cwds { if let p = projectOf(cwd) { changed(p) } }
    }

    private func rearm() {
        cancelTimer?()
        cancelTimer = nil
        guard let next = debounce.nextDeadline() else { return }
        cancelTimer = arm(max(0, next.timeIntervalSince(now()))) { [weak self] in self?.fire() }
    }

    func fire() {
        cancelTimer?()
        cancelTimer = nil
        for p in debounce.due(at: now()) { submit(p) }
        rearm()
    }

    /// An export of what is new and changed; a failed one is not repeated until the next event or «Повторить».
    func submit(_ path: String) {
        guard allowed(path), let p = project(path) else { return }
        exporter.submit(.init(project: p.url, name: p.name, scope: .project, auto: true))
    }

    func retry(_ path: String) { submit(path) }

    // MARK: - Launch

    func attached(_ on: Bool = true) {
        attached = on
        launchIfReady()
    }

    func projectsLoaded() {
        loaded = true
        launchIfReady()
    }

    /// Once: watch the files and catch up with what was missed while the app was closed.
    private func launchIfReady() {
        guard attached, loaded, !started else { return }
        started = true
        if !enabled.isEmpty { watching?(true) }
        for p in enabled.sorted() { submit(p) }
    }

    // MARK: - Before something is lost

    func wants(_ project: String?) -> Bool { project.map(allowed) ?? false }

    /// The task's export runs at once and is awaited; its error is shown on the project, the cleanup goes on.
    func flush(project path: String?, task: String?) async {
        guard let path, allowed(path), let p = project(path) else { return }
        let report = await exporter.runAndWait(.init(project: p.url, name: p.name, scope: task.map { .task($0) } ?? .project,
                                                     auto: true, immediate: true))
        if let report { last[path] = report }
    }
}
