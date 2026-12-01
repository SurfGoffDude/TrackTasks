import SwiftUI
import TrackTasksCore

/// Texts of the export buttons: the label, the tooltip and what VoiceOver says.
enum SessionExportAction {
    case all, force(SessionExportScope), open(SessionExportScope), cancel

    var title: String {
        switch self {
        case .all: "Выгрузить все"
        case .force: "Сохранить принудительно"
        case .open: "Открыть сессии"
        case .cancel: "Отмена"
        }
    }

    var help: String {
        switch self {
        case .all: "Записать новые и изменившиеся сессии проекта в sessions/. Сначала покажет число и объём"
        case .force(.project): "Сейчас же заново записать все сессии проекта, включая идущие и неизменившиеся"
        case .force(.task): "Сейчас же заново записать сессии этой задачи"
        case .force(.session): "Сейчас же заново записать эту сессию. Идущая пишется тем, что уже есть на диске"
        case .open: "Показать папку с дампами в Finder; неактивна, пока дампов нет"
        case .cancel: "Остановить выгрузку: уже записанное остаётся"
        }
    }

    var voiceOver: String {
        switch self {
        case .all: "Выгрузить все сессии проекта"
        case .force(.project): "Сохранить принудительно все сессии проекта"
        case .force(.task): "Сохранить принудительно сессии задачи"
        case .force(.session): "Сохранить принудительно эту сессию"
        case .open(.task): "Открыть в Finder сессии задачи"
        case .open: "Открыть в Finder сессии проекта"
        case .cancel: "Отменить выгрузку сессий"
        }
    }
}

/// «Сохранить принудительно» for a project, a task or a session.
struct ForceSaveButton: View {
    let project: Project
    let scope: SessionExportScope
    var iconOnly = false
    private var exporter: SessionExporter { .shared }

    var body: some View {
        let action = SessionExportAction.force(scope)
        Button {
            exporter.submit(.init(project: project.url, name: project.displayName, scope: scope, force: true))
        } label: {
            if iconOnly { Image(systemName: "square.and.arrow.down.on.square") } else { Label(action.title, systemImage: "square.and.arrow.down.on.square") }
        }
        .buttonStyle(.glass)
        .help(action.help)
        .accessibilityLabel(action.voiceOver)
    }
}

/// «Открыть сессии»: the folder in Finder; off while there are no dumps.
struct OpenSessionsButton: View {
    let project: Project
    var task: TaskItem?
    @State private var available = false
    private var exporter: SessionExporter { .shared }

    var body: some View {
        let action = SessionExportAction.open(task == nil ? .project : .task(task!.fileName))
        Button {
            NSWorkspace.shared.open(SessionDump.folderURL(project: project.url, task: task?.fileName))
        } label: {
            Label(action.title, systemImage: "folder")
        }
        .buttonStyle(.glass)
        .disabled(!available)
        .help(action.help)
        .accessibilityLabel(action.voiceOver)
        .task(id: exporter.revision) {
            let url = project.url, name = task?.fileName
            available = await Task.detached(priority: .utility) { SessionDump.hasDumps(project: url, task: name) }.value
        }
    }
}

/// The result or the error of the last export of this scope, right where the button is.
struct SessionExportMessage: View {
    let project: Project
    let scope: SessionExportScope

    var body: some View {
        let exporter = SessionExporter.shared
        if let a = exporter.active[project.id], scope == .project || a.request.scope == scope {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(a.total > 0 ? "Выгрузка: \(a.done) из \(a.total)" : "Выгрузка…").monospacedDigit()
            }
            .font(.caption).foregroundStyle(.secondary)
        } else if exporter.queued[project.id]?.contains(where: { $0.scope == scope }) == true {
            Text("Ждёт окончания выгрузки проекта").font(.caption).foregroundStyle(.secondary)
        } else if let r = exporter.report(project.url, scope), !r.text.isEmpty {
            Text(r.text).font(.caption).foregroundStyle(r.isError ? .red : .secondary)
                .textSelection(.enabled).lineLimit(4)
        }
    }
}

/// On the project screen: all the export buttons, progress, result.
struct SessionExportCard: View {
    let project: Project
    private var exporter: SessionExporter { .shared }

    var body: some View {
        let busy = exporter.isBusy(project.url)
        VStack(alignment: .leading, spacing: 10) {
            Label("Сессии Claude", systemImage: "text.bubble").font(.headline)
            Text("Копии разговоров в sessions/ проекта (в git не попадают): очищенный markdown и точный jsonl.")
                .font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button {
                    Task { await exporter.askAll(project.url, name: project.displayName) }
                } label: {
                    Label(SessionExportAction.all.title, systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.glass)
                .disabled(busy)
                .help(SessionExportAction.all.help)
                .accessibilityLabel(SessionExportAction.all.voiceOver)
                ForceSaveButton(project: project, scope: .project)
                OpenSessionsButton(project: project)
                if busy {
                    Button(SessionExportAction.cancel.title) { exporter.cancel(project.url) }
                        .buttonStyle(.glass)
                        .help(SessionExportAction.cancel.help)
                        .accessibilityLabel(SessionExportAction.cancel.voiceOver)
                }
                Spacer()
            }
            SessionExportMessage(project: project, scope: .project)
            autoExport
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }
}

extension SessionExportCard {
    @ViewBuilder var autoExport: some View {
        let auto = SessionAutoExport.shared
        Divider()
        Toggle("Автовыгрузка сессий", isOn: Binding(
            get: { auto.isEnabled(project.id) },
            set: { $0 ? auto.enable(project.url, name: project.displayName) : auto.disable(project.id) }))
            .help("Сама выгружает новые и изменившиеся сессии по событиям: конец задачи очереди, конец хода чата, изменение файлов в ~/.claude/projects, запуск приложения. Дампы не удаляются при выключении")
            .accessibilityLabel("Автовыгрузка сессий проекта")
        if auto.isEnabled(project.id) {
            if let r = auto.last[project.id] {
                HStack(spacing: 8) {
                    Text("Последняя автовыгрузка \(r.finished.formatted(date: .omitted, time: .shortened)): \(r.text)")
                        .font(.caption).foregroundStyle(r.isError ? .red : .secondary)
                        .textSelection(.enabled).lineLimit(4)
                    if r.isError {
                        Button("Повторить") { auto.retry(project.id) }
                            .controlSize(.small)
                            .accessibilityLabel("Повторить автовыгрузку сессий")
                    }
                }
            } else {
                Text("Ждёт первого события").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// In the task editor: the sessions of this task.
struct TaskSessionsRow: View {
    let task: TaskItem
    let project: Project

    var body: some View {
        HStack(spacing: 8) {
            Label("Сессии", systemImage: "text.bubble").foregroundStyle(.secondary)
            ForceSaveButton(project: project, scope: .task(task.fileName)).controlSize(.small)
            OpenSessionsButton(project: project, task: task).controlSize(.small)
            SessionExportMessage(project: project, scope: .task(task.fileName))
            Spacer()
        }
    }
}

extension View {
    /// The question before an export: numbers and consent. Once, at the top of the window.
    func sessionExportDialog() -> some View {
        modifier(SessionExportDialog())
    }
}

private struct SessionExportDialog: ViewModifier {
    func body(content: Content) -> some View {
        @Bindable var exporter = SessionExporter.shared
        content.alert("Выгрузить сессии?", isPresented: Binding(get: { exporter.confirm != nil },
                                                                set: { if !$0 { exporter.confirm = nil } }),
                      presenting: exporter.confirm) { c in
            Button(c.needsConsent ? "Согласен, выгрузить" : "Выгрузить") { exporter.accept(c) }
            Button("Отмена", role: .cancel) {}
        } message: { Text($0.message) }
    }
}
