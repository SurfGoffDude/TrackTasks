import SwiftUI
import TrackTasksCore

private func tilde(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

private extension FilesMCP.State {
    var icon: String {
        switch self {
        case .off: "pause.circle"
        case .unchecked: "questionmark.circle"
        case .ok: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }
    var color: Color {
        switch self {
        case .off, .unchecked: .secondary
        case .ok: .green
        case .failed: .orange
        }
    }
}

private extension FilesMCP.Server {
    var foldersText: String {
        switch folders {
        case .all: "во всех папках"
        case .only(let f): "только: " + f.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        }
    }
}

/// «Подключения» of the «Файлы» mode in the settings: the person's MCP servers.
struct FilesMCPSettingsSection: View {
    let store: FilesMCPStore
    @State private var editing: FilesMCP.Draft?
    @State private var tools: UUID?
    @State private var importing = false
    @State private var deleting: FilesMCP.Server?
    @State private var error: String?

    var body: some View {
        Section {
            Text("Подключения дают Claude в чате папки доступ к другим программам и сервисам — почте, календарю, базам. Технически это серверы MCP. Ключи и токены хранятся в связке ключей и после сохранения не показываются.")
                .font(.caption).foregroundStyle(.secondary)
            if let p = store.problem {
                Label(p, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            ForEach(store.list.servers) { row($0) }
            HStack {
                Button("Добавить подключение…") { editing = FilesMCP.Draft() }
                Button("Взять из Claude Code…") { importing = true }
            }
            .disabled(store.problem != nil)
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Подключения")
        }
        .sheet(item: $editing) { d in FilesMCPForm(store: store, draft: d) }
        .sheet(item: Binding(get: { tools.map(ToolsID.init) }, set: { tools = $0?.id })) { FilesMCPTools(store: store, id: $0.id) }
        .sheet(isPresented: $importing) { FilesMCPImport(store: store) }
        .confirmationDialog("Удалить подключение «\(deleting?.name ?? "")»?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Удалить", role: .destructive) {
                if let s = deleting { Task { do { try await store.delete(s.id) } catch { self.error = error.localizedDescription } } }
                deleting = nil
            }
        } message: {
            Text("Ключи этого подключения удалятся из связки ключей, разрешения «всегда» — тоже.")
        }
    }

    private struct ToolsID: Identifiable { let id: UUID }

    private func row(_ s: FilesMCP.Server) -> some View {
        let state = store.state(of: s)
        return HStack(spacing: 8) {
            Image(systemName: state.icon).foregroundStyle(state.color).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(s.name)
                Text(state.text).font(.caption).foregroundStyle(state.color == .orange ? .orange : .secondary)
                    .lineLimit(2).textSelection(.enabled)
                Text(s.foldersText).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if store.checking.contains(s.id) { ProgressView().controlSize(.small) }
            Button("Проверить") { Task { await store.check(s.id) } }
                .disabled(!s.enabled || store.checking.contains(s.id))
            Menu {
                Button("Изменить…") { editing = FilesMCP.Draft(s) }
                Button("Инструменты и разрешения…") { tools = s.id }
                Divider()
                Button("Удалить…", role: .destructive) { deleting = s }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Действия с подключением \(s.name)")
            Toggle("Включено", isOn: Binding(get: { s.enabled }, set: { on in
                do { try store.setEnabled(s.id, on) } catch { self.error = error.localizedDescription }
            }))
            .labelsHidden().toggleStyle(.switch)
            .accessibilityLabel("Подключение \(s.name) включено")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(s.name): \(state.text), \(s.foldersText)")
    }
}

/// Adding or changing one connection.
private struct FilesMCPForm: View {
    let store: FilesMCPStore
    @State var draft: FilesMCP.Draft
    @Environment(FilesStore.self) private var files
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        let isNew = !store.list.servers.contains { $0.id == draft.id }
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "Новое подключение" : "Подключение «\(draft.name)»").font(.headline)
            Form {
                TextField("Название", text: $draft.name, prompt: Text("mail"))
                    .accessibilityHint("Латинские буквы, цифры, «_» и «-»")
                Picker("Вид", selection: $draft.isHTTP) {
                    Text("Программа на этом Mac").tag(false)
                    Text("Адрес в сети").tag(true)
                }
                if draft.isHTTP {
                    TextField("Адрес", text: $draft.url, prompt: Text("https://example.com/mcp"))
                } else {
                    TextField("Команда", text: $draft.command, prompt: Text("npx -y @example/mail-mcp"))
                        .font(.body.monospaced())
                        .accessibilityHint("Команда и её аргументы, как в Терминале")
                }
                Section(draft.isHTTP ? "Заголовки (ключи, токены)" : "Переменные (ключи, токены)") {
                    ForEach($draft.fields) { $f in field($f) }
                    Button("Добавить значение") { draft.fields.append(.init()) }
                }
                Section("Папки") {
                    Picker("Где работает", selection: Binding(get: { draft.folders.isEmpty }, set: { all in
                        draft.folders = all ? [] : Array(files.filtered.prefix(1).map(\.path))
                    })) {
                        Text("Во всех папках").tag(true)
                        Text("Только в выбранных").tag(false)
                    }
                    if !draft.folders.isEmpty {
                        ForEach(folderChoices, id: \.self) { p in
                            Toggle(tilde(p), isOn: Binding(get: { draft.folders.contains(p) }, set: { on in
                                if on { draft.folders.append(p) } else if draft.folders.count > 1 { draft.folders.removeAll { $0 == p } }
                            }))
                        }
                    }
                }
            }
            .formStyle(.grouped)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    saving = true
                    Task {
                        do { try await store.save(draft); dismiss() } catch { self.error = error.localizedDescription }
                        saving = false
                    }
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.glassProminent).disabled(saving)
            }
        }
        .padding(20).frame(width: 520, height: 560)
    }

    private var folderChoices: [String] {
        var all = files.filtered.map(\.path)
        for p in draft.folders where !all.contains(p) { all.append(p) }
        return all
    }

    private func field(_ f: Binding<FilesMCP.Draft.Field>) -> some View {
        HStack {
            TextField("Название", text: f.key, prompt: Text("TOKEN")).frame(width: 140)
                .accessibilityLabel("Название значения")
            if f.wrappedValue.secret {
                SecureField("Значение", text: f.value, prompt: Text(f.wrappedValue.saved ? "сохранено — введи новое, чтобы заменить" : "значение"))
                    .accessibilityLabel(f.wrappedValue.saved ? "Секрет \(f.wrappedValue.key) сохранён, введи новое значение, чтобы заменить" : "Секрет \(f.wrappedValue.key)")
            } else {
                TextField("Значение", text: f.value).accessibilityLabel("Значение \(f.wrappedValue.key)")
            }
            Toggle("Секрет", isOn: f.secret).toggleStyle(.checkbox)
                .disabled(f.wrappedValue.saved)
                .help("Секрет хранится в связке ключей и не показывается")
            Button { draft.fields.removeAll { $0.id == f.wrappedValue.id } } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).accessibilityLabel("Убрать значение \(f.wrappedValue.key)")
        }
        .labelsHidden()
    }
}

/// «Взять из Claude Code»: copies of the person's servers; the values move into the Keychain.
private struct FilesMCPImport: View {
    let store: FilesMCPStore
    @Environment(\.dismiss) private var dismiss
    @State private var found: [FilesMCP.Server]?
    @State private var picked: Set<UUID> = []
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Взять из Claude Code").font(.headline)
            Text("Копии серверов из ~/.claude.json. Они добавятся выключенными; ключи и токены уйдут в связку ключей. Файлы Claude Code не меняются.")
                .font(.caption).foregroundStyle(.secondary)
            if let found {
                if found.isEmpty {
                    Text("Подходящих серверов не найдено").foregroundStyle(.secondary)
                } else {
                    List(found) { s in
                        let taken = FilesMCP.nameProblem(s.name, among: store.list.servers) != nil
                        Toggle(isOn: Binding(get: { picked.contains(s.id) }, set: { if $0 { picked.insert(s.id) } else { picked.remove(s.id) } })) {
                            VStack(alignment: .leading) {
                                Text(s.name)
                                Text(taken ? "уже есть" : describe(s)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .disabled(taken)
                    }
                    .frame(minHeight: 180)
                }
            } else {
                ProgressView()
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Добавить") {
                    let chosen = (found ?? []).filter { picked.contains($0.id) }
                    Task {
                        do { _ = try await store.add(imported: chosen); dismiss() } catch { self.error = error.localizedDescription }
                    }
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.glassProminent).disabled(picked.isEmpty)
            }
        }
        .padding(20).frame(width: 460)
        .task { found = await Task.detached { FilesMCPStore.candidates() }.value }
    }

    private func describe(_ s: FilesMCP.Server) -> String {
        switch s.kind {
        case .stdio(let c, let a): FilesMCP.Draft.line([c] + a)
        case .http(let u): u
        }
    }
}

/// Tools of one connection: «только читает», the ones allowed «always» (can be taken back), trust.
private struct FilesMCPTools: View {
    let store: FilesMCPStore
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let s = store.list.servers.first(where: { $0.id == id }) {
                let state = store.state(of: s), always = store.list.always(of: s)
                let tools = store.checked[s.fingerprint] ?? []
                let names = tools.map(\.name) + always.filter { a in !tools.contains { $0.name == a } }
                Text("Подключение «\(s.name)»").font(.headline)
                Label(state.text, systemImage: state.icon).foregroundStyle(state.color).font(.callout)
                if names.isEmpty {
                    Text("Список инструментов появится после проверки.").font(.caption).foregroundStyle(.secondary)
                    Button("Проверить") { Task { await store.check(id) } }.disabled(!s.enabled || store.checking.contains(id))
                } else {
                    List(names, id: \.self) { n in
                        let ro = tools.first { $0.name == n }?.readOnly == true
                        HStack {
                            Text(n).font(.body.monospaced())
                            if ro { Text("только читает").font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            if always.contains(n) {
                                Text("разрешено всегда").font(.caption).foregroundStyle(.secondary)
                                Button("Отозвать") {
                                    do { try store.revoke(id, tool: n) } catch { self.error = error.localizedDescription }
                                }
                                .accessibilityLabel("Отозвать «всегда» для \(n)")
                            }
                        }
                        .accessibilityElement(children: .contain)
                    }
                    .frame(minHeight: 160)
                }
                Toggle("Доверять этому подключению", isOn: Binding(get: { s.trusted }, set: { on in
                    do { try store.setTrusted(id, on) } catch { self.error = error.localizedDescription }
                }))
                Text("С доверием «Всегда» предлагается для любого инструмента, а не только для читающих.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack { Spacer(); Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20).frame(width: 440)
    }
}

/// The connections of the folder over its chat: what is active and what doesn't work, before a request is sent.
struct FilesMCPLine: View {
    let store: FilesMCPStore
    let folder: String

    var body: some View {
        let active = store.active(for: folder)
        if !active.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(text(active)).lineLimit(2)
                Spacer(minLength: 4)
                SettingsLink { Text("Настроить") }.buttonStyle(.link)
                    .accessibilityLabel("Настроить подключения")
            }
            .font(.caption)
            .foregroundStyle(active.contains { if case .failed = $0.state { true } else { false } } ? .orange : .secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 4)
            .accessibilityElement(children: .combine)
            // Unchecked ones are checked on opening: a broken one is seen before the request.
            .task(id: folder) {
                for (s, st) in active where st == .unchecked { await store.check(s.id) }
            }
        }
    }

    private func text(_ a: [(server: FilesMCP.Server, state: FilesMCP.State)]) -> String {
        "Подключения: " + a.map { s, st in
            switch st {
            case .ok: s.name
            case .unchecked: "\(s.name) (проверяется)"
            default: "\(s.name) — \(st.text)"
            }
        }.joined(separator: ", ")
    }
}
