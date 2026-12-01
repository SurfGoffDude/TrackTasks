import SwiftUI
import TrackTasksCore

/// The side panel: «Главный» — one dialogue for the whole app. The old chats of the open place (a project or «Все проекты»)
/// are opened from «Старые чаты» to read and go on; another project closes them.
struct SidebarChat: View {
    @Environment(Store.self) private var store
    /// The project open in the window: «Главный» gets it as a hint.
    let project: ChiefChat.Hint?
    /// The old chat of this place: made only when its history is looked at.
    let legacy: @MainActor () -> ClaudeSession
    /// Quick actions: they go to «Главный».
    var actions: [QuickAction] = []
    @State private var reading: ClaudeSession?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if reading != nil {
                    Button { reading = nil } label: { Label("Главный", systemImage: "chevron.left") }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .accessibilityLabel("Вернуться к Главному")
                        .help("Вернуться к диалогу «Главного»")
                    Spacer()
                    Text("Старый чат").font(.caption).foregroundStyle(.secondary)
                } else {
                    Spacer()
                    oldChats
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            if let reading {
                ClaudePanel(session: reading, intro: "Старый чат этого места: его можно прочитать и продолжить.",
                            actions: [], tasks: { "" }, showsHistory: false)
            } else {
                ChiefPanel(chat: store.chiefChat(), project: project, actions: actions)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .onChange(of: project) { reading = nil }
    }

    private var oldChats: some View {
        Menu {
            let s = legacy()
            if s.history.isEmpty {
                Text("Старых чатов нет")
            } else {
                ForEach(s.history) { r in
                    Button(r.title.isEmpty ? "Без названия" : r.title) {
                        s.open(r)
                        reading = s
                    }
                }
            }
        } label: {
            Label("Старые чаты", systemImage: "clock.arrow.circlepath")
        }
        .menuStyle(.button)
        .buttonStyle(.glass)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Старые чаты")
        .help("Чаты, которые были здесь до «Главного»: открыть, прочитать и продолжить")
    }
}

struct ChiefPanel: View {
    @Environment(Store.self) private var store
    let chat: ChiefChat
    let project: ChiefChat.Hint?
    var actions: [QuickAction] = []

    var body: some View {
        VStack(spacing: 0) {
        ChiefStopBar()
        ClaudePanel(session: chat.session,
                    intro: "«Главный» ведёт поручения по всем проектам: заводит задачи, правит about.md и spectrack.md, ставит задачи в очередь, отвечает агентам и доводит до слияния.",
                    actions: actions, tasks: { "" }, showsHistory: false,
                    cards: AnyView(ChiefCardsView(chat: chat)),
                    emptyExtra: AnyView(ChiefEmptyView(projects: store.projects)))
        }
            .onAppear { chat.project = project }
            .onChange(of: project) { chat.project = project }
    }
}

/// Errands and what they ask of the person.
struct ChiefCardsView: View {
    @Environment(Store.self) private var store
    let chat: ChiefChat
    private var errands: ChiefErrandStore { .shared }
    @State private var stale: String?

    var body: some View {
        let cards = ChiefCards.cards(errands.errands.list)
        if !cards.isEmpty || stale != nil {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let stale {
                        Text(stale).font(.caption).foregroundStyle(.orange)
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                    ForEach(cards) { card($0) }
                }
                .padding(12)
            }
            .frame(maxHeight: 280)
            .fixedSize(horizontal: false, vertical: true)
            Divider().opacity(0.4)
        }
    }

    private func stateTitle(_ s: ChiefErrand.State) -> String {
        switch s {
        case .active: "в работе"
        case .waitingHuman: "ждёт тебя"
        case .done: "готово"
        case .failed: "не вышло"
        case .stopped: "остановлено"
        }
    }

    private func cost(_ c: ChiefCards.Card) -> String {
        (AgentCost(usd: c.cost, unknown: c.costUnknown).text() ?? "$0.00") + (c.limit.map { String(format: " из $%.2f", $0) } ?? "")
    }

    private func card(_ c: ChiefCards.Card) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(c.goal).font(.callout.weight(.medium)).lineLimit(3)
                Spacer(minLength: 4)
                Text(stateTitle(c.state)).font(.caption2)
                    .foregroundStyle(c.state == .waitingHuman ? .orange : .secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Поручение: \(c.goal), \(stateTitle(c.state))")
            if !c.step.isEmpty {
                Text("Шаг: \(c.step)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            ForEach(c.tasks, id: \.self) { path in
                let stage = c.state.isOpen ? store.jobs.errandStage(path) : nil
                HStack(spacing: 6) {
                    Button { open(path) } label: {
                        Label((path as NSString).lastPathComponent, systemImage: "doc.text")
                            .font(.caption).lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(.link)
                    .accessibilityLabel("Открыть задачу \((path as NSString).lastPathComponent)" + (stage.map { ", шаг: \($0.title)" } ?? ""))
                    if let stage {
                        Text(stage.title).font(.caption2).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
            }
            ForEach(c.asks) { ask($0) }
            HStack {
                Text("Расход: \(cost(c))").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if c.canStop {
                    ChiefLimitMenu(id: c.id, limit: c.limit)
                    Button("Остановить", role: .destructive) { errands.stop(c.id, store.jobs) }
                        .controlSize(.small)
                        .buttonStyle(.glass)
                        .accessibilityLabel("Остановить поручение: \(c.goal)")
                        .help("Остановить поручение и отменить его запуски; ветки и правки остаются")
                }
            }
        }
        .padding(10)
        .glassEffect(.regular, in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    /// Understandable without the conversation: the question itself and its buttons.
    private func ask(_ a: ChiefCards.Ask) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(a.text, systemImage: "questionmark.bubble")
                .font(.callout).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                ForEach(a.choices, id: \.self) { choice in
                    Button(choice.title) {
                        stale = chat.answer(a, choice, errands: errands)
                            ? nil : "Вопрос изменился или уже не актуален — посмотри карточку ещё раз"
                    }
                    .controlSize(.small)
                    .buttonStyle(.glass)
                    .disabled(chat.session.isRunning)
                    .accessibilityLabel("\(choice.title): \(a.text)")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Вопрос: \(a.text)")
    }

    private func open(_ path: String) {
        for p in store.projects {
            if let t = p.tasks.first(where: { $0.id == path }) { return store.reveal(t, in: p) }
        }
    }
}

/// The empty screen: what «Главный» can and which projects it may act in without asking.
struct ChiefEmptyView: View {
    let projects: [Project]

    var body: some View {
        let off = projects.filter { !ChiefTrustStore.shared.isTrusted($0.url) }.map(\.displayName).sorted()
        VStack(alignment: .leading, spacing: 6) {
            Text("Умеет: заводить и править задачи, ставить их в очередь, отвечать на вопросы агентов, просить ревью и сливать готовое. Пишет тебе, когда нужен ты.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(off.isEmpty
                 ? "Доверие есть у всех проектов: там слияние после ревью «ОК» и verify — без вопроса. Отключить — плашка «доверие Главному» в проекте."
                 : "Доверие отключено у: " + off.joined(separator: ", ") + ". Там слияние и прочее — только с твоего подтверждения; у остальных — без вопроса после ревью «ОК» и verify.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
