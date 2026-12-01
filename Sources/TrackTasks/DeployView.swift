import SwiftUI
import TrackTasksCore

/// «Деплой» of a project: targets of `deploy:`, confirmation, start, log, stop. The same path as «Главный» takes.
struct DeployControl: View {
    let project: URL
    @State private var shown = false

    var body: some View {
        let running = DeployRunner.shared.isRunning(project)
        Button { shown.toggle() } label: {
            Label(running ? "Идёт деплой" : "Деплой", systemImage: running ? "arrow.up.circle.fill" : "arrow.up.circle").labelStyle(.titleAndIcon)
        }
            .buttonStyle(.glass)
            .help("Деплой из основной папки (about.md → deploy)")
            .popover(isPresented: $shown, arrowEdge: .bottom) { DeployPanel(project: project) }
    }
}

struct DeployPanel: View {
    let project: URL
    @State private var observed: DeployRunner.Observed?
    @State private var error: String?

    var body: some View {
        Group {
            if let observed { content(observed) } else { ProgressView().controlSize(.small).padding(16).frame(width: 480) }
        }
        .task { await reload() }
    }

    private func reload() async {
        let p = project
        observed = await OwnThread.run { DeployRunner.observe(p) }
    }

    @ViewBuilder
    private func content(_ o: DeployRunner.Observed) -> some View {
        let runner = DeployRunner.shared, key = DeployRunner.key(project)
        VStack(alignment: .leading, spacing: 10) {
            Text("Деплой").font(.headline)
            if o.targets.isEmpty {
                Text("В about.md нет поля `deploy:`. Одна команда: `deploy: ./deploy.sh`, несколько: `deploy: {\"prod\": \"make deploy\", \"staging\": \"./deploy.sh staging\"}`.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(o.targets) { t in target(t, o, runner) }
            if let live = runner.live[key] {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("«\(live.target)»: \(live.phase)").font(.caption)
                    Spacer()
                    Button("Остановить") { runner.stop(project) }
                }
                log(Redactor().clean(live.log).text)
            } else if let n = runner.notes[key] {
                Text(n).font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Text("Запуск — из основной папки: без незакоммиченного, без идущего слияния и после зелёной verify для этого коммита.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 480)
    }

    @ViewBuilder
    private func target(_ t: DeployTarget, _ o: DeployRunner.Observed, _ runner: DeployRunner) -> some View {
        let status = runner.status(t, project: project, o), files = DeployRunner.files(o, t, project).keys.sorted()
        let last = runner.ledger.last(project, t.name)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(t.name).font(.subheadline.weight(.semibold))
                Text(status.text).font(.caption).foregroundStyle(status.isConfirmed ? Color.secondary : Color.orange)
                Spacer()
                if status.isConfirmed {
                    Button("Деплой") { start(t) }
                        .buttonStyle(.borderedProminent)
                        .disabled(runner.isRunning(project) || last?.outcome == .unknown)
                }
            }
            Text("$ \(t.command)").font(.caption.monospaced()).textSelection(.enabled)
            if !status.isConfirmed {
                let changed: [String] = if case .filesChanged(let f) = status { f } else { [] }
                if !files.isEmpty {
                    Text("Файлы команды: " + files.map { changed.contains($0) ? "\($0) (изменён)" : $0 }.joined(separator: ", "))
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                }
                Text("Отслеживаются только текст команды и названные в ней файлы. Что делают скрипты, которые они вызывают, не видно — проверь их сам.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Подтвердить") {
                    Task {
                        await runner.approve(t, project: project)
                        await reload()
                    }
                }
            }
            if let last {
                HStack {
                    Text("Последний: \(text(last.outcome)), \(last.started.formatted(date: .abbreviated, time: .shortened)), \(String(last.commit.prefix(8)))")
                        .font(.caption).foregroundStyle(last.outcome == .failed || last.outcome == .unknown ? Color.red : Color.secondary)
                    if last.outcome == .unknown {
                        Button("Выполнен") { resolve(last.id, true) }
                        Button("Не выполнен") { resolve(last.id, false) }
                    }
                }
                if !last.log.isEmpty, runner.live[DeployRunner.key(project)] == nil { log(last.log) }
            }
        }
    }

    private func text(_ o: DeployLedger.Record.Outcome) -> String {
        switch o {
        case .started: "идёт"
        case .succeeded: "выполнен"
        case .failed: "не удался"
        case .unknown: "исход неизвестен — приложение закрылось во время деплоя"
        }
    }

    private func log(_ text: String) -> some View {
        ScrollView {
            Text(text.isEmpty ? " " : WorktreeScripts.tail(text, limit: 4000))
                .font(.caption2.monospaced())
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .frame(height: 110)
        .padding(6)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    }

    private func start(_ t: DeployTarget) {
        error = nil
        Task { error = await DeployRunner.shared.start(t.name, project: project) }
    }

    private func resolve(_ id: UUID, _ happened: Bool) {
        do { try DeployRunner.shared.resolve(id, happened: happened) } catch { self.error = error.localizedDescription }
    }
}
