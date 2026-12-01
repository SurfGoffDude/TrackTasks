import SwiftUI
import TrackTasksCore

private func tilde(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

struct FilesSidebar: View {
    @Environment(FilesStore.self) private var files

    var body: some View {
        @Bindable var files = files
        let folders = files.filtered
        let inRoot = folders.filter { !$0.isExtra }
        let extras = folders.filter(\.isExtra)
        List(selection: $files.selected) {
            if let root = files.root {
                Section((root as NSString).lastPathComponent) {
                    if let problem = files.rootProblem {
                        Label(problem.text, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    ForEach(inRoot) { FilesRow(folder: $0).tag($0.path) }
                }
            }
            if !extras.isEmpty {
                Section(Store.extraCategory) {
                    ForEach(extras) { FilesRow(folder: $0).tag($0.path) }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Menu {
                    Button("Добавить папку…") { files.chooseFolders() }
                    Button(files.root == nil ? "Выбрать основную папку…" : "Сменить основную папку…") { files.chooseRoot() }
                    if let root = files.root {
                        Button("Убрать основную папку из списка") { files.root = nil }
                        Divider()
                        Text(tilde(root))
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .menuIndicator(.hidden)
                .buttonStyle(.glass)
                .fixedSize()
                .help("Добавить папку или сменить основную")
                .accessibilityLabel("Добавить папку или сменить основную")
                Spacer()
            }
            .padding(10)
        }
        .task { files.reload() }
    }
}

private struct FilesRow: View {
    @Environment(FilesStore.self) private var files
    let folder: FilesFolder

    var body: some View {
        HStack(spacing: 8) {
            Label(folder.name, systemImage: "folder").lineLimit(1)
            Spacer(minLength: 4)
            if let problem = folder.problem {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange)
                    .accessibilityLabel(problem.text)
            }
        }
        .help(folder.problem.map { "\(tilde(folder.path))\n\($0.text)" } ?? tilde(folder.path))
        .contextMenu {
            Button("Открыть в Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: folder.path, isDirectory: true)) }
                .disabled(folder.problem != nil)
            if folder.isExtra {
                Divider()
                Button("Убрать из списка") { files.remove(folder.path) }
            }
        }
    }
}

struct FilesDetail: View {
    @Environment(FilesStore.self) private var files

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Backdrop())
            .navigationTitle(files.selectedFolder?.name ?? "Файлы")
    }

    @ViewBuilder private var content: some View {
        if files.isEmpty {
            ContentUnavailableView {
                Label("Папки не выбраны", systemImage: "folder.badge.plus")
            } description: {
                Text("Подпапки основной папки станут проектами. Отдельные папки можно добавить поштучно.")
            } actions: {
                Button("Выбрать основную папку…") { files.chooseRoot() }.buttonStyle(.glassProminent)
                Button("Добавить отдельную папку…") { files.chooseFolders() }
            }
        } else if let folder = files.selectedFolder {
            if let problem = folder.problem {
                ContentUnavailableView {
                    Label("Папка недоступна", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("\(tilde(folder.path))\n\(problem.text)")
                } actions: {
                    Button("Проверить снова") { files.reload() }
                    if folder.isExtra { Button("Убрать из списка") { files.remove(folder.path) } }
                }
            } else {
                FilesWorkspace(folder: folder).id(folder.path)
            }
        } else if let problem = files.rootProblem, let root = files.root {
            ContentUnavailableView {
                Label("Основная папка недоступна", systemImage: "exclamationmark.triangle")
            } description: {
                Text("\(tilde(root))\n\(problem.text)")
            } actions: {
                Button("Проверить снова") { files.reload() }
                Button("Сменить основную папку…") { files.chooseRoot() }
            }
        } else {
            ContentUnavailableView("Выбери папку слева", systemImage: "folder")
        }
    }
}

struct FilesSettingsSection: View {
    @Environment(FilesStore.self) private var files

    @ViewBuilder var body: some View {
        Section("Папки режима «Файлы»") {
            HStack {
                Text(files.root.map(tilde) ?? "Основная папка не выбрана")
                    .foregroundStyle(files.root == nil ? .secondary : .primary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                if files.root != nil { removeButton { files.root = nil } }
                Button("Выбрать…") { files.chooseRoot() }
            }
            ForEach(files.extras, id: \.self) { path in
                HStack {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    Text(tilde(path)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    removeButton { files.remove(path) }
                }
            }
            Button("Добавить отдельную папку…") { files.chooseFolders() }
        }
        OfficeSettingsSection(store: files.office ?? .shared)
        FilesMCPSettingsSection(store: files.mcp ?? .shared)
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "minus.circle") }
            .buttonStyle(.borderless)
            .help("Убрать из списка (папка не удаляется)")
            .accessibilityLabel("Убрать из списка")
    }
}
