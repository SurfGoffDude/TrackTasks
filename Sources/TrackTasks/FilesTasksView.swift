import SwiftUI
import TrackTasksCore

/// Words of the «Задачи» section of «Файлы»: for a person without programming, no service terms.
enum FilesTaskWords {
    /// `size` → simple words; "" — not set.
    static let sizes: [(value: String, title: String)] = [("", "Не указано"), ("s", "Быстро"), ("m", "Обычно"), ("l", "Сложно")]

    static func size(_ s: String) -> String { sizes.first { $0.value == s }?.title ?? "Не указано" }

    /// A `TaskLint` problem in simple words.
    static func problem(_ p: TaskProblem) -> String {
        switch p.kind {
        case .frontmatter: "Файл задачи повреждён: в начале нет служебных строк. Откройте его в редакторе или создайте задачу заново."
        case .field(let key):
            switch key {
            case "status": "Непонятное состояние задачи — выберите его в карточке."
            case "priority": "Непонятная важность — выберите её в карточке."
            case "size": "Непонятный размер — выберите его в карточке."
            case "created", "completed": "Дата в файле записана неверно."
            case "files": "Документ задачи указан неверно: нужен путь внутри папки."
            default: "В файле есть настройки для программистов — здесь они не используются."
            }
        case .missingCompleted: "Задача готова, но дата завершения не записана."
        case .fileName: "Необычное имя файла задачи — она видна, но лучше создать её заново."
        case .brokenDepend(let f): "Зависит от задачи, которой нет: \(f)."
        case .parkedDepend: "Зависит от задачи из архива или черновиков — её никто не сделает."
        case .badParent: "Неверная ссылка на основную задачу."
        case .badRepo: "В файле есть настройки для программистов — здесь они не используются."
        case .nameClash: "В архиве или черновиках есть задача с тем же именем файла."
        case .duplicate: "Есть другая задача с тем же названием."
        }
    }

    static let emptyTitle = "Задач пока нет"
    static let emptyHint = "Напишите выше, что нужно сделать, — задача появится здесь. Claude в чате тоже видит задачи папки."
    static let addPlaceholder = "Новая задача — название"
    static let addDetails = "Что сделать (по желанию)"
}

/// Free text at the top of a task body: before the first item and the first heading.
enum FilesTaskText {
    private static func end(_ lines: [String]) -> Int {
        let firstItem = MD.taskLines(lines).first ?? lines.count
        let firstHeading = lines.firstIndex { $0.range(of: #"^\s*#{1,6} "#, options: .regularExpression) != nil } ?? lines.count
        return min(firstItem, firstHeading)
    }

    static func lead(_ body: String) -> String {
        let lines = body.components(separatedBy: "\n")
        return lines[..<end(lines)].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func setLead(_ body: String, _ new: String) -> String {
        let lines = body.components(separatedBy: "\n")
        let rest = lines[end(lines)...].joined(separator: "\n")
        let text = new.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return rest }
        return rest.isEmpty ? text : text + "\n\n" + rest
    }
}

/// An open task card: the edit, the task as it was shown and the error of the last write.
@Observable @MainActor
final class FilesTaskEditor {
    let files: FilesStore
    var draft: TaskItem
    private(set) var base: TaskItem
    var error: String?
    private(set) var saving = false

    init(files: FilesStore, task: TaskItem) {
        self.files = files
        draft = task
        base = task
    }

    var changed: Bool { draft != base }

    /// Writes changed lines only (R2); a deleted file is not created again, the reason stays in `error`.
    @discardableResult
    func save() async -> Bool {
        guard changed, !saving else { return true }
        saving = true
        defer { saving = false }
        var t = draft
        t.title = t.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.title.isEmpty else { error = "Нужно название."; return false }
        if t.status == .done, t.completed.isEmpty { t.completed = Codec.today() }
        if t.status != .done { t.completed = "" }
        switch await files.saveTask(t, base: base) {
        case .saved(let s):
            base = s
            draft = s
            error = nil
            return true
        case .conflict(let c):
            error = "Задачу изменили, пока она была открыта (\(c.fields.joined(separator: ", "))). Правка не сохранена — закройте карточку и откройте снова."
            return false
        case .failed(let why):
            error = "Не сохранено: \(why)"
            return false
        }
    }

    func trash() async -> Bool {
        let ok = await files.trashTask(base)
        if !ok { error = files.taskError; files.taskError = nil }
        return ok
    }
}

/// «Задачи» of a folder: open ones on top, done ones folded; one-line adding; a card with the edit.
struct FilesTasksSection: View {
    let folder: FilesFolder
    @Environment(FilesStore.self) private var files
    @State private var title = ""
    @State private var details = ""
    @State private var adding = false
    @State private var showDone = false
    @State private var open: FilesTaskEditor?

    var body: some View {
        let mine = files.tasksFolder == folder.path ? files.tasks : []
        let active = mine.filter { $0.status != .done }
            .sorted { ($0.status == .doing ? 0 : 1, -$0.priority.rank) < ($1.status == .doing ? 0 : 1, -$1.priority.rank) }
        let done = mine.filter { $0.status == .done }
        VStack(spacing: 0) {
            addRow
            if let e = files.taskError {
                errorLabel(e) { files.taskError = nil }.padding(.horizontal, 12).padding(.bottom, 6)
            }
            Divider().opacity(0.4)
            if mine.isEmpty {
                ContentUnavailableView {
                    Label(FilesTaskWords.emptyTitle, systemImage: "checklist")
                } description: {
                    Text(FilesTaskWords.emptyHint)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    Section("Открытые · \(active.count)") {
                        ForEach(active) { row($0) }
                    }
                    if !done.isEmpty {
                        Section(isExpanded: $showDone) {
                            ForEach(done) { row($0) }
                        } header: {
                            Text("Сделанные · \(done.count)")
                        }
                    }
                }
                .listStyle(.sidebar)
                .accessibilityLabel("Задачи папки")
            }
        }
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
        .task(id: folder.path) { await files.reloadTasks().value }
        .task(id: files.openTask) { await openRequested() }
        .sheet(item: $open) { FilesTaskCard(editor: $0, folder: folder) }
    }

    /// «Открыть» from the chat's task card.
    private func openRequested() async {
        guard let name = files.openTask, files.selected == folder.path else { return }
        await files.reloadTasks().value
        files.openTask = nil
        if let t = files.tasks.first(where: { $0.fileName == name }) { open = FilesTaskEditor(files: files, task: t) }
    }

    private var addRow: some View {
        HStack(spacing: 8) {
            VStack(spacing: 4) {
                TextField(FilesTaskWords.addPlaceholder, text: $title)
                    .textFieldStyle(.plain)
                    .font(.body.weight(.medium))
                    .onSubmit(add)
                    .accessibilityLabel("Название новой задачи")
                TextField(FilesTaskWords.addDetails, text: $details)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .onSubmit(add)
                    .accessibilityLabel("Что сделать")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
            Button("Добавить", systemImage: "plus", action: add)
                .buttonStyle(.glassProminent)
                .disabled(adding || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Добавить задачу")
        }
        .padding(12)
    }

    private func add() {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !adding else { return }
        adding = true
        Task {
            if await files.createTask(title: t, body: details.trimmingCharacters(in: .whitespacesAndNewlines)) != nil {
                title = ""
                details = ""
            }
            adding = false
        }
    }

    private func row(_ t: TaskItem) -> some View {
        let (done, total) = MD.progress(t.body)
        return HStack(spacing: 8) {
            Image(systemName: t.status.icon).foregroundStyle(t.status.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(t.title).lineLimit(2).strikethrough(t.status == .done, color: .secondary)
                HStack(spacing: 6) {
                    Text(t.status.title)
                    if t.priority != .medium { Text("· \(t.priority.title.lowercased()) приоритет") }
                    if total > 0 { Text("· \(done) из \(total)") }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if !t.problems.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .help(t.problems.map(FilesTaskWords.problem).joined(separator: "\n"))
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { open = FilesTaskEditor(files: files, task: t) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(t.title)
        .accessibilityValue([t.status.title, "приоритет \(t.priority.title.lowercased())", total > 0 ? "\(done) из \(total)" : nil,
                             t.problems.isEmpty ? nil : "есть ошибки"].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAction { open = FilesTaskEditor(files: files, task: t) }
    }
}

extension FilesTaskEditor: Identifiable {
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}

@ViewBuilder
private func errorLabel(_ text: String, close: @escaping () -> Void) -> some View {
    HStack(alignment: .top, spacing: 6) {
        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        Text(text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        Button("Скрыть", systemImage: "xmark", action: close).labelStyle(.iconOnly).buttonStyle(.plain)
            .accessibilityLabel("Скрыть ошибку")
    }
    .padding(8)
    .background(.orange.opacity(0.12), in: .rect(cornerRadius: 8))
    .accessibilityElement(children: .combine)
}

/// The card of a folder task. Errors are shown here: the main window's alert is not seen over a sheet.
struct FilesTaskCard: View {
    @Bindable var editor: FilesTaskEditor
    let folder: FilesFolder
    @Environment(\.dismiss) private var dismiss
    @State private var newItem = ""
    @State private var newCriterion = ""
    @State private var newNote = ""
    @State private var lead = ""
    @State private var confirmTrash = false

    private var list: FilesListStore { editor.files.list(for: folder.path) }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TextField("Название", text: $editor.draft.title, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.title2.weight(.semibold))
                        .accessibilityLabel("Название задачи")
                    fields
                    if let e = editor.error { errorLabel(e) { editor.error = nil } }
                    if !editor.draft.problems.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(editor.draft.problems.map(FilesTaskWords.problem), id: \.self) { p in
                                Label(p, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Ошибки в файле задачи")
                    }
                    group("Описание") {
                        TextEditor(text: $lead)
                            .font(.body)
                            .frame(minHeight: 70)
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .background(.primary.opacity(0.04), in: .rect(cornerRadius: 8))
                            .accessibilityLabel("Описание")
                            .onChange(of: lead) { _, new in
                                if FilesTaskText.lead(editor.draft.body) != new.trimmingCharacters(in: .whitespacesAndNewlines) {
                                    editor.draft.body = FilesTaskText.setLead(editor.draft.body, new)
                                }
                            }
                    }
                    checklist("Что сделать", in: nil, placeholder: "Добавить пункт", text: $newItem)
                    checklist("Что должно получиться", in: .criteria, placeholder: "Добавить условие, по которому работа готова",
                              text: $newCriterion)
                    documents
                    depends
                    notes
                }
                .padding(20)
            }
            Divider()
            HStack {
                Button("Удалить…", systemImage: "trash", role: .destructive) { confirmTrash = true }
                    .buttonStyle(.glass)
                    .accessibilityLabel("Удалить задачу")
                Spacer()
                Button("Закрыть") { dismiss() }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("Сохранить") { Task { if await editor.save() { dismiss() } } }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!editor.changed || editor.saving)
            }
            .padding(14)
        }
        .frame(width: 620, height: 680)
        .onAppear { lead = FilesTaskText.lead(editor.draft.body) }
        .task { if !list.loaded { await list.reload().value } }
        .confirmationDialog("Удалить задачу «\(editor.base.title)»?", isPresented: $confirmTrash) {
            Button("Переместить в Корзину", role: .destructive) {
                Task { if await editor.trash() { dismiss() } }
            }
        } message: {
            Text("Файл задачи уйдёт в Корзину — его можно вернуть оттуда.")
        }
    }

    private var fields: some View {
        HStack(spacing: 12) {
            Picker("Состояние", selection: $editor.draft.status) {
                ForEach(TaskStatus.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
            }
            .fixedSize()
            Picker("Приоритет", selection: $editor.draft.priority) {
                ForEach(Priority.allCases) { Text($0.title).tag($0) }
            }
            .fixedSize()
            Picker("Сложность", selection: $editor.draft.size) {
                ForEach(FilesTaskWords.sizes, id: \.value) { Text($0.title).tag($0.value) }
            }
            .fixedSize()
            .help("Быстро, обычно или сложно — по этой оценке Claude выбирает, насколько сильную модель взять")
        }
    }

    private func group<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func checklist(_ title: String, in part: MD.Section?, placeholder: String, text: Binding<String>) -> some View {
        let items = MD.checklist(editor.draft.body, in: part)
        return group(items.isEmpty ? title : "\(title) · \(items.filter(\.done).count) из \(items.count)") {
            ForEach(items, id: \.n) { item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Button {
                        editor.draft.body = MD.toggleTask(editor.draft.body, item.n)
                    } label: {
                        Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(item.done ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.text)
                    .accessibilityValue(item.done ? "сделано" : "не сделано")
                    MD.inline(item.text).strikethrough(item.done, color: .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityHidden(true)
                    Button("Удалить пункт", systemImage: "xmark") { editor.draft.body = MD.removeTask(editor.draft.body, item.n) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("Удалить пункт «\(item.text)»")
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "plus.circle").foregroundStyle(.secondary)
                TextField(placeholder, text: text)
                    .textFieldStyle(.plain)
                    .accessibilityLabel(placeholder)
                    .onSubmit {
                        editor.draft.body = MD.appendTask(editor.draft.body, text.wrappedValue, in: part)
                        text.wrappedValue = ""
                    }
            }
        }
    }

    private var documents: some View {
        let chosen = editor.draft.files
        let items = list.listing.items.filter { !$0.inCloud }.map(\.rel).filter { !chosen.contains($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let scope = list.scope.filter { !chosen.contains($0) && TaskFiles.isWritable($0) }
        return group("Документы задачи") {
            if chosen.isEmpty {
                Text("Не выбраны — Claude сам найдёт нужные файлы в папке.").font(.callout).foregroundStyle(.secondary)
            }
            FlowLayout(spacing: 6) {
                ForEach(chosen, id: \.self) { f in
                    HStack(spacing: 5) {
                        Image(systemName: f.hasSuffix("/") ? "folder" : "doc")
                        Text(f).lineLimit(1)
                        Button("Убрать", systemImage: "xmark") { editor.draft.files.removeAll { $0 == f } }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel("Убрать документ \(f)")
                    }
                    .font(.callout)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .glassEffect(.regular, in: .capsule)
                }
                Menu {
                    if items.isEmpty { Text("Других файлов нет") }
                    ForEach(items.prefix(300), id: \.self) { rel in
                        Button(rel) { add(rel) }
                    }
                } label: { Label("Добавить документ", systemImage: "plus").font(.callout) }
                    .menuStyle(.button).buttonStyle(.glass).controlSize(.small).fixedSize()
                if !scope.isEmpty {
                    Button("Взять выбранные в «Файлах» (\(scope.count))") { scope.forEach(add) }
                        .buttonStyle(.glass).controlSize(.small)
                        .help(scope.joined(separator: "\n"))
                }
            }
        }
    }

    private func add(_ rel: String) {
        let isFolder = list.listing.items.first { $0.rel == rel }?.isFolder == true
        let path = isFolder && !rel.hasSuffix("/") ? rel + "/" : rel
        if TaskFiles.isWritable(path), !editor.draft.files.contains(path) { editor.draft.files.append(path) }
    }

    private var depends: some View {
        let all = editor.files.tasksFolder == folder.path ? editor.files.tasks.filter { $0.id != editor.draft.id } : []
        let deps = editor.draft.depends
        return group("Зависит от") {
            FlowLayout(spacing: 6) {
                ForEach(deps, id: \.self) { d in
                    let t = all.first { $0.fileName == d }
                    HStack(spacing: 5) {
                        Image(systemName: t?.status.icon ?? "questionmark.circle").foregroundStyle(t?.status.color ?? .secondary)
                        Text(t?.title ?? d).lineLimit(1)
                        Button("Убрать", systemImage: "xmark") { editor.draft.depends.removeAll { $0 == d } }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel("Убрать зависимость от «\(t?.title ?? d)»")
                    }
                    .font(.callout)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .glassEffect(.regular, in: .capsule)
                }
                Menu {
                    let candidates = all.filter { !deps.contains($0.fileName) }
                    if candidates.isEmpty { Text("Других задач нет") }
                    ForEach(candidates) { t in Button(t.title) { editor.draft.depends.append(t.fileName) } }
                } label: { Label("Сначала сделать…", systemImage: "plus").font(.callout) }
                    .menuStyle(.button).buttonStyle(.glass).controlSize(.small).fixedSize()
            }
        }
    }

    private var notes: some View {
        let list = MD.notes(editor.draft.body)
        return group("Заметки") {
            ForEach(Array(list.enumerated()), id: \.offset) { _, n in
                MD.inline(n).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Image(systemName: "plus.bubble").foregroundStyle(.secondary)
                TextField("Что сделано, что решили…", text: $newNote)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Новая заметка")
                    .onSubmit {
                        editor.draft.body = MD.appendNote(editor.draft.body, newNote)
                        newNote = ""
                    }
            }
        }
    }
}
