import SwiftUI
import TrackTasksCore

/// The selected folder: the chat in the middle, its files in their own section. A new section is a case of `FilesSection`
/// and a branch of `section(_:)`.
struct FilesWorkspace: View {
    let folder: FilesFolder
    @Environment(FilesStore.self) private var files

    var body: some View {
        @Bindable var files = files
        VStack(spacing: 0) {
            Picker("Раздел папки", selection: $files.section) {
                ForEach(FilesSection.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Раздел папки")
            .padding(.vertical, 8)
            Divider().opacity(0.4)
            section(files.section)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func section(_ s: FilesSection) -> some View {
        switch s {
        case .chat: FilesChatSection(folder: folder)
        case .tasks: FilesTasksSection(folder: folder)
        case .files: FilesBrowser(path: folder.path)
        }
    }
}

private struct FilesChatSection: View {
    let folder: FilesFolder
    @Environment(FilesStore.self) private var files
    @State private var askPresentation = false

    var body: some View {
        let session = files.session(for: folder.path)
        let intro = "Спроси Claude про файлы папки «\(folder.name)»: найти, сравнить, свести в таблицу. Новое он положит в «Результаты/»."
        HStack(spacing: 0) {
            FilesDialogList(path: folder.path, current: session)
                .frame(width: 220)
            Divider()
            VStack(spacing: 0) {
                if let why = session.folderBusy {
                    Label(why, systemImage: "hourglass")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .accessibilityElement(children: .combine)
                }
                if let mcp = files.mcp { FilesMCPLine(store: mcp, folder: folder.path) }
                ClaudePanel(session: session, intro: intro,
                            actions: files.quickActions(folder: folder.path) { askPresentation = true },
                            tasks: { ChatTasks.markdown([(nil, files.tasksFolder == folder.path ? files.tasks : [])]) },
                            showsHistory: false)
                    // Depends on the dialogue only: switching sections doesn't rebuild the panel's state.
                    .id(ObjectIdentifier(session))
            }
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .task { files.office?.refresh() }
        .sheet(isPresented: $askPresentation) { PresentationForm(folder: folder.path) }
    }
}

/// Dialogues of the folder: titled by the first request, newest first.
private struct FilesDialogList: View {
    let path: String
    let current: ClaudeSession
    @Environment(FilesStore.self) private var files
    @State private var deleting: ChatRecord?

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM, HH:mm"
        return f
    }()

    var body: some View {
        let list = files.dialogs(for: path), running = files.runningDialog(path)
        VStack(spacing: 0) {
            Button { files.newDialog(path) } label: {
                Label("Новый диалог", systemImage: "square.and.pencil").frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.glass)
            .padding(8)
            .accessibilityLabel("Новый диалог")
            List {
                if !list.contains(where: { $0.id == current.chatID }) {
                    row(title: current.messages.isEmpty ? "Новый диалог" : current.chatTitle, date: nil,
                        running: running == current.chatID, selected: true)
                }
                ForEach(list) { r in
                    row(title: r.title, date: r.updated, running: running == r.id, selected: r.id == current.chatID)
                        .contentShape(Rectangle())
                        .onTapGesture { files.openDialog(path, r.id) }
                        .accessibilityAddTraits(.isButton)
                        .contextMenu {
                            Button("Удалить…", role: .destructive) { deleting = r }
                                .disabled(running == r.id)
                        }
                }
            }
            .listStyle(.sidebar)
            .accessibilityLabel("Диалоги папки")
        }
        .confirmationDialog("Удалить диалог «\(deleting?.title ?? "")»?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Удалить диалог", role: .destructive) {
                if let r = deleting { files.deleteDialog(path, r.id) }
                deleting = nil
            }
        } message: {
            Text("Переписка пропадёт. Файлы папки и копии для возврата не удаляются.")
        }
    }

    private func row(title: String, date: Date?, running: Bool, selected: Bool) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1).fontWeight(selected ? .semibold : .regular)
                if let date { Text(Self.dateFormat.string(from: date)).font(.caption2).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 2)
            if running { ProgressView().controlSize(.mini) }
        }
        .padding(.vertical, 2)
        .listRowBackground(selected ? Color.accentColor.opacity(0.15) : Color.clear)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue([date.map { Self.dateFormat.string(from: $0) }, running ? "отвечает" : nil, selected ? "открыт" : nil]
            .compactMap { $0 }.joined(separator: ", "))
    }
}
