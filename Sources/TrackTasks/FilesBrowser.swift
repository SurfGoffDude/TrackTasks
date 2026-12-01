import SwiftUI
import QuickLookUI
import TrackTasksCore
import UniformTypeIdentifiers

/// List of the files of a project folder and a Quick Look preview of the chosen one.
struct FilesBrowser: View {
    let path: String
    @Environment(FilesStore.self) private var files

    init(path: String) {
        self.path = path
    }

    var body: some View {
        @Bindable var store = files.list(for: path)
        VStack(spacing: 0) {
            toolbar(store)
            if let notice = store.listing.notice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 6)
            }
            Divider()
            HSplitView {
                list(store).frame(minWidth: 280, idealWidth: 380)
                FilesPreviewPane(store: store, add: addToRequest).frame(minWidth: 260)
            }
        }
        .onAppear { store.start() }
        .onDisappear { store.stop() }
    }

    private func toolbar(_ store: FilesListStore) -> some View {
        @Bindable var store = store
        return HStack(spacing: 8) {
            Button { store.up() } label: { Image(systemName: "chevron.up") }
                .disabled(store.folder.isEmpty || store.isSearching)
                .help("На уровень выше")
                .accessibilityLabel("На уровень выше")
            Text(store.isSearching ? "Поиск по всем папкам" : store.folder.isEmpty ? (path as NSString).lastPathComponent : store.folder)
                .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            Spacer()
            Menu {
                Picker("Сортировка", selection: $store.sort) {
                    ForEach(FilesSort.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Toggle("По возрастанию", isOn: $store.ascending)
            } label: {
                Label("Сортировка: \(store.sort.title)", systemImage: "arrow.up.arrow.down")
            }
            .menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Сортировка: \(store.sort.title), \(store.ascending ? "по возрастанию" : "по убыванию")")
            TextField("Поиск по имени", text: $store.search)
                .textFieldStyle(.roundedBorder).frame(width: 180)
                .accessibilityLabel("Поиск по имени файла")
        }
        .padding(10)
    }

    @ViewBuilder private func list(_ store: FilesListStore) -> some View {
        @Bindable var store = store
        let items = store.visible
        if !store.loaded {
            ProgressView("Читаю папку…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
            ContentUnavailableView(store.isSearching ? "Ничего не найдено" : "Папка пуста", systemImage: store.isSearching ? "magnifyingglass" : "folder")
        } else {
            List(items, selection: $store.selection) { item in
                FilesItemRow(item: item, showPath: store.isSearching)
                    .tag(item.id)
                    .contextMenu { actions(item, store) }
                    .onTapGesture(count: 2) { store.open(item) }
                    .draggable(URL(fileURLWithPath: item.path))
            }
            .accessibilityLabel("Файлы")
        }
    }

    /// The file goes into the request of this folder's chat, which is shown.
    private func addToRequest(_ item: FilesItem) {
        files.session(for: path).addFiles([URL(fileURLWithPath: item.path)])
        files.section = .chat
    }

    @ViewBuilder private func actions(_ item: FilesItem, _ store: FilesListStore) -> some View {
        Button("Открыть") { store.open(item) }
        if !item.isFolder { Button("Добавить в запрос") { addToRequest(item) } }
        Button("Показать в Finder") { store.reveal(item) }
        Button("Скопировать путь") { store.copyPath(item) }
    }
}

private struct FilesItemRow: View {
    let item: FilesItem
    let showPath: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(for: type))
                .resizable().frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if item.inCloud {
                Image(systemName: "icloud.and.arrow.down").foregroundStyle(.secondary).help("Не скачан из iCloud")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
    }

    private var type: UTType {
        item.isFolder && !item.isPackage ? .folder : UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data
    }
    private var size: String? { item.isFolder ? nil : ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file) }
    private var detail: String {
        ([showPath && !item.parent.isEmpty ? item.parent : nil, item.kind, size, item.modified.formatted(date: .abbreviated, time: .shortened)]).compactMap { $0 }.joined(separator: " · ")
    }
    private var label: String {
        "\(item.name), \(detail)\(item.inCloud ? ", не скачан из iCloud" : "")"
    }
}

private struct FilesPreviewPane: View {
    let store: FilesListStore
    let add: (FilesItem) -> Void

    var body: some View {
        if let item = store.selectedItem {
            VStack(spacing: 0) {
                HStack {
                    Text(item.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Открыть") { store.open(item) }
                        .help("Открыть в программе по умолчанию")
                        .accessibilityLabel("Открыть \(item.name) в программе по умолчанию")
                    if !item.isFolder {
                        Button("Добавить в запрос") { add(item) }
                            .help("Указать файл Claude в чате")
                            .accessibilityLabel("Добавить \(item.name) в запрос")
                    }
                    Button("Показать в Finder") { store.reveal(item) }
                        .accessibilityLabel("Показать \(item.name) в Finder")
                    Button("Скопировать путь") { store.copyPath(item) }
                        .accessibilityLabel("Скопировать путь к \(item.name)")
                }
                .padding(10)
                Divider()
                if item.inCloud {
                    ContentUnavailableView("Файл не скачан из iCloud", systemImage: "icloud.and.arrow.down",
                                           description: Text("Просмотр не скачивает его сам. «Открыть» скачает и откроет файл."))
                } else if item.isFolder && !item.isPackage {
                    ContentUnavailableView(item.name, systemImage: "folder", description: Text("Дважды щёлкни, чтобы открыть папку."))
                } else {
                    QuickLookView(url: URL(fileURLWithPath: item.path)).id(item.path)
                }
            }
        } else {
            ContentUnavailableView("Выбери файл", systemImage: "doc.viewfinder", description: Text("Просмотр без запуска Word, Excel и Keynote."))
        }
    }
}

struct QuickLookView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? NSURL) as URL? != url { view.previewItem = url as NSURL }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}
