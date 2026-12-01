import Foundation
import SwiftUI
import TrackTasksCore

/// Interactive chat with resumable session. Every conversation is saved to ChatHistory.
@Observable @MainActor
final class ClaudeSession {
    enum Role: String, Codable { case user, assistant, tool, error, info }

    /// Rights of the conversation. There is no full access in the chat.
    enum Mode: String, CaseIterable, Identifiable {
        case ask, auto
        var id: String { rawValue }
        var title: String { self == .ask ? "Спрашивать" : "Auto" }
        var hint: String { self == .ask ? "команды — с твоего разрешения" : "Claude сам решает, что выполнить без вопроса" }
        var permission: AgentPermissionMode { self == .ask ? .ask : .auto }
    }

    /// State of Claude's session before a request: a repeated request starts here.
    struct Base: Codable, Equatable {
        /// nil: the request begins the conversation.
        var session: String?
        var point: String?
    }

    /// New fields are optional: chats saved without them must decode.
    struct Message: Identifiable, Equatable, Codable {
        var id = UUID()
        let role: Role
        var text: String
        var tool: ChatToolCall? = nil
        /// What was sent, when it differs from the shown text.
        var prompt: String? = nil
        var model: String? = nil
        var base: Base? = nil
        /// Answer of a local command, shown as Markdown.
        var local: Bool? = nil
        var attachments: [ChatAttachment]? = nil
        /// What the run changed in the folder («Файлы»).
        var files: FilesResult? = nil
        /// Files of the folder named in the request («Файлы»).
        var refs: [ChatFileRef]? = nil
        /// Tasks the run wrote, `tasks/<name>.md` from the folder («Файлы»): their own card, not the result card.
        var tasks: [String]? = nil
    }

    let cwd: URL
    let title: String
    let systemPrompt: String
    let profile: ChatProfile
    var messages: [Message] = []
    var isRunning = false
    var sessionID: String?
    var totalCost: Double = 0
    var context: ClaudeContext?
    /// Saved chats for this folder, newest first.
    var history: [ChatRecord] = []
    /// Tool uses waiting for the user's approval.
    var permissions: [PermissionRequest] = []
    var chatID = UUID()
    private var chatCreated = Date()
    private var point: String?
    private var branch: Base?
    /// Of this conversation; each typed message takes it when submitted. Changed by `setMode`.
    private(set) var mode = Mode.ask
    /// Text of the input field.
    var input = ""
    /// Files of the next message.
    private(set) var attachments: [ChatAttachment] = []
    /// Files being copied.
    private(set) var attaching = 0
    /// Why the last files were refused.
    var attachError: String?
    /// Files of the folder named in the next message («Файлы»).
    private(set) var fileRefs: [ChatFileRef] = []
    /// Files from outside the folder: copied to `Входящие/` only once the user agrees.
    private(set) var external: [URL] = []
    /// Named files that were not there when the request was sent.
    private(set) var missingRefs: Set<String> = []
    /// Запрос, который сейчас правят: отправка начнёт с него новую ветку.
    private(set) var editing: UUID?
    /// What was in the field before that.
    @ObservationIgnored private var draft = ""
    @ObservationIgnored private var draftAttachments: [ChatAttachment] = []
    @ObservationIgnored private var draftRefs: [ChatFileRef] = []
    /// «Файлы»: the copy of the folder is being made; the run starts after it.
    private(set) var backingUp = false
    /// Why there is no copy: claude wasn't started and the request is still here.
    private(set) var refusal: BackupRefusal?
    /// What the last run changed in the folder.
    private(set) var changes: FilesChanges?
    /// Copies being compared with the folder; the next run waits for them.
    private var finishing = 0
    @ObservationIgnored private var refused: Run?
    @ObservationIgnored private var backups: [ObjectIdentifier: BackupRun] = [:]
    @ObservationIgnored private var backupToken: UUID?
    @ObservationIgnored private var backupFlag: BackupFlag?
    @ObservationIgnored private var finishTask: Task<Void, Never>?
    /// Another chat works in this folder, inside it or around it (the copy of a run without one holds no lock).
    @ObservationIgnored var othersRunning: (() -> Bool)?
    /// «Файлы»: a background task of the queue runs in this folder (inside it or around it): requests wait in `queue`.
    @ObservationIgnored var queueHolds: (() -> Bool)?
    /// «Файлы»: the chat let its folder go (answer, copy and comparison ended): the queue of the folder may go on.
    @ObservationIgnored var onIdle: (() -> Void)?
    /// «Файлы»: the document reader for this folder, asked at every run.
    @ObservationIgnored var officeAccess: (() -> OfficeAccess)?
    /// «Файлы»: why Claude can't start now (another dialogue of the folder answers); nil — it can.
    @ObservationIgnored var waitReason: (() -> String?)?
    /// A chat of this folder was saved: the list of dialogues follows it.
    @ObservationIgnored var onPersist: ((ChatRecord) -> Void)?
    /// Copies other open dialogues of the folder still refer to: `release` keeps them.
    @ObservationIgnored var inUseElsewhere: (() -> Set<UUID>)?
    @ObservationIgnored private var officeNoted = Set<String>()
    /// «Файлы»: the person's MCP servers of this folder and their «всегда».
    @ObservationIgnored var filesMCP: FilesMCPHooks?
    /// «Главный»: the app's tools for each run (`ChatProfile.usesChannel`).
    @ObservationIgnored var chiefChannel: (() -> ChiefChannel)?
    /// «Главный»: the project open in the window, a hint only.
    @ObservationIgnored var chiefHint: (() -> ChiefChat.Hint?)?
    /// «Главный»: the cost of a turn (nil = not reported) and the id of the person's message it answered.
    @ObservationIgnored var onChiefCost: ((Double?, String) -> Void)?
    @ObservationIgnored private var chiefRequest: String?

    struct BackupRefusal: Equatable {
        let reason: String
        /// «Запустить без копии» is offered.
        let canSkip: Bool
    }

    /// The copy of a running request and where its card goes: the chat and the request it answers.
    private struct BackupRun {
        let backup: FilesBackup.Backup
        let chat: UUID
        let request: UUID?
    }

    private struct Run {
        let text: String
        let files: [ChatAttachment]
        var refs: [ChatFileRef] = []
        let model: ClaudeModel
        let mode: Mode
        /// «Файлы»: servers of the folder that answered the check before this run.
        var mcp: FilesMCP.Prepared? = nil
    }

    /// Просьба выполнить работу, ждущая выбора: завести задачу или сделать в чате.
    var pending: PendingRequest?

    struct PendingRequest: Equatable {
        let text: String
        let model: ClaudeModel
        let mode: Mode
        var replacing: UUID? = nil
        var attachments: [ChatAttachment] = []
        var refs: [ChatFileRef] = []
    }

    /// Messages written while Claude answers.
    private(set) var queue: [Queued] = []

    struct Queued: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let model: ClaudeModel
        let mode: Mode
        var attachments: [ChatAttachment] = []
        var refs: [ChatFileRef] = []
    }

    /// UserDefaults: спрашивать ли про задачу (по умолчанию да).
    nonisolated static let askKey = "chatAskTaskOrChat"
    static var asksBeforeTask: Bool {
        UserDefaults.standard.object(forKey: askKey) as? Bool ?? true
    }

    @ObservationIgnored var onFinish: (() -> Void)?
    /// Runs before each request; a returned note is shown in the chat (e.g. «добавлен git»).
    @ObservationIgnored var beforeSend: (() -> String?)?
    @ObservationIgnored private var proc: ClaudeProcess?
    @ObservationIgnored private var stopAsked = false
    /// Stopped runs of chats already left: kept until they exit, for their cost and session.
    private var closing: [ClaudeProcess] = []

    // Stand-ins in tests.
    @ObservationIgnored private let historyRoot: URL
    @ObservationIgnored private let executable: String?
    @ObservationIgnored private let makeProcess: @MainActor () -> ClaudeProcess
    @ObservationIgnored private let backup: FilesChatBackup

    /// Which conversation the session opens with.
    enum Start: Equatable {
        /// The newest one, as before.
        case last
        case new
        case chat(UUID)
    }

    init(cwd: URL, title: String, systemPrompt: String, historyRoot: URL = ChatHistory.root, profile: ChatProfile = .code,
         start: Start = .last, backup: FilesChatBackup = .live(), executable: String? = nil,
         makeProcess: @escaping @MainActor () -> ClaudeProcess = { ClaudeProcess() }) {
        self.cwd = cwd
        self.title = title
        self.systemPrompt = systemPrompt
        self.profile = profile
        self.backup = backup
        self.historyRoot = historyRoot
        self.executable = executable
        self.makeProcess = makeProcess
        history = ChatHistory.prune(ChatHistory.list(cwd: cwd, in: historyRoot), cwd: cwd, in: historyRoot)
        Task.detached(priority: .utility) { ChatAttachments.sweep(cwd: cwd, in: historyRoot) }
        switch start {
        // Pick up where we left off.
        case .last: if let last = history.first { load(last) }
        case .new: break
        case .chat(let id): if let r = history.first(where: { $0.id == id }) { load(r) }
        }
    }

    /// «Файлы»: the folder is taken by another dialogue; the reason is shown.
    var folderBusy: String? { profile.backsUp && !isBusy ? waitReason?() : nil }

    /// Copies this session refers to outside its saved history.
    var liveAttachments: Set<UUID> {
        Set((messages.flatMap { $0.attachments ?? [] } + queue.flatMap(\.attachments) + (pending?.attachments ?? [])
            + attachments + draftAttachments).map(\.id))
    }

    /// A chat deleted by another dialogue of the folder: it must not be saved again from here.
    func forget(_ id: UUID) { history.removeAll { $0.id == id } }

    /// A restart of the app would lose something.
    var isBusy: Bool { isRunning || !closing.isEmpty || !queue.isEmpty || finishing > 0 }
    /// Claude or its copy works in the folder now; requests waiting in `queue` don't count.
    var holdsFolder: Bool { isRunning || !closing.isEmpty || finishing > 0 }

    var chatTitle: String {
        let m = messages.first { $0.role == .user }
        let first = m.map { $0.text.isEmpty ? $0.attachments?.first?.name ?? $0.refs?.first?.name ?? "" : $0.text } ?? ""
        let line = first.components(separatedBy: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.count > 70 ? String(t.prefix(70)) + "…" : (t.isEmpty ? "Без названия" : t)
    }

    // MARK: Conversations

    /// Start a fresh conversation; the current one stays in history.
    func reset() {
        leave()
        clear()
    }

    func open(_ r: ChatRecord) {
        guard !isRunning, r.id != chatID else { return }
        leave()
        load(r)
    }

    func deleteChat(_ id: UUID) {
        var files = history.filter { $0.id == id }.flatMap(\.messages).flatMap { $0.attachments ?? [] }
        if id == chatID { files += messages.flatMap { $0.attachments ?? [] } }
        ChatHistory.delete(id, cwd: cwd, in: historyRoot)
        history.removeAll { $0.id == id }
        if id == chatID {
            leave(save: false)
            clear()
        }
        release(files)
    }

    /// Stops the run and returns unsent texts to the field; the chat stays in history.
    private func leave(save: Bool = true) {
        var unsent = queue.map(\.text)
        var files = queue.flatMap(\.attachments), refs = queue.flatMap(\.refs)
        if let p = pending {
            unsent.insert(p.text, at: 0)
            files = p.attachments + files
            refs = p.refs + refs
        }
        queue = []
        pending = nil
        endEditing()
        returnToInput(unsent, files, refs)
        if backingUp {
            cancelBackup()
            messages.append(Message(role: .info, text: "Остановлено"))
        }
        refusal = nil
        refused = nil
        if let p = proc {
            closing.append(p)
            proc = nil
            isRunning = false
            permissions = []
            p.stop()
            endStream()
            interruptTools()
            messages.append(Message(role: .info, text: "Остановлено"))
        }
        if save { persist() }
    }

    private func clear() {
        messages = []
        sessionID = nil
        totalCost = 0
        context = nil
        point = nil
        branch = nil
        mode = .ask
        refusal = nil
        refused = nil
        chatID = UUID()
        chatCreated = Date()
    }

    private func load(_ r: ChatRecord) {
        chatID = r.id
        chatCreated = r.created
        messages = r.messages
        sessionID = r.sessionID
        totalCost = r.totalCost
        point = r.point
        branch = r.branch
        mode = profile.offersAuto ? r.mode.flatMap(Mode.init(rawValue:)) ?? .ask : .ask
        context = nil
        interruptTools()
    }

    private func persist() {
        guard messages.contains(where: { $0.role == .user }) else { return }
        let r = ChatRecord(id: chatID, title: chatTitle, created: chatCreated, updated: Date(),
                           sessionID: sessionID, totalCost: totalCost, messages: Self.trimmed(messages),
                           point: point, branch: branch, mode: mode.rawValue)
        ChatHistory.save(r, cwd: cwd, in: historyRoot)
        history.removeAll { $0.id == r.id }
        history.insert(r, at: 0)
        onPersist?(r)
    }

    /// Results of the oldest calls go first.
    static func trimmed(_ messages: [Message], limit: Int = ChatToolCall.savedLimit) -> [Message] {
        var out = messages, left = limit
        for i in out.indices.reversed() {
            guard let n = out[i].tool?.result?.count else { continue }
            left -= n
            if left < 0 { out[i].tool?.result = "Результат не сохранён: слишком длинный диалог" }
        }
        return out
    }

    private func interruptTools() {
        for i in messages.indices where messages[i].tool?.state == .running { messages[i].tool?.state = .interrupted }
    }

    private func returnToInput(_ texts: [String], _ files: [ChatAttachment] = [], _ refs: [ChatFileRef] = []) {
        attachments = files + attachments.filter { !files.contains($0) }
        fileRefs = refs + fileRefs.filter { !refs.contains($0) }
        let texts = texts.filter { !$0.isEmpty }
        let all = texts + (input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [input])
        if !texts.isEmpty { input = all.joined(separator: "\n") }
    }

    /// Answer of a local command: Claude doesn't see it.
    func note(_ markdown: String) {
        messages.append(Message(role: .info, text: markdown, local: true))
    }

    func setMode(_ m: Mode) {
        guard m != mode, profile.offersAuto else { return }
        mode = m
        persist()
    }

    /// `/mode`. false: no such mode.
    func modeCommand(_ argument: String) -> Bool {
        guard profile.offersAuto else {
            note("В «Файлах» всегда режим «Спрашивать»: команды — с твоего разрешения.")
            return false
        }
        let all = Mode.allCases.map { "`\($0.rawValue)`" }.joined(separator: ", ")
        if argument.isEmpty {
            note("Режим: \(mode.title) — \(mode.hint). Доступны: \(all)")
        } else if let m = Mode(rawValue: argument.lowercased()) {
            setMode(m)
            note("Режим: \(m.title) — \(m.hint). Действует со следующего сообщения")
        } else {
            note("Нет режима «\(argument)». Доступны: \(all)")
            return false
        }
        return true
    }

    func stop() {
        if backingUp {
            cancelBackup()
            messages.append(Message(role: .info, text: "Остановлено"))
            persist()
            return
        }
        guard let proc else { return }
        stopAsked = true
        proc.stop()
    }

    // MARK: Attachments

    func url(_ a: ChatAttachment) -> URL { ChatAttachments.url(a, cwd: cwd, in: historyRoot) }
    func imageURL(_ a: ChatAttachment) -> URL? { ChatAttachments.imageURL(a, cwd: cwd, in: historyRoot) }

    /// Copies files for the next message; the text in the field isn't touched.
    func attach(_ sources: [ChatAttachments.Source]) {
        attachError = nil
        guard profile.allowsAttachments else {
            attachError = "Claude видит только папку проекта: положи файл в неё."
            return
        }
        let room = max(0, ChatAttachment.maxCount - attachments.count - attaching)
        let taken = Array(sources.prefix(room))
        let excess = sources.count > room ? ["К сообщению можно приложить до \(ChatAttachment.maxCount) файлов."] : []
        attachError = excess.first
        guard !taken.isEmpty else { return }
        attaching += taken.count
        let cwd = cwd, root = historyRoot
        Task {
            var errors = excess
            for s in taken {
                let r = await Task.detached(priority: .userInitiated) {
                    Result { try ChatAttachments.add(s, cwd: cwd, in: root) }
                }.value
                attaching -= 1
                switch r {
                case .success(let a): attachments.append(a)
                case .failure(let e): errors.append(e.localizedDescription)
                }
            }
            if !errors.isEmpty { attachError = errors.joined(separator: "\n") }
        }
    }

    // MARK: Files of the folder

    /// Files dropped, pasted or picked in «Файлы»: those of the folder are named at once, others wait for the user's answer.
    func addFiles(_ sources: [ChatAttachments.Source]) {
        var urls: [URL] = [], images = false
        for s in sources {
            if case .file(let u) = s { urls.append(u) } else { images = true }
        }
        addFiles(urls)
        if images { attachError = (attachError.map { $0 + "\n" } ?? "") + "Картинки в «Файлах» пока не принимаются." }
    }

    func addFiles(_ urls: [URL]) {
        guard profile.namesFiles else { return }
        var errors: [String] = []
        for u in urls {
            do {
                switch try ChatFileRefs.place(of: u, in: cwd) {
                case .inside(let r):
                    guard !fileRefs.contains(r) else { continue }
                    guard fileRefs.count < ChatFileRefs.maxCount else {
                        errors.append("В запросе может быть до \(ChatFileRefs.maxCount) файлов.")
                        break
                    }
                    fileRefs.append(r)
                case .outside(let f):
                    if !external.contains(f) { external.append(f) }
                }
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        attachError = errors.isEmpty ? nil : Array(NSOrderedSet(array: errors)).compactMap { $0 as? String }.joined(separator: "\n")
    }

    func removeFile(_ r: ChatFileRef) {
        fileRefs.removeAll { $0 == r }
        missingRefs.remove(r.id)
    }

    /// «Скопировать во Входящие»: the user agreed.
    func confirmExternal() {
        let list = external, folder = cwd
        external = []
        guard !list.isEmpty else { return }
        attaching += list.count
        Task {
            var errors: [String] = []
            for u in list {
                let r = await Task.detached(priority: .userInitiated) {
                    Result { try ChatFileRefs.copyToInbox(u, folder: folder, confirmed: true) }
                }.value
                attaching -= 1
                switch r {
                case .success(let ref):
                    if !fileRefs.contains(ref) { fileRefs.append(ref) }
                case .failure(let e): errors.append(e.localizedDescription)
                }
            }
            attachError = errors.isEmpty ? nil : errors.joined(separator: "\n")
        }
    }

    /// «Не добавлять»: nothing is copied.
    func declineExternal() { external = [] }

    /// false: some of the files are gone; they are marked and the user is told.
    private func checkRefs(_ refs: [ChatFileRef], shown: Bool = false) -> Bool {
        let gone = ChatFileRefs.missing(refs, in: cwd)
        missingRefs = Set(gone.map(\.id))
        guard !gone.isEmpty else { return true }
        let text = "Файл удалён или перемещён: " + gone.map { "«\($0.rel)»" }.joined(separator: ", ") + ". Запрос не отправлен."
        if shown { messages.append(Message(role: .error, text: text)) } else { attachError = text + " Убери файл из запроса." }
        return false
    }

    func detach(_ a: ChatAttachment) {
        attachments.removeAll { $0.id == a.id }
        release([a])
    }

    /// Deletes copies nothing refers to any more.
    private func release(_ files: [ChatAttachment]) {
        var used = ChatHistory.attachments(history)
        used.formUnion(liveAttachments)
        used.formUnion(inUseElsewhere?() ?? [])
        let gone = Set(files.map(\.id)).subtracting(used)
        guard !gone.isEmpty else { return }
        let cwd = cwd, root = historyRoot
        Task.detached(priority: .utility) { ChatAttachments.remove(gone, cwd: cwd, in: root) }
    }

    // MARK: Sending

    /// Ввод из поля чата: просьбу выполнить держит до выбора, остальное уходит сразу. Пока Claude отвечает — в очередь.
    /// Быстрые действия зовут `send` напрямую и плашку не вызывают.
    func submit(_ prompt: String, model: ClaudeModel = .current) {
        guard pending == nil, attaching == 0 else { return }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines), files = attachments, refs = fileRefs
        guard !text.isEmpty || !files.isEmpty || !refs.isEmpty else { return }
        guard external.isEmpty else {
            attachError = "Файлы вне папки: скопируй их во «\(ChatFileRefs.inbox)» или откажись, иначе Claude их не увидит."
            return
        }
        guard checkRefs(refs) else { return }
        attachments = []
        fileRefs = []
        attachError = nil
        if isRunning {
            queue.append(Queued(text: text, model: model, mode: mode, attachments: files, refs: refs))
        } else if queueHolds?() == true {
            queue.append(Queued(text: text, model: model, mode: mode, attachments: files, refs: refs))
            messages.append(Message(role: .info, text: "Ждёт задачу этой папки: отправлю, когда она закончится"))
        } else {
            let replacing = editing
            endEditing()
            deliver(PendingRequest(text: text, model: model, mode: mode, replacing: replacing, attachments: files, refs: refs))
        }
    }

    private func deliver(_ r: PendingRequest) {
        if Self.asksBeforeTask, profile.usesTasks, ChatIntent.isRequest(r.text) {
            pending = r
        } else {
            send(r.text, model: r.model, mode: r.mode, replacing: r.replacing, attachments: r.attachments, refs: r.refs)
        }
    }

    /// «Сделать в чате»: прежняя отправка.
    func confirmChat() {
        guard let p = pending else { return }
        pending = nil
        send(p.text, model: p.model, mode: p.mode, replacing: p.replacing, attachments: p.attachments, refs: p.refs)
    }

    /// «Завести задачу»: Claude оформляет задачу в tasks/ и ничего не выполняет.
    func confirmTask() {
        guard let p = pending else { return }
        pending = nil
        send(ClaudePrompts.asTask(p.text, files: profile == .files), display: p.text, model: p.model, mode: p.mode, replacing: p.replacing, attachments: p.attachments, refs: p.refs)
    }

    /// Отмена: текст возвращается в поле, чтобы его можно было поправить.
    func cancelPending() {
        guard let p = pending else { return }
        pending = nil
        editing = p.replacing
        returnToInput([p.text], p.attachments, p.refs)
    }

    func unqueue(_ id: UUID) {
        let files = queue.filter { $0.id == id }.flatMap(\.attachments)
        queue.removeAll { $0.id == id }
        release(files)
    }

    /// The next queued message; after a stop or an error the user asks for it.
    func sendQueued() {
        guard !isRunning, pending == nil, !queue.isEmpty, queueHolds?() != true else { return }
        let q = queue.removeFirst()
        deliver(PendingRequest(text: q.text, model: q.model, mode: q.mode, attachments: q.attachments, refs: q.refs))
    }

    // MARK: The last request again

    /// «Повторить» and «Изменить» are offered for it.
    var lastRequest: Message? {
        isRunning || pending != nil ? nil : messages.last { $0.role == .user }
    }

    func repeatLast() {
        guard let m = lastRequest else { return }
        cancelEditing()
        let model = m.model.flatMap(ClaudeModel.init(rawValue:)) ?? .current
        // A quick action shows its label instead of the prompt.
        let typed = m.prompt == nil || m.prompt == ClaudePrompts.asTask(m.text, files: profile == .files)
        send(m.prompt ?? m.text, display: m.text, model: model, mode: typed ? mode : .ask, replacing: m.id, attachments: m.attachments ?? [], refs: m.refs ?? [])
    }

    /// The shown text is edited; a quick action shows its label, so there the request itself.
    func editLast() {
        guard let m = lastRequest, editing == nil else { return }
        let asTask = m.prompt == ClaudePrompts.asTask(m.text, files: profile == .files)
        draft = input
        draftAttachments = attachments
        draftRefs = fileRefs
        attachments = m.attachments ?? []
        fileRefs = m.refs ?? []
        input = asTask ? m.text : m.prompt ?? m.text
        editing = m.id
    }

    func cancelEditing() {
        guard editing != nil else { return }
        let dropped = attachments
        input = ""
        attachments = []
        fileRefs = []
        endEditing()
        release(dropped)
    }

    private func endEditing() {
        editing = nil
        let d = draft
        draft = ""
        attachments += draftAttachments.filter { !attachments.contains($0) }
        draftAttachments = []
        fileRefs += draftRefs.filter { !fileRefs.contains($0) }
        draftRefs = []
        if !d.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { returnToInput([d]) }
    }

    /// New chat with everything before the request; the old chat stays in history. false: Claude's session at that
    /// moment is unknown (an old chat), the request just goes on as a new message.
    private func startBranch(at id: UUID) -> Bool {
        guard let m = lastRequest, m.id == id, let base = m.base,
              let i = messages.firstIndex(where: { $0.id == id }) else { return false }
        persist()
        let kept = Array(messages[..<i]), mode = mode
        clear()
        self.mode = mode
        messages = kept
        sessionID = base.session
        point = base.point
        branch = base.session == nil ? nil : base
        return true
    }

    private var base: Base? {
        if let branch { return branch }
        guard let sessionID else { return Base() }
        return point.map { Base(session: sessionID, point: $0) }
    }

    /// `model`: planning actions pass `.planning`; free chat stays on `.current`.
    /// `mode`: only typed messages pass the conversation's; quick actions and the digest always ask.
    /// `replacing`: the last request, asked again from its place in the conversation.
    func send(_ prompt: String, display: String? = nil, model: ClaudeModel = .current, mode: Mode = .ask,
              replacing: UUID? = nil, attachments files: [ChatAttachment] = [], refs: [ChatFileRef] = []) {
        guard !isRunning else { return }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !files.isEmpty || !refs.isEmpty else { return }
        // Quick actions come here directly: while a task of the queue works in the folder they are not sent.
        if queueHolds?() == true {
            messages.append(Message(role: .info, text: "В этой папке идёт задача очереди: запрос не отправлен, повтори его после неё"))
            return
        }
        // The file may have gone while the request waited: nothing is sent, the request stays.
        if !refs.isEmpty, !checkRefs(refs, shown: true) {
            if replacing == nil { returnToInput([text], files, refs) }
            return
        }
        // One dialogue answers in a folder: otherwise the copy couldn't tell whose changes they are.
        if profile.backsUp, let why = waitReason?() {
            if replacing == nil { returnToInput([text], files, refs) }
            messages.append(Message(role: .info, text: why))
            return
        }
        endEditing()
        if let replacing { _ = startBranch(at: replacing) }
        let shown = display ?? text
        messages.append(Message(role: .user, text: shown, prompt: shown == text ? nil : text, model: model.rawValue, base: base,
                                attachments: files.isEmpty ? nil : files, refs: refs.isEmpty ? nil : refs))
        if profile.usesGit, let note = beforeSend?() { messages.append(Message(role: .info, text: note)) }
        refusal = nil
        refused = nil
        let run = Run(text: text, files: files, refs: refs, model: model, mode: profile.offersAuto ? mode : .ask)
        if profile.backsUp { startBackup(run) } else { launch(run, nil) }
        persist()
    }

    private func launch(_ run: Run, _ backup: FilesBackup.Backup?) {
        let p = makeProcess(), chat = chatID
        // A run of a chat already left must not write to the new one.
        weak var weakP = p
        p.onEvent = { [weak self] e in
            switch e {
            case .text(let t): self?.live(weakP)?.finishText(t)
            case .notice(let t): self?.live(weakP)?.messages.append(Message(role: .info, text: t))
            // Comes from `onTool`.
            case .tool: break
            }
        }
        p.onDelta = { [weak self] in self?.live(weakP)?.stream($0) }
        p.onTool = { [weak self] in self?.live(weakP)?.show($0) }
        p.onContext = { [weak self] in self?.live(weakP)?.context = $0 }
        let office: OfficeAccess?
        do { office = try OfficeAccess.files(profile.restricted ? officeAccess?() : nil, run.mcp) } catch {
            messages.append(Message(role: .error, text: error.localizedDescription))
            if let backup { finish(backup, chat: chat, request: nil) }
            isRunning = false
            persist()
            return
        }
        let configFile = office?.configFile
        p.onExit = { [weak self] s in
            if let configFile { try? FileManager.default.removeItem(at: configFile) }
            guard let self, let p = weakP else { return }
            if proc === p { finished(s, point: p.point, p) } else { closed(p, s, chat: chat) }
        }
        p.onPermission = { [weak self] r in
            guard let s = self?.live(weakP) else { return }
            if s.profile == .files, s.filesMCP?.isAlways(r.tool) == true {
                weakP?.respond(r, allow: true, always: false)
                s.messages.append(Message(role: .tool, text: "Разрешено всегда: " + r.title))
                return
            }
            s.permissions.append(r)
            Attention.request()
        }
        let files = run.files
        let note = ChatAttachment.note(files) { url($0).path }
        let full = [run.text, note, ChatFileRefs.note(run.refs)].filter { !$0.isEmpty }.joined(separator: "\n\n")
        if let why = office?.blocked, officeNoted.insert(why).inserted { messages.append(Message(role: .info, text: why)) }
        // Every time: a failed server is checked again for each answer and is left out of each.
        for why in run.mcp?.notes ?? [] { messages.append(Message(role: .info, text: why)) }
        do {
            if profile.usesChannel {
                let id = messages.last { $0.role == .user }?.id ?? UUID()
                chiefRequest = id.uuidString
                var o = try ClaudeOptions.chief(prompt: ChiefPrompt.turn(full, message: id, project: chiefHint?()),
                                                systemPrompt: systemPrompt, model: run.model.alias, resume: sessionID,
                                                channel: chiefChannel?() ?? ChiefChannel(), cwd: cwd)
                o.fromChat = true
                o.partial = true
                try p.start(o, executable: executable)
            } else {
            try p.start(ClaudeOptions(cwd: cwd, prompt: full, systemPrompt: [systemPrompt, office?.prompt].compactMap { $0 }.joined(separator: "\n\n"),
                                      model: run.model.alias,
                                      resume: branch?.session ?? sessionID, fork: branch != nil, resumeAt: branch?.point,
                                      permissionMode: run.mode.permission, allowedTools: profile.allowedTools + (office?.tools ?? []), tools: profile.tools,
                                      fromChat: true, partial: true, imageFiles: files.compactMap(imageURL),
                                      readOnlyDirs: profile.restricted ? [] : [historyRoot], restricted: profile.restricted,
                                      mcpConfig: office?.mcpConfig),
                        executable: executable)
            }
            proc = p
            if let backup {
                backups[ObjectIdentifier(p)] = BackupRun(backup: backup, chat: chat, request: messages.last { $0.role == .user }?.id)
            }
            stopAsked = false
            isRunning = true
        } catch {
            if let configFile { try? FileManager.default.removeItem(at: configFile) }
            isRunning = false
            messages.append(Message(role: .error, text: error.localizedDescription))
            if let backup { finish(backup, chat: chat, request: nil) }
        }
        persist()
    }

    // MARK: Copy of the folder

    /// Claude starts after the copy; a stop, leaving the chat and a failure all end here without it.
    private func startBackup(_ run: Run) {
        let token = UUID(), flag = BackupFlag()
        backupToken = token
        backupFlag = flag
        backingUp = true
        isRunning = true
        let folder = cwd, service = backup, previous = finishTask, mcp = filesMCP
        Task { [weak self] in
            await previous?.value
            // Checked while the copy is made: a silent server holds the answer no longer than the limit.
            let probing = Task { await mcp?.prepare() }
            let r = await Task.detached(priority: .userInitiated) {
                Result {
                    if flag.isSet { throw FilesBackup.Refusal.cancelled }
                    return try service.create(folder) { flag.isSet }
                }
            }.value
            guard let self, backupToken == token else {
                // The chat was left meanwhile: the copy still has to be let go.
                if case .success(let b) = r { if let self { finish(b, chat: nil, request: nil) } else { _ = try? service.finish(b) } }
                return
            }
            var run = run
            run.mcp = await probing.value
            guard backupToken == token else {
                if case .success(let b) = r { finish(b, chat: nil, request: nil) }
                return
            }
            backingUp = false
            backupToken = nil
            backupFlag = nil
            switch r {
            case .success(let b):
                if !b.skipped.isEmpty { messages.append(Message(role: .info, text: FilesChatBackup.skippedNote(b.skipped))) }
                launch(run, b)
            case .failure(let e): refuse(e, run)
            }
        }
    }

    private func cancelBackup() {
        backupFlag?.cancel()
        backupFlag = nil
        backupToken = nil
        backingUp = false
        isRunning = false
    }

    private func refuse(_ e: Error, _ run: Run) {
        isRunning = false
        let why = e as? FilesBackup.Refusal
        if !holdsFolder { onIdle?() }
        if why == .cancelled { return }
        let skip = why?.canRunWithoutBackup ?? false
        refused = run
        refusal = BackupRefusal(reason: e.localizedDescription, canSkip: skip)
        messages.append(Message(role: .error, text: "Копия папки не сделана: \(e.localizedDescription). Claude не запущен, запрос остался."))
        persist()
    }

    /// «Запустить без копии»: one run, the user decided.
    func runWithoutBackup() {
        guard let run = refused, refusal?.canSkip == true, !isRunning else { return }
        if othersRunning?() == true || !closing.isEmpty || finishing > 0 {
            messages.append(Message(role: .info, text: "Без копии не запускаю: в этой папке, внутри неё или над ней уже работает Claude."))
            return
        }
        refused = nil
        refusal = nil
        messages.append(Message(role: .info, text: "Запуск без копии: изменения Claude нельзя будет сверить и откатить"))
        launch(run, nil)
    }

    func dismissRefusal() {
        refusal = nil
        refused = nil
    }

    /// Compares the folder with its copy and lets the copy go; the next copy waits for it.
    private func finish(_ b: FilesBackup.Backup, chat: UUID?, request: UUID?) {
        finishing += 1
        let service = backup, previous = finishTask
        finishTask = Task { [weak self] in
            await previous?.value
            let r = await Task.detached(priority: .utility) { Result { try service.finish(b) } }.value
            guard let self else { return }
            finishing -= 1
            if case .success(let c) = r {
                changes = c
                if let chat { addCard(c, backup: b.id, chat: chat, request: request) }
            }
            if !holdsFolder { onIdle?() }
        }
    }

    /// Under the answer of its request, not under the next one that was sent meanwhile. No changes — no card.
    private func addCard(_ c: FilesChanges, backup id: String, chat: UUID, request: UUID?) {
        let shown = FilesResult(backup: id, changes: c)
        let card = shown.changes.isEmpty ? nil : shown
        let unverified = shown.changes.unverified
        let m = card.map { Message(role: .info, text: $0.summary, files: $0) }
            ?? (unverified.isEmpty ? nil : Message(role: .info, text: "Не удалось сверить с копией: " + unverified.prefix(5).joined(separator: ", ")))
        let written = FilesTasks.written(c)
        let t = written.isEmpty ? nil : Message(role: .info, text: "Задачи: \(written.count)", tasks: written)
        let added = [m, t].compactMap { $0 }
        guard !added.isEmpty else { return }
        func place(_ list: inout [Message]) {
            let from = request.flatMap { r in list.firstIndex { $0.id == r } }
            if let from, let next = list[(from + 1)...].firstIndex(where: { $0.role == .user }) {
                list.insert(contentsOf: added, at: next)
            } else {
                list.append(contentsOf: added)
            }
        }
        if chat == chatID {
            place(&messages)
            persist()
        } else if let i = history.firstIndex(where: { $0.id == chat }) {
            var r = history[i]
            place(&r.messages)
            history[i] = r
            ChatHistory.save(r, cwd: cwd, in: historyRoot)
            onPersist?(r)
        }
    }

    /// nil: the files can be put back. The reason otherwise.
    func restoreBlock(_ r: FilesResult) -> String? {
        if let why = r.restoreBlock(copyExists: r.backup.map(backup.exists) ?? false) { return why }
        if othersRunning?() == true { return "В этой папке, внутри неё или над ней работает Claude" }
        return isRunning || finishing > 0 ? "Идёт ответ Claude: вернуть можно после него" : nil
    }

    /// Puts files back from the copy (nil `paths` — all of them) and says what came out in the chat.
    @discardableResult
    func restore(_ r: FilesResult, paths: [String]? = nil, confirmed: [String: String] = [:]) async -> FilesRestored? {
        guard let id = r.backup, restoreBlock(r) == nil else { return nil }
        let service = backup, chat = chatID, previous = finishTask
        // The next run and its copy wait for the files to be back.
        finishing += 1
        let work = Task.detached(priority: .userInitiated) {
            await previous?.value
            return Result { try service.restore(id, paths, confirmed) }
        }
        finishTask = Task { _ = await work.value }
        let out = await work.value
        finishing -= 1
        guard chat == chatID else { return try? out.get() }
        switch out {
        case .success(let done):
            messages.append(Message(role: .info, text: Self.restoreNote(done)))
            persist()
            return done
        case .failure(let e):
            messages.append(Message(role: .error, text: "Вернуть не удалось: \(e.localizedDescription)"))
            persist()
            return nil
        }
    }

    static func restoreNote(_ r: FilesRestored) -> String {
        let done = r.outcomes.values.filter { $0 == .restored }.count
        let same = r.outcomes.values.filter { $0 == .same }.count
        let kept = r.conflicts.count
        var failed: [String] = []
        for (p, o) in r.outcomes.sorted(by: { $0.key < $1.key }) { if case .failed(let why) = o { failed.append("\(p): \(why)") } }
        var parts = ["возвращено: \(done)"]
        if same > 0 { parts.append("уже как было: \(same)") }
        if kept > 0 { parts.append("изменены после запуска и не тронуты: \(kept)") }
        if !failed.isEmpty { parts.append("не удалось: " + failed.prefix(3).joined(separator: "; ") + (failed.count > 3 ? " и ещё \(failed.count - 3)" : "")) }
        if r.rescue != nil { parts.append("заменённые версии сохранены в копии") }
        return "Файлы: " + parts.joined(separator: ", ")
    }

    private func release(_ p: ClaudeProcess) {
        if let b = backups.removeValue(forKey: ObjectIdentifier(p)) { finish(b.backup, chat: b.chat, request: b.request) }
    }

    private func live(_ p: ClaudeProcess?) -> ClaudeSession? {
        p != nil && proc === p ? self : nil
    }

    // MARK: Streamed text

    /// Message being written by pieces, its text so far and when it was last shown.
    @ObservationIgnored private var streaming: UUID?
    @ObservationIgnored private var streamed = ""
    @ObservationIgnored private var shownAt = Date.distantPast
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    /// Markdown is drawn again on every change: no more often than this.
    nonisolated static let streamInterval = 0.15

    private func stream(_ piece: String) {
        streamed += piece
        if streaming == nil {
            let m = Message(role: .assistant, text: streamed)
            streaming = m.id
            messages.append(m)
            shownAt = Date()
        } else if Date().timeIntervalSince(shownAt) >= Self.streamInterval {
            flushStream()
        } else if flushTask == nil {
            flushTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.streamInterval))
                guard !Task.isCancelled else { return }
                self?.flushStream()
            }
        }
    }

    private func flushStream() {
        flushTask?.cancel()
        flushTask = nil
        guard let id = streaming, let i = messages.lastIndex(where: { $0.id == id }) else { return }
        messages[i].text = streamed
        shownAt = Date()
    }

    /// The whole text of the answer: replaces the streamed one, so it isn't shown twice.
    private func finishText(_ text: String) {
        if let id = streaming, let i = messages.lastIndex(where: { $0.id == id }) {
            messages[i].text = text
            // The flush in `endStream` must not put the draft back.
            streamed = text
        } else {
            messages.append(Message(role: .assistant, text: text))
        }
        endStream()
    }

    /// What was streamed stays as it is (a stop in the middle of a word).
    private func endStream() {
        flushStream()
        streaming = nil
        streamed = ""
    }

    private func show(_ e: ClaudeToolEvent) {
        endStream()
        switch e {
        case .started(let call, let title):
            messages.append(Message(role: .tool, text: title, tool: call))
        case .finished(let id, let result, let failed):
            guard let i = messages.lastIndex(where: { $0.tool?.id == id }) else { return }
            messages[i].tool?.result = result
            messages[i].tool?.state = failed ? .failed : .done
        }
    }

    /// «Файлы»: only a tool of the person's MCP server, read-only or of a trusted one; the app keeps the rule.
    func canAlways(_ r: PermissionRequest) -> Bool {
        profile.offersAlways || (profile == .files && filesMCP?.canAlways(r.tool) == true)
    }

    func answer(_ r: PermissionRequest, allow: Bool, always: Bool = false) {
        var always = always && allow
        if profile == .files {
            // Claude would write the rule into the folder: the app remembers the tool itself and answers just once.
            always = always && canAlways(r)
            if always { filesMCP?.remember(r.tool) }
            proc?.respond(r, allow: allow, always: false)
        } else {
            proc?.respond(r, allow: allow, always: always)
        }
        permissions.removeAll { $0.id == r.id }
        messages.append(Message(role: .tool, text: (allow ? (always ? "Разрешено всегда: " : "Разрешено: ") : "Отклонено: ") + r.title))
    }

    private func finished(_ s: ClaudeRunStats, point p: String?, _ run: ClaudeProcess) {
        permissions = []
        isRunning = false
        proc = nil
        release(run)
        endStream()
        interruptTools()
        (sessionID, point, branch) = adopted(s, p, session: sessionID, point: point, branch: branch)
        let stopped = s.stopped || stopAsked
        if stopped {
            messages.append(Message(role: .info, text: "Остановлено"))
        } else if s.failed {
            messages.append(Message(role: .error, text: s.errorText))
            if s.errorText.localizedCaseInsensitiveContains("no conversation found") {
                // Claude's own session file is gone: continue without the old context.
                sessionID = nil
                point = nil
                branch = nil
                messages.append(Message(role: .info, text: "Старая сессия Claude недоступна — следующее сообщение начнёт новый контекст"))
            }
            if profile.restricted, s.errorText.localizedCaseInsensitiveContains("unknown option") {
                messages.append(Message(role: .info, text: "Эта версия claude не знает защиту папки (--restricted). Обнови claude (проверено на 2.1.325) и отправь запрос снова"))
            }
        }
        totalCost += s.costUSD ?? 0
        Spend.shared.add(s, project: title, kind: profile.spendKind)
        if let r = chiefRequest, s.costUSD != nil || s.gotResult { onChiefCost?(s.costUSD, r) }
        chiefRequest = nil
        if !s.summary.isEmpty { messages.append(Message(role: .info, text: s.summary)) }
        persist()
        onFinish?()
        if !stopped, !s.failed, s.gotResult { sendQueued() }
        if !holdsFolder { onIdle?() }
    }

    /// A run stopped by leaving its chat: the saved chat gets its session and cost.
    private func closed(_ p: ClaudeProcess, _ s: ClaudeRunStats, chat: UUID) {
        closing.removeAll { $0 === p }
        release(p)
        Spend.shared.add(s, project: title, kind: profile.spendKind)
        if chat == chatID {
            // Opened again meanwhile.
            if !isRunning { (sessionID, point, branch) = adopted(s, p.point, session: sessionID, point: point, branch: branch) }
            totalCost += s.costUSD ?? 0
            persist()
        } else if let i = history.firstIndex(where: { $0.id == chat }) {
            var r = history[i]
            (r.sessionID, r.point, r.branch) = adopted(s, p.point, session: r.sessionID, point: r.point, branch: r.branch)
            r.totalCost += s.costUSD ?? 0
            history[i] = r
            ChatHistory.save(r, cwd: cwd, in: historyRoot)
            onPersist?(r)
        }
        onFinish?()
    }

    /// Session, point and branch after a run. Until the branch has its own session the next request must start
    /// from the same place.
    private func adopted(_ s: ClaudeRunStats, _ p: String?, session: String?, point: String?,
                         branch: Base?) -> (session: String?, point: String?, branch: Base?) {
        (s.sessionID ?? session, p ?? point, s.sessionID == nil || s.sessionID == branch?.session ? branch : nil)
    }
}
