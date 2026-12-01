import SwiftUI
import TrackTasksCore

/// Under an answer of the «Файлы» chat that wrote tasks: the tasks, «Открыть» and «В очередь».
/// Claude never starts them: the queue gets them only when the person presses.
struct FilesChatTasksCard: View {
    let paths: [String]
    let session: ClaudeSession
    @Environment(FilesStore.self) private var files
    @State private var items: [TaskItem] = []
    @State private var error: String?
    @State private var working = false

    private var folder: String { session.cwd.path }

    var body: some View {
        let open = items.filter { $0.status != .done && !queued($0) }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Задачи из ответа: \(paths.count)", systemImage: "checklist").font(.callout.weight(.medium))
                Spacer()
                if working { ProgressView().controlSize(.small) }
                if paths.count > 1 {
                    Button("Все в очередь") { enqueue(open.map(\.fileName)) }
                        .disabled(open.isEmpty || working)
                        .help("Поставить все задачи в очередь: зависимые пойдут после своих")
                        .accessibilityLabel("Поставить все задачи из ответа в очередь")
                }
            }
            ForEach(paths, id: \.self) { row($0) }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            Text("Сами задачи не запускаются: в очередь их ставишь ты.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.04), in: .rect(cornerRadius: 10))
        .task(id: files.tasks) { items = await files.chatTasks(paths, folder: folder) }
    }

    private func queued(_ t: TaskItem) -> Bool {
        files.queue.jobs.contains { $0.isActive && $0.taskPath == t.url.path }
    }

    @ViewBuilder private func row(_ path: String) -> some View {
        let name = (path as NSString).lastPathComponent
        if let t = items.first(where: { $0.fileName == name }) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(t.title).font(.callout).lineLimit(2)
                    Text(queued(t) ? "в очереди" : t.status.title.lowercased()).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button("Открыть") { files.showTask(name, folder: folder) }
                    .accessibilityLabel("Открыть задачу «\(t.title)»")
                Button("В очередь") { enqueue([name]) }
                    .disabled(t.status == .done || queued(t) || working)
                    .accessibilityLabel("Поставить задачу «\(t.title)» в очередь")
            }
            .controlSize(.small)
            .accessibilityElement(children: .contain)
        } else {
            Text("\(name) — файла задачи нет").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func enqueue(_ names: [String]) {
        guard !names.isEmpty else { return }
        working = true
        Task {
            error = await files.enqueueTasks(names, folder: folder)
            working = false
        }
    }
}
