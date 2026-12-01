import Foundation
import AppKit
import TrackTasksCore

/// Folders of the «Файлы» mode: own settings, independent of `Store`.
@Observable @MainActor
final class FilesStore {
    @ObservationIgnored private let defaults: UserDefaults
    /// Main folder: its first-level subfolders are projects.
    var root: String? {
        didSet {
            defaults.set(root, forKey: "filesRoot")
            guard root != oldValue else { return }
            subfolders = []
            rootProblem = nil
            // A subfolder of the previous main folder is no longer in the list.
            if let path = selected, !extras.contains(path), (path as NSString).deletingLastPathComponent != root {
                selected = nil
            }
            reload()
        }
    }
    /// Folders added one by one.
    var extras: [String] {
        didSet {
            defaults.set(extras, forKey: "filesFolders")
            reload()
        }
    }
    var selected: String? {
        didSet {
            defaults.set(selected, forKey: "filesSelected")
            if selected != oldValue { reload() }
        }
    }
    var search = ""
    private(set) var folders: [FilesFolder]
    private(set) var rootProblem: FilesProblem?
    /// Last known subfolders of the main folder, shown while it is unavailable.
    @ObservationIgnored private var subfolders: [String] {
        didSet { defaults.set(subfolders, forKey: "filesSubfolders") }
    }
    @ObservationIgnored private var generation = 0
    /// Open dialogues by folder path: not cleared when the folder or the mode changes, so an answer goes on in its own folder.
    @ObservationIgnored private var sessions: [String: [ClaudeSession]] = [:]
    /// The dialogue shown for a folder.
    private var current: [String: ClaudeSession] = [:]
    /// Saved dialogues by folder, newest first.
    private var dialogList: [String: [ChatRecord]] = [:]
    /// Section of the selected folder's workspace.
    var section = FilesSection.chat
    @ObservationIgnored private let historyRoot: URL
    @ObservationIgnored private let backup: FilesChatBackup
    @ObservationIgnored private let executable: String?
    /// Document reader for the chats; nil in tests that don't need it.
    @ObservationIgnored let office: OfficeStore?
    /// The person's MCP servers of the mode; nil in tests that don't need them.
    @ObservationIgnored let mcp: FilesMCPStore?
    @ObservationIgnored private let makeProcess: @MainActor () -> ClaudeProcess
    /// Background runs of the folders' tasks; a chat and a task of one folder wait for each other.
    let queue: FilesQueue

    /// `queueURL`: nil — the app's `files-queue.json` for the app's history and settings; next to `historyRoot` or in a
    /// temporary folder otherwise (tests never touch the app's queue).
    init(defaults: UserDefaults = .standard, historyRoot: URL = ChatHistory.filesRoot, backup: FilesChatBackup = .live(),
         executable: String? = nil, makeProcess: @escaping @MainActor () -> ClaudeProcess = { ClaudeProcess() },
         office: OfficeStore? = nil, mcp: FilesMCPStore? = nil, queueURL: URL? = nil) {
        self.defaults = defaults
        let url = queueURL ?? (historyRoot != ChatHistory.filesRoot
            ? historyRoot.deletingLastPathComponent().appendingPathComponent("files-queue.json")
            : defaults === UserDefaults.standard ? FilesQueue.storeURL
            : FileManager.default.temporaryDirectory.appendingPathComponent("tt-files-queue-\(UUID().uuidString).json"))
        queue = FilesQueue(storeURL: url, backup: backup, executable: executable, makeProcess: makeProcess, office: office)
        self.office = office
        self.mcp = mcp
        self.historyRoot = historyRoot
        self.backup = backup
        self.executable = executable
        self.makeProcess = makeProcess
        let extras = defaults.stringArray(forKey: "filesFolders") ?? []
        let subfolders = defaults.stringArray(forKey: "filesSubfolders") ?? []
        root = defaults.string(forKey: "filesRoot")
        self.extras = extras
        self.subfolders = subfolders
        selected = defaults.string(forKey: "filesSelected")
        // The disk is read when the mode is shown, not at launch.
        folders = FilesFolders.known(subfolders: subfolders, extras: extras)
        office?.chatBusy = { [weak self] in self?.chatRunning ?? false }
        queue.chatFolders = { [weak self] in self?.sessions.filter { $0.value.contains(where: \.holdsFolder) }.map(\.key) ?? [] }
        queue.onFolderFree = { [weak self] in self?.sessions.values.joined().forEach { $0.sendQueued() } }
        // Jobs that waited before the restart.
        if queue.jobs.contains(where: { $0.state == .pending }) { queue.pump() }
    }

    /// A chat of a folder works, copies its folder or is being finished (for `RestartGate`).
    var chatRunning: Bool { sessions.values.joined().contains(where: \.isBusy) }

    @ObservationIgnored private var lists: [String: FilesListStore] = [:]

    /// The list of a folder, shared by the browser and the chat's quick actions (selection, templates).
    func list(for path: String) -> FilesListStore {
        if let l = lists[path] { return l }
        let l = FilesListStore(path: path)
        lists[path] = l
        return l
    }

    /// The current dialogue of the folder. No git and no `about.md`: the folder is read and written by Claude itself; its tasks lie in `tasks/` (`FilesTasks`).
    func session(for path: String) -> ClaudeSession {
        if let s = current[path] { return s }
        let s = make(path, .last)
        current[path] = s
        return s
    }

    private func make(_ path: String, _ start: ClaudeSession.Start) -> ClaudeSession {
        let name = (path as NSString).lastPathComponent
        let s = ClaudeSession(cwd: URL(fileURLWithPath: path, isDirectory: true), title: name,
                              systemPrompt: ClaudePrompts.filesSystem(name: name, path: path), historyRoot: historyRoot,
                              profile: .files, start: start, backup: backup, executable: executable, makeProcess: makeProcess)
        s.officeAccess = office.map { o in { o.access(for: path) } }
        s.queueHolds = { [weak self] in self?.queue.holds(path) ?? false }
        s.onIdle = { [weak self] in self?.queue.pump() }
        s.filesMCP = mcp?.hooks(for: path)
        s.othersRunning = { [weak self, weak s] in
            guard let self else { return false }
            return sessions.contains { key, list in Self.overlap(key, path) && list.contains { $0 !== s && $0.isBusy } }
        }
        s.waitReason = { [weak self, weak s] in
            guard let other = self?.sessions[path]?.first(where: { $0 !== s && $0.isBusy }) else { return nil }
            return "В этой папке отвечает другой диалог: «\(other.chatTitle)». Отправить можно после него."
        }
        s.onPersist = { [weak self] r in
            guard let self else { return }
            var list = dialogList[path] ?? []
            list.removeAll { $0.id == r.id }
            list.append(r)
            dialogList[path] = list.sorted { $0.updated > $1.updated }
        }
        s.inUseElsewhere = { [weak self, weak s] in
            guard let self else { return [] }
            var used = ChatHistory.attachments(dialogList[path] ?? [])
            for o in sessions[path] ?? [] where o !== s { used.formUnion(o.liveAttachments) }
            return used
        }
        // Read from the disk just now, after `prune`.
        dialogList[path] = s.history
        sessions[path, default: []].append(s)
        return s
    }

    // MARK: Dialogues of a folder

    func dialogs(for path: String) -> [ChatRecord] { dialogList[path] ?? [] }

    /// The dialogue answering in the folder, if any.
    func runningDialog(_ path: String) -> UUID? { sessions[path]?.first(where: \.isBusy)?.chatID }

    /// A busy session stays open, so its answer goes on; an idle one with nothing typed is let go.
    private func show(_ s: ClaudeSession, in path: String) {
        let old = current[path]
        current[path] = s
        section = .chat
        guard let old, old !== s, !old.isBusy, old.pending == nil, old.input.isEmpty, old.attachments.isEmpty,
              old.fileRefs.isEmpty, old.attaching == 0 else { return }
        sessions[path]?.removeAll { $0 === old }
    }

    func newDialog(_ path: String) {
        let s = session(for: path)
        if s.messages.isEmpty, !s.isBusy { section = .chat; return }
        show(sessions[path]?.first { $0.messages.isEmpty && !$0.isBusy } ?? make(path, .new), in: path)
    }

    func openDialog(_ path: String, _ id: UUID) {
        guard dialogs(for: path).contains(where: { $0.id == id }) else { return }
        show(sessions[path]?.first { $0.chatID == id } ?? make(path, .chat(id)), in: path)
    }

    /// Not while it answers. Copies go only through `deleteChat` → `release`, which keeps those of the other dialogues.
    func deleteDialog(_ path: String, _ id: UUID) {
        guard runningDialog(path) != id else { return }
        dialogList[path]?.removeAll { $0.id == id }
        for s in sessions[path] ?? [] where s.chatID != id { s.forget(id) }
        if let s = sessions[path]?.first(where: { $0.chatID == id }) {
            s.deleteChat(id)
        } else {
            // A session of its own only for this: `make` reads the list from the disk again.
            let s = make(path, .chat(id))
            sessions[path]?.removeAll { $0 === s }
            dialogList[path]?.removeAll { $0.id == id }
            s.deleteChat(id)
        }
    }

    /// The same folder, one inside the other.
    nonisolated static func overlap(_ a: String, _ b: String) -> Bool { FilesFolders.overlap(a, b) }

    var isEmpty: Bool { root == nil && extras.isEmpty }
    var selectedFolder: FilesFolder? { folders.first { $0.path == selected } }
    var filtered: [FilesFolder] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? folders : folders.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    // MARK: Tasks of the selected folder

    /// Tasks of `selected`, read in the background (`FilesTasks.read`); empty while nothing is chosen.
    private(set) var tasks: [TaskItem] = []
    /// Folder `tasks` was read from.
    private(set) var tasksFolder: String?
    /// Last failed write, with the task's title.
    var taskError: String?
    @ObservationIgnored private var taskWatcher: FileWatcher?
    @ObservationIgnored private var watched: String?
    @ObservationIgnored private var taskGeneration = 0

    /// Watches the selected folder: a task file changed from outside (Claude, `tt`, an editor) is reread.
    private func watchTasks() {
        guard watched != selected else { return }
        watched = selected
        taskWatcher = selected.map { path in
            FileWatcher(paths: [path], latency: 0.5) { [weak self] events in
                guard FilesTasks.touches(events.map(\.path), folder: path, rescan: events.contains(where: \.mustRescan)) else { return }
                Task { @MainActor in
                    guard let self, self.selected == path else { return }
                    self.reloadTasks()
                }
            }
        }
    }

    @ObservationIgnored private var tasksLoad: Task<Void, Never>?

    /// Until the newest read is in `tasks`: the watcher may start another one meanwhile, and the older is dropped.
    private func reloadTasksSettled() async {
        var t = reloadTasks()
        while true {
            let gen = taskGeneration
            await t.value
            guard gen != taskGeneration, let next = tasksLoad else { return }
            t = next
        }
    }

    @discardableResult
    func reloadTasks() -> Task<Void, Never> {
        taskGeneration &+= 1
        let gen = taskGeneration, path = selected
        if path != tasksFolder { tasks = []; tasksFolder = path }
        let t = Task.detached(priority: .userInitiated) {
            let read = path.map { FilesTasks.read(URL(fileURLWithPath: $0, isDirectory: true)) } ?? []
            await MainActor.run {
                guard self.taskGeneration == gen else { return }
                if self.tasks != read { self.tasks = read }
            }
        }
        tasksLoad = t
        return t
    }

    /// A new `todo` task in `tasks/` of the selected folder; never overwrites another file.
    @discardableResult
    func createTask(title: String, body: String = "", files: [String] = []) async -> TaskItem? {
        guard let path = selected else { return nil }
        let item = FilesTasks.new(title: title, body: body, files: files, in: URL(fileURLWithPath: path, isDirectory: true))
        guard !item.title.isEmpty else { return nil }
        let dir = item.url
        let r = await TaskWrites.run { try TaskFile.create(item, in: dir).item }
        await reloadTasksSettled()
        switch r {
        case .success(let made): return made
        case .failure(let e):
            taskError = "Задача «\(item.title)» не создана: \(TaskFile.message(e))"
            return nil
        }
    }

    /// Saves an edit of `base`, the task as it was shown, over what the file holds now.
    func saveTask(_ t: TaskItem, base: TaskItem) async -> Store.SaveResult {
        let r = Store.SaveResult(await TaskWrites.run { try TaskFile.save(t, base: base) })
        await reloadTasksSettled()
        return r
    }

    /// To the Trash; false — it stays, the reason is in `taskError`.
    @discardableResult
    func trashTask(_ t: TaskItem) async -> Bool {
        let url = t.url
        let r = await TaskWrites.run { try TaskFile.trash(url) }
        await reloadTasksSettled()
        if case .failure(let e) = r {
            taskError = "«\(t.title)» не удалена: \(TaskFile.message(e))"
            return false
        }
        return true
    }

    // MARK: Tasks written by the chat

    /// A task file name to open in «Задачи», set by the chat's task card; the section takes it and clears it.
    var openTask: String?

    /// «Открыть» in the chat's task card.
    func showTask(_ name: String, folder: String) {
        if selected != folder { selected = folder }
        openTask = name
        section = .tasks
    }

    /// Tasks of `folder` by their `tasks/<name>.md` paths, read from the disk; a missing file is left out.
    func chatTasks(_ paths: [String], folder: String) async -> [TaskItem] {
        let all = await Task.detached(priority: .userInitiated) { FilesTasks.read(URL(fileURLWithPath: folder, isDirectory: true)) }.value
        return paths.compactMap { p in all.first { "\(FilesTasks.folder)/\($0.fileName)" == p } }
    }

    /// «В очередь» of the chat's task card: only a person's press starts it; unfinished `depends` go first.
    /// nil — queued; the reason otherwise.
    func enqueueTasks(_ names: [String], folder: String) async -> String? {
        let all = await Task.detached(priority: .userInitiated) { FilesTasks.read(URL(fileURLWithPath: folder, isDirectory: true)) }.value
        let targets = names.compactMap { n in all.first { $0.fileName == n } }
        guard !targets.isEmpty else { return "Файлов задач больше нет" }
        return queue.enqueue(targets, all: all, folder: folder)
    }

    @discardableResult
    func reload() -> Task<Void, Never> {
        watchTasks()
        reloadTasks()
        generation &+= 1
        let gen = generation, root = root, extras = extras, known = subfolders, selected = selected
        return Task.detached(priority: .userInitiated) {
            let scan = FilesFolders.scan(root: root, extras: extras, known: known, selected: selected)
            await MainActor.run {
                guard self.generation == gen else { return }
                if self.subfolders != scan.subfolders { self.subfolders = scan.subfolders }
                if self.rootProblem != scan.rootProblem { self.rootProblem = scan.rootProblem }
                if self.folders != scan.folders { self.folders = scan.folders }
            }
        }
    }

    func add(_ url: URL) {
        let path = url.standardizedFileURL.path
        if !extras.contains(path), !folders.contains(where: { $0.path == path }) { extras.append(path) }
        selected = path
    }

    /// Only from the list, the folder itself stays.
    func remove(_ path: String) {
        extras.removeAll { $0 == path }
        if selected == path { selected = nil }
    }

    func chooseRoot() {
        let panel = panel("Выбрать", "Основная папка файлов: её подпапки станут проектами")
        if panel.runModal() == .OK, let url = panel.url { root = url.standardizedFileURL.path }
    }

    func chooseFolders() {
        let panel = panel("Добавить", "Отдельные папки — можно несколько")
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { panel.urls.forEach(add) }
    }

    private func panel(_ prompt: String, _ message: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        panel.message = message
        if let root { panel.directoryURL = URL(fileURLWithPath: root, isDirectory: true) }
        return panel
    }
}

/// Sections of a folder's workspace. «Очередь» comes as a new case: the switcher and the layout stay.
enum FilesSection: String, CaseIterable, Identifiable {
    case chat, tasks, files
    var id: String { rawValue }
    var title: String {
        switch self {
        case .chat: "Чат"
        case .tasks: "Задачи"
        case .files: "Файлы"
        }
    }
    var icon: String {
        switch self {
        case .chat: "bubble.left.and.bubble.right"
        case .tasks: "checklist"
        case .files: "doc.on.doc"
        }
    }
}
