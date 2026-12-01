import SwiftUI
import TrackTasksCore

/// The menu «Главный»: «Стоп всё» and the journal.
struct ChiefMenu: View {
    @Environment(Store.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if ChiefStopStore.shared.stopped {
            Button("Снять «Стоп всё»") { ChiefStopBar.lift(store) }
        } else {
            Button("Стоп всё") { store.chiefStopAll(servers: false) }
            Button("Стоп всё и серверы") { store.chiefStopAll(servers: true) }
        }
        Divider()
        Button("Журнал действий…") { openWindow(id: ChiefJournalView.windowID) }
    }
}

/// Above the chat of «Главный»: the stop and the journal.
struct ChiefStopBar: View {
    @Environment(Store.self) private var store
    @Environment(\.openWindow) private var openWindow

    static func lift(_ store: Store) {
        do { try store.chiefLiftStop() } catch {
            StorageIssues.shared.report("«Стоп всё» не снят: \(error.localizedDescription)")
        }
    }

    var body: some View {
        let stop = ChiefStopStore.shared
        HStack(spacing: 8) {
            if stop.stopped {
                Label(stopText(stop.state), systemImage: "stop.circle.fill")
                    .font(.caption).foregroundStyle(.orange).lineLimit(2)
                    .accessibilityAddTraits(.updatesFrequently)
                Spacer(minLength: 4)
                Button("Снять") { Self.lift(store) }
                    .controlSize(.small)
                    .buttonStyle(.glass)
                    .accessibilityLabel("Снять «Стоп всё»")
                    .help("Разрешить «Главному» действовать снова; остановленные поручения — кнопкой «Продолжить»")
            } else {
                Spacer(minLength: 4)
                Menu("Стоп всё") {
                    Button("Стоп всё и серверы") { store.chiefStopAll(servers: true) }
                } primaryAction: {
                    store.chiefStopAll(servers: false)
                }
                .menuStyle(.button)
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("Стоп всё")
                .help("Запретить «Главному» действия, остановить его ход, запуски и деплой; ветки и правки остаются. В меню — и серверы")
            }
            Button("Журнал") { openWindow(id: ChiefJournalView.windowID) }
                .controlSize(.small)
                .buttonStyle(.glass)
                .accessibilityLabel("Журнал действий «Главного»")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func stopText(_ s: ChiefStop) -> String {
        let at = s.at.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "раньше"
        return "«Стоп всё» с \(at)\(s.servers ? ", серверы тоже" : ""): «Главный» ничего не меняет"
    }
}

/// What «Главный» did: each action once, with its result.
struct ChiefJournalView: View {
    static let windowID = "chief-journal"
    @State private var rows: [ChiefJournal.Entry] = []

    var body: some View {
        Table(rows) {
            TableColumn("Время") { Text($0.at.formatted(date: .abbreviated, time: .standard)) }
                .width(min: 110, ideal: 140)
            TableColumn("Поручение") { Text($0.goal).lineLimit(2).help($0.goal) }
            TableColumn("Действие") { e in Text(e.tool + (e.action.isEmpty ? "" : ": " + e.action)).lineLimit(3).help(e.action) }
            TableColumn("Основание") { Text($0.basis).lineLimit(3).help($0.basis) }
            TableColumn("Результат") { Text($0.result ?? "начато, итог не записан").lineLimit(3).help($0.result ?? "") }
            TableColumn("Как откатить") { Text($0.undo).lineLimit(3).help($0.undo) }
        }
        .toolbar {
            Button("Обновить", systemImage: "arrow.clockwise") { load() }
        }
        .overlay {
            if rows.isEmpty { ContentUnavailableView("Журнал пуст", systemImage: "list.bullet.rectangle", description: Text("«Главный» ещё ничего не менял")) }
        }
        .task { load() }
    }

    private func load() {
        // One row per call: the line «after» over the line «before».
        var byID: [UUID: ChiefJournal.Entry] = [:], order: [UUID] = []
        for e in ChiefJournal.load(ChiefStopStore.journalURL) {
            if byID[e.id] == nil { order.append(e.id) }
            if e.phase == .after || byID[e.id] == nil {
                var shown = e
                if let first = byID[e.id] { shown.at = first.at }
                byID[e.id] = shown
            }
        }
        rows = order.reversed().compactMap { byID[$0] }
    }
}

/// The limit of an errand, set by the person.
struct ChiefLimitMenu: View {
    let id: UUID
    let limit: Double?

    var body: some View {
        Menu("Лимит") {
            Button("Без лимита") { set(nil) }
            ForEach([1.0, 5, 20, 50], id: \.self) { v in Button(String(format: "$%.0f", v)) { set(v) } }
        }
        .menuStyle(.button)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Лимит расхода поручения")
        .help("При исчерпании новые запуски поручения не стартуют, «Главный» спросит тебя; неизвестная стоимость показана как «≥»")
    }

    private func set(_ v: Double?) {
        do { try ChiefErrandStore.shared.setLimit(id, v) } catch {
            StorageIssues.shared.report("Лимит не записан: \(error.localizedDescription)")
        }
    }
}
