import SwiftUI
import TrackTasksCore

struct QuickAction: Identifiable {
    var id: String { title }
    let title: String
    let icon: String
    let run: () -> Void
    /// Why the action is off now; nil: it works.
    var blocked: String? = nil
    /// The reason is solved in Settings: a link is shown next to it.
    var needsSettings = false
}

/// Why a quick action is off, with a link to Settings when that is where it is solved.
struct QuickActionReason: View {
    let text: String
    let settings: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if settings {
                SettingsLink { Text("Открыть настройки") }
                    .font(.caption).buttonStyle(.link)
                    .accessibilityLabel("Открыть настройки: среда для документов")
            }
        }
        .padding(.leading, 6)
        .accessibilityElement(children: .combine)
    }
}

struct ClaudePanel: View {
    let session: ClaudeSession
    let intro: String
    let actions: [QuickAction]
    /// Open tasks for `/tasks`, as Markdown.
    let tasks: () -> String
    /// The history menu and «Новый диалог»; «Файлы» has its own list of dialogues instead.
    var showsHistory = true
    /// Above the messages: «Главный» shows its errands here.
    var cards: AnyView? = nil
    /// Under the intro of an empty dialogue.
    var emptyExtra: AnyView? = nil
    @AppStorage(ClaudeModel.storageKey) private var model: ClaudeModel = .auto
    @AppStorage(ClaudeSession.askKey) private var askTask = true

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.4)
            if let cards { cards }
            messages
            // Another project: its own suggestions and focus.
            ChatComposer(session: session, actions: actions, tasks: tasks)
                .id(ObjectIdentifier(session))
        }
        // Never let any row force the panel wider than the inspector column.
        .frame(minWidth: 0, maxWidth: .infinity)
        .clipped()
    }

    private var subtitle: String {
        var parts = [session.title]
        if session.totalCost > 0 { parts.append(String(format: "$%.3f", session.totalCost)) }
        if let c = session.context { parts.append(ChatInput.context(c.tokens, window: c.window)) }
        return parts.joined(separator: " · ")
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles").foregroundStyle(.orange.gradient)
            VStack(alignment: .leading, spacing: 0) {
                Text(session.profile.title).font(.headline).lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(session.context == nil ? session.title : "\(subtitle)\nКонтекст: токены последнего ответа и доля окна модели")
            }
            .layoutPriority(-1)
            Spacer(minLength: 4)
            if session.isRunning {
                ProgressView().controlSize(.small)
            }
            Menu {
                Picker("Модель", selection: $model) {
                    ForEach(ClaudeModel.allCases) { m in
                        Text("\(m.title) — \(m.hint)").tag(m)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Text(model == .auto ? "Модель" : model.title)
                    .font(.caption.weight(.medium))
            }
            .menuStyle(.button)
            .buttonStyle(.glass)
            .controlSize(.small)
            .fixedSize()
            .help("Модель Claude: \(model.title) (применяется со следующего сообщения)")
            if session.profile.offersAuto { modeMenu }
            if session.isRunning {
                Button { session.stop() } label: { Image(systemName: "stop.fill") }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help("Остановить")
            }
            if showsHistory {
                historyMenu
                Button { session.reset() } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help("Новый диалог")
                    .disabled(session.messages.isEmpty)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder private var modeMenu: some View {
        if session.mode == .auto {
            modePicker.buttonStyle(.glassProminent).tint(.orange)
        } else {
            modePicker.buttonStyle(.glass)
        }
    }

    private var modePicker: some View {
        Menu {
            Picker("Режим прав", selection: Binding(get: { session.mode }, set: { session.setMode($0) })) {
                ForEach(ClaudeSession.Mode.allCases) { m in
                    Text("\(m.title) — \(m.hint)").tag(m)
                }
            }
            .pickerStyle(.inline)
        } label: {
            if session.mode == .auto {
                Label("Auto", systemImage: "bolt.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.caption.weight(.medium))
            } else {
                Image(systemName: "hand.raised")
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .controlSize(.small)
        .fixedSize()
        .help(session.mode == .auto
              ? "Auto: Claude сам решает, какие команды выполнить без вопроса. Он работает в основной папке проекта, не в worktree; запись только в tasks/, about.md и spectrack.md — правило промпта, а не запрет. Быстрые действия спрашивают всегда. Смена — со следующего сообщения"
              : "Спрашивать: команды только с твоего разрешения. Смена — со следующего сообщения этого диалога")
        .accessibilityLabel("Режим прав")
        .accessibilityValue(session.mode.title)
    }

    private static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM, HH:mm"
        return f
    }()

    private var historyMenu: some View {
        Menu {
            if session.history.isEmpty {
                Text("История пуста")
            }
            ForEach(session.history) { r in
                Button {
                    session.open(r)
                } label: {
                    if r.id == session.chatID {
                        Label(r.title, systemImage: "checkmark")
                    } else {
                        Text(r.title)
                    }
                    Text(Self.dateFormat.string(from: r.updated)
                         + (r.totalCost > 0 ? String(format: " · $%.3f", r.totalCost) : ""))
                }
                .disabled(session.isRunning)
            }
            Divider()
            if session.profile.usesTasks {
                Toggle("Спрашивать: задача или чат", isOn: $askTask)
            }
            if session.history.contains(where: { $0.id == session.chatID }) {
                if session.profile.usesTasks { Divider() }
                Button("Удалить текущий диалог", role: .destructive) {
                    session.deleteChat(session.chatID)
                }
                .disabled(session.isRunning)
            }
        } label: {
            Image(systemName: "clock.arrow.circlepath")
        }
        .menuIndicator(.hidden)
        .menuStyle(.button)
        .buttonStyle(.glass)
        .controlSize(.small)
        .fixedSize()
        .help("История диалогов (\(session.history.count))")
    }

    private var messages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if session.messages.isEmpty {
                        empty
                    }
                    let last = session.lastRequest?.id
                    ForEach(session.messages) { m in
                        // «Главный» has no branches: `ClaudeArgs.chief` only resumes.
                        let again = m.id == last && !session.profile.usesChannel
                        ChatMessageRow(message: m, session: session, onRepeat: again ? { session.repeatLast() } : nil,
                                       onEdit: again ? { session.editLast() } : nil)
                            .id(m.id)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .onChange(of: session.messages.count) {
                withAnimation(.snappy) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(intro)
                .font(.callout)
                .foregroundStyle(.secondary)
            if let emptyExtra { emptyExtra }
            GlassEffectContainer(spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(actions) { a in
                        Button(action: a.run) {
                            Label(a.title, systemImage: a.icon)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.glass)
                        .disabled(a.blocked != nil || session.isRunning)
                        .accessibilityHint(a.blocked ?? "")
                        if let why = a.blocked { QuickActionReason(text: why, settings: a.needsSettings) }
                    }
                }
            }
            Text(session.profile.emptyNote
                 + (session.profile != .code ? "" : session.mode == .auto
                    ? "Auto: остальные команды Claude может выполнить без вопроса, в основной папке проекта. Быстрые действия спрашивают."
                    : "Остальные команды — только с твоего разрешения."))
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 8)
    }
}
