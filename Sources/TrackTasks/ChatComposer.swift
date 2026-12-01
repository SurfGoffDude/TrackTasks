import SwiftUI
import TrackTasksCore

/// Files offered for `@` in the chat. Reads the disk: off the main thread.
enum ChatFiles {
    static let skipped: Set<String> = [".git", "node_modules", ".build", ".venv", "venv", "dist", "build", "target", "DerivedData", "Pods"]

    static func list(_ cwd: URL, limit: Int = 8000, git useGit: Bool = true) -> [String] {
        guard useGit else { return walk(cwd, limit: limit) }
        let out = Worktrees.git(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], in: cwd)
        let git = out.ok ? out.out.split(separator: "\0").map(String.init) : []
        return git.isEmpty ? walk(cwd, limit: limit) : git
    }

    /// Level by level, so that with a limit every project of the folder still gets some.
    static func walk(_ root: URL, limit: Int, depth: Int = 6) -> [String] {
        var files: [String] = [], level = [""], seen = 0
        for _ in 0..<depth where !level.isEmpty {
            var next: [String] = []
            for dir in level {
                let url = dir.isEmpty ? root : root.appendingPathComponent(dir)
                let items = (try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)) ?? []
                for u in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    seen += 1
                    if files.count >= limit || seen > limit * 5 { return files }
                    let name = u.lastPathComponent, path = dir.isEmpty ? name : dir + "/" + name
                    let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if v?.isSymbolicLink == true { continue }
                    if v?.isDirectory == true {
                        if !skipped.contains(name) { next.append(path) }
                    } else {
                        files.append(path)
                    }
                }
            }
            level = next
        }
        return files
    }
}

/// Answer of `/tasks`.
enum ChatTasks {
    static let limit = 60

    static func markdown(_ projects: [(name: String?, tasks: [TaskItem])]) -> String {
        var open: [(name: String?, task: TaskItem)] = []
        for p in projects {
            for t in p.tasks where t.status != .done { open.append((p.name, t)) }
        }
        func order(_ t: TaskItem) -> Int { (t.status == .doing ? 10 : 0) + t.priority.rank }
        open.sort { order($0.task) > order($1.task) }
        guard !open.isEmpty else { return "Открытых задач нет." }
        var lines: [String] = open.prefix(limit).map { name, t in
            let project = name.map { "**" + $0 + "** · " } ?? ""
            return "- \(project)\(t.title) — \(t.status.title.lowercased()), \(t.priority.title.lowercased())"
        }
        if open.count > limit { lines.append("- …и ещё \(open.count - limit)") }
        return "Открытые задачи: \(open.count)\n\n" + lines.joined(separator: "\n")
    }
}

/// Field of the chat with everything above it: permissions, the «task or chat» card, the queue, suggestions.
struct ChatComposer: View {
    @Bindable var session: ClaudeSession
    let actions: [QuickAction]
    /// Open tasks for `/tasks`, as Markdown.
    let tasks: () -> String
    @FocusState private var focused: Bool
    @AppStorage(ClaudeModel.storageKey) private var model: ClaudeModel = .auto
    @State private var files: [String] = []
    @State private var filesRead = Date.distantPast
    @State private var found: [String] = []
    @State private var selection = 0
    /// Text for which the user closed the suggestions.
    @State private var dismissed: String?
    @State private var targeted = false

    private struct Suggestion: Identifiable {
        var title: String
        var hint: String
        /// Text of the field once chosen.
        var text: String
        var runs: Bool
        /// A file of the folder: in «Файлы» it becomes a chip instead of text.
        var file: String? = nil
        var id: String { title }
    }

    var body: some View {
        VStack(spacing: 8) {
            ForEach(session.permissions) { r in
                PermissionCard(request: r, canAlways: session.canAlways(r), appKeeps: session.profile == .files,
                               mcpCall: session.profile == .files ? session.filesMCP?.describe(r) : nil) { allow, always in
                    session.answer(r, allow: allow, always: always)
                }
            }
            if session.backingUp { backupBar }
            if let r = session.refusal { refusalCard(r) }
            if let p = session.pending {
                pendingCard(p)
            }
            if !session.queue.isEmpty { queue }
            if !session.messages.isEmpty { quickActions }
            if session.editing != nil { editingBar }
            let list = suggestions
            if !list.isEmpty { suggestionList(list) }
            if !session.external.isEmpty { ExternalFilesCard(session: session) }
            attachments
            field
        }
        .padding(12)
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 14).strokeBorder(Color.accentColor, lineWidth: 2).padding(4)
                    .allowsHitTesting(false)
            }
        }
        .overlay { ChatDropArea(focused: focused, targeted: $targeted) { session.profile.namesFiles ? session.addFiles($0) : session.attach($0) } }
        .onAppear { focused = true }
        .onChange(of: session.input) { selection = 0 }
        .onChange(of: session.editing) { if session.editing != nil { focused = true } }
        .task(id: query) { await findFiles() }
    }

    private var quickActions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(actions) { a in
                    Button(a.title, action: a.run)
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(session.isRunning || a.blocked != nil)
                        .help(a.blocked ?? "")
                        .accessibilityHint(a.blocked ?? "")
                }
            }
        }
    }

    @ViewBuilder private var attachments: some View {
        if let e = session.attachError {
            HStack(alignment: .top, spacing: 6) {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { session.attachError = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Скрыть")
            }
            .font(.caption)
        }
        if !session.fileRefs.isEmpty || session.attaching > 0 && session.profile.namesFiles {
            HStack(spacing: 6) {
                ChatFileList(files: session.fileRefs, session: session, editable: true)
                if session.attaching > 0 { ProgressView().controlSize(.small) }
            }
        }
        if !session.attachments.isEmpty || session.attaching > 0 && !session.profile.namesFiles {
            HStack(spacing: 6) {
                ChatAttachmentList(attachments: session.attachments, session: session) { session.detach($0) }
                if session.attaching > 0 { ProgressView().controlSize(.small) }
            }
        }
    }

    private func pickFiles() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.prompt = "Прикрепить"
        p.begin { r in
            if r == .OK { session.profile.namesFiles ? session.addFiles(p.urls) : session.attach(p.urls.map { .file($0) }) }
        }
    }

    private var isEmpty: Bool {
        session.attachments.isEmpty && session.fileRefs.isEmpty && session.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if session.profile.allowsAttachments || session.profile.namesFiles {
                Button(action: pickFiles) { Image(systemName: "paperclip") }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .help(session.profile.namesFiles ? "Указать файлы (можно перетащить из списка или Finder)" : "Прикрепить файлы (можно перетащить или вставить)")
                    .accessibilityLabel(session.profile.namesFiles ? "Указать файлы" : "Прикрепить файлы")
            }
            TextField("Напиши… @ — файл, / — команда", text: $session.input, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit(submit)
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.tab) { complete() }
                .onKeyPress(.escape) { closeSuggestions() }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
            Button(action: send) {
                Image(systemName: session.isRunning ? "text.line.last.and.arrowtriangle.forward" : "arrow.up")
                    .font(.body.weight(.bold))
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .help(session.isRunning ? "В очередь: отправится после ответа" : "Отправить")
            .disabled(isEmpty || session.attaching > 0 || session.pending != nil)
            .keyboardShortcut(.return, modifiers: .command)
        }
    }

    // MARK: Suggestions

    private var query: String? { ChatInput.fileToken(session.input)?.query }

    private var commands: [ChatInput.Command] {
        // «mode» before «model»: Enter after «/mode» takes the first match.
        let builtin: [ChatInput.Command] = [.init("new", "Новый диалог"),
         .init("mode", "Права: ask — спрашивать, auto — решает Claude", values: ClaudeSession.Mode.allCases.map(\.rawValue)),
         .init("model", "Модель", values: ClaudeModel.allCases.map(\.rawValue)),
         .init("stop", "Остановить ответ"),
         .init("tasks", "Открытые задачи"),
         .init("help", "Что умеет чат")]
        return builtin.filter { session.profile.commands.contains($0.name) }
            + actions.map { .init(ChatInput.slug($0.title), $0.title) }
    }

    private var suggestions: [Suggestion] {
        let text = session.input
        guard focused, dismissed != text else { return [] }
        if let t = ChatInput.fileToken(text) {
            if session.profile.namesFiles {
                return found.map { Suggestion(title: $0, hint: "", text: text.replacingCharacters(in: t.range, with: ""), runs: false, file: $0) }
            }
            return found.map { Suggestion(title: $0, hint: "", text: ChatInput.insert($0, in: text, at: t), runs: false) }
        }
        return ChatInput.completions(text, commands: commands)
            .map { Suggestion(title: $0.text, hint: $0.hint, text: $0.text, runs: $0.runs) }
    }

    private func findFiles() async {
        guard let q = query else { found = []; return }
        if Date().timeIntervalSince(filesRead) > 30 {
            let cwd = session.cwd, git = session.profile.usesGit
            let list = await Task.detached(priority: .userInitiated) { ChatFiles.list(cwd, git: git) }.value
            guard !Task.isCancelled || files.isEmpty else { return }
            files = list
            filesRead = Date()
        }
        let all = files
        let best = await Task.detached(priority: .userInitiated) { ChatInput.rank(all, query: q) }.value
        guard !Task.isCancelled else { return }
        found = best
        selection = 0
    }

    private func suggestionList(_ list: [Suggestion]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(list.enumerated()), id: \.element.id) { i, s in
                Button { choose(s, run: true) } label: {
                    HStack(spacing: 8) {
                        Text(s.title).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(s.hint).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(i == selection ? AnyShapeStyle(Color.accentColor.opacity(0.25)) : AnyShapeStyle(.clear),
                                in: .rect(cornerRadius: 6))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 12))
    }

    private func move(_ d: Int) -> KeyPress.Result {
        let n = suggestions.count
        guard n > 0 else { return .ignored }
        selection = (min(selection, n - 1) + d + n) % n
        return .handled
    }

    private var chosen: Suggestion? {
        let list = suggestions
        return list.isEmpty ? nil : list[min(selection, list.count - 1)]
    }

    private func complete() -> KeyPress.Result {
        guard let s = chosen else { return .ignored }
        choose(s, run: false)
        return .handled
    }

    private func closeSuggestions() -> KeyPress.Result {
        guard !suggestions.isEmpty else { return .ignored }
        dismissed = session.input
        return .handled
    }

    private func choose(_ s: Suggestion, run: Bool) {
        session.input = s.text
        if let f = s.file { session.addFiles([session.cwd.appendingPathComponent(f)]) }
        if run, s.runs { send() } else { focused = true }
    }

    /// Enter: the open suggestion first.
    private func submit() {
        guard let s = chosen else { return send() }
        // The file is already typed in full: nothing to choose.
        if !session.profile.namesFiles, let q = query, q == s.title { return send() }
        choose(s, run: true)
    }

    // MARK: Sending

    private func send() {
        let text = session.input
        if let (c, argument) = ChatInput.parse(text, commands: commands) {
            if run(c, argument) { session.input = "" }
            return
        }
        guard session.pending == nil, session.attaching == 0 else { return }
        session.input = ""
        session.submit(text, model: model)
    }

    /// Local commands never reach claude. false: the text stays in the field.
    private func run(_ c: ChatInput.Command, _ argument: String) -> Bool {
        if c.values.isEmpty, !argument.isEmpty {
            session.note("У команды `/\(c.name)` нет параметров.")
            return false
        }
        switch c.name {
        case "new":
            // Unsent texts come back to the field, the command itself doesn't.
            session.input = ""
            session.reset()
            return false
        case "stop": session.stop()
        case "tasks": session.note(tasks())
        case "help": session.note(help)
        case "mode": return session.modeCommand(argument)
        case "model":
            if argument.isEmpty {
                session.note("Модель: \(model.title). Доступны: " + ClaudeModel.allCases.map { "`\($0.rawValue)`" }.joined(separator: ", "))
            } else if let m = ClaudeModel(rawValue: argument.lowercased()) {
                model = m
                session.note("Модель: \(m.title) — со следующего сообщения")
            } else {
                session.note("Нет модели «\(argument)». Доступны: " + ClaudeModel.allCases.map { "`\($0.rawValue)`" }.joined(separator: ", "))
                return false
            }
        default:
            guard !session.isRunning else {
                session.note("Дождись ответа: быстрые действия в очередь не ставятся.")
                return false
            }
            if let a = actions.first(where: { ChatInput.slug($0.title) == c.name }) {
                if let why = a.blocked { session.note(why); return false }
                a.run()
            }
        }
        return true
    }

    private var help: String {
        commands.map { "- `/\($0.name)` — \($0.hint)" }.joined(separator: "\n")
            + (session.profile == .files
               ? "\n\n`@` — указать файл папки: он появится плашкой над полем. Скрепка или перетаскивание из списка и Finder — то же; файл вне папки копируется во «Входящие» после подтверждения. Enter во время ответа ставит сообщение в очередь. Перед каждым ответом приложение делает копию папки; Claude видит только её. Команды Bash — только с твоего разрешения. Остальные команды с `/` уходят в Claude Code."
               : "\n\n`@` — вставить путь к файлу. Скрепка, перетаскивание или ⌘V — приложить файлы. Enter во время ответа ставит сообщение в очередь. Режим прав относится к диалогу; быстрые действия всегда спрашивают. Остальные команды с `/` уходят в Claude Code.")
    }

    // MARK: Cards

    private var backupBar: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("Делаю копию папки…").font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button("Отмена") { session.stop() }
                .buttonStyle(.glass)
                .controlSize(.small)
        }
    }

    private func refusalCard(_ r: ClaudeSession.BackupRefusal) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Копия не сделана, Claude не запущен", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
            Text(r.reason).font(.caption).foregroundStyle(.secondary)
            if r.canSkip {
                Text("Без копии изменения Claude нельзя будет сверить и откатить. Запуск — один раз.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                if r.canSkip {
                    Button("Запустить без копии") { session.runWithoutBackup() }.buttonStyle(.glass)
                }
                Button("Закрыть") { session.dismissRefusal() }.buttonStyle(.glass)
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular.tint(.orange.opacity(0.18)), in: .rect(cornerRadius: 14))
    }

    private var editingBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "pencil")
            Text("Изменение последнего запроса").lineLimit(1)
            Spacer(minLength: 4)
            Button("Отмена") { session.cancelEditing() }
                .buttonStyle(.glass)
                .controlSize(.small)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// The message goes in Auto whatever the switch says now.
    private var autoMark: some View {
        Text("Auto").font(.caption.weight(.medium)).foregroundStyle(.orange)
            .help("Уйдёт в режиме Auto: он был выбран при отправке")
    }

    private var queue: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("В очереди: \(session.queue.count)", systemImage: "text.line.first.and.arrowtriangle.forward")
                Spacer(minLength: 4)
                if !session.isRunning, session.pending == nil {
                    Button("Отправить") { session.sendQueued() }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(session.queue) { q in
                HStack(spacing: 6) {
                    Text(q.text.isEmpty ? q.attachments.map(\.name).joined(separator: ", ") : q.text).font(.callout).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !q.attachments.isEmpty {
                        Label("\(q.attachments.count)", systemImage: "paperclip").font(.caption).foregroundStyle(.secondary)
                    }
                    if q.mode == .auto { autoMark }
                    Button { session.unqueue(q.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Убрать из очереди")
                }
            }
        }
        .padding(8)
        .background(.primary.opacity(0.05), in: .rect(cornerRadius: 10))
    }

    private func pendingCard(_ p: ClaudeSession.PendingRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Завести задачу или сделать в чате?", systemImage: "questionmark.bubble.fill")
                    .font(.callout.weight(.semibold))
                if p.mode == .auto { autoMark }
            }
            Text(p.text)
                .font(.callout)
                .lineLimit(4)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.06), in: .rect(cornerRadius: 8))
            if !p.attachments.isEmpty { ChatAttachmentList(attachments: p.attachments, session: session) }
            Text(session.profile == .files
                 ? "Claude запишет задачу в список «Задачи» папки и делать её не станет: в очередь её поставишь ты. «Сделать в чате» — ответ сразу здесь."
                 : "Задача попадёт в tasks/, её выполнит очередь. В чате Claude пишет только в tasks/, about.md и spectrack.md — код он здесь не правит.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Button("Завести задачу") { session.confirmTask() }
                    .buttonStyle(.glassProminent)
                Button("Сделать в чате") { session.confirmChat() }
                    .buttonStyle(.glass)
                Spacer(minLength: 0)
                Button("Отмена") { session.cancelPending() }
                    .buttonStyle(.glass)
            }
            .controlSize(.small)
        }
        .padding(10)
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
    }
}
