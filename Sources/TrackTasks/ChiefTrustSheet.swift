import SwiftUI
import TrackTasksCore

/// The trust of a project: the exact list of rights, turning it off, and on again or confirming a changed `verify` by the project's name typed by hand.
struct ChiefTrustSheet: View {
    @Environment(\.dismiss) private var dismiss
    let project: Project
    /// The check as it was when the window opened.
    let verify: String
    @State private var typed = ""
    @State private var error = ""

    var body: some View {
        let trusted = ChiefTrustStore.shared.isTrusted(project.url)
        let grant = ChiefTrustStore.shared.grant(project.url)
        let current = trusted && (verify.isEmpty || grant?.verify == verify)
        VStack(alignment: .leading, spacing: 14) {
            Label("Доверие «Главному»: \(project.displayName)", systemImage: "checkmark.shield")
                .font(.title2.weight(.semibold))
            ScrollView {
                Text("""
                **Без вопросов:**
                • слияние в main: ревью «ОК» и прошедшая проверка;
                • разрешение конфликтов в worktree задачи, ответы агентам, запуск подтверждённых серверов;
                • одобрение запроса агента — один раз, только в его worktree.

                **Автопилот сольёт все свои готовые ветки проекта**, а не только порученные «Главному». В main попадёт код, который никто из людей не читал.

                **Только по прямой просьбе в чате:** push и подтверждённая команда deploy.

                **Всегда через человека:** force-push, удаление данных, удаление веток и тегов на remote, неизвестные команды, секреты, оплата, изменение прав. Запросы агентов на push, деплой, публикацию, `sudo` и удаление вне worktree. Для чужого текста (source:, внешние логи), расписаний и пайплайнов — слияние, push и деплой; для чужого текста ещё и запросы агентов.

                Доверие не опасный режим: полного доступа и автоответов агентам оно не даёт. Список запретов — не песочница: что делает скрипт или `make` внутри, он не видит, а агент с Bash может изменить и файл доверия. Оно есть у всех проектов по умолчанию и действует, пока ты его не отключишь.
                """)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 380)
            if !trusted {
                Text("Доверие отключено: слияние и прочее — только с твоего подтверждения.\nПроверка: \(verify.isEmpty ? "не задана — сначала задай verify в about.md" : verify)")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let grant, !current {
                Text("Право на слияние снято: verify изменилась.\nБыло: \(grant.verify)\nСейчас: \(verify.isEmpty ? "не задана" : verify)")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Проверка: \(verify.isEmpty ? "не задана — сначала задай verify в about.md" : verify)")
                    .font(.callout).foregroundStyle(verify.isEmpty ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !current {
                TextField("Введи имя проекта: \(project.displayName)", text: $typed)
                    .textFieldStyle(.roundedBorder)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                if trusted {
                    Button("Отключить доверие", role: .destructive) {
                        ChiefTrustStore.shared.disable(project.url)
                        dismiss()
                    }
                }
                Spacer()
                Button(current ? "Закрыть" : "Отмена", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if !current {
                    Button(!trusted ? "Включить снова" : grant == nil ? "Подтвердить" : "Подтвердить заново") {
                        if let e = ChiefTrustStore.shared.enable(project, typed: typed, shown: verify) { error = e } else { dismiss() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(verify.isEmpty || typed.trimmingCharacters(in: .whitespacesAndNewlines)
                              != project.displayName.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        }
        .padding(22)
        .frame(width: 540)
    }
}

/// Project header: whether the project is trusted.
struct ChiefTrustPill: View {
    let project: Project
    @State private var asking = false

    var body: some View {
        let trusted = ChiefTrustStore.shared.isTrusted(project.url)
        let grant = ChiefTrustStore.shared.grant(project.url)
        let stale = trusted && !project.verify.isEmpty && grant?.verify != project.verify
        Button { asking = true } label: {
            Pill(text: !trusted ? "доверие отключено" : stale ? "доверие: verify изменилась" : "доверие Главному",
                 color: !trusted ? .secondary : stale ? .orange : .green,
                 icon: stale ? "exclamationmark.shield" : !trusted ? "shield.slash" : "checkmark.shield")
        }
        .buttonStyle(.plain)
        .help(!trusted ? "Доверие «Главному» отключено: включить снова" : "Что разрешено и как отключить")
        .sheet(isPresented: $asking) { ChiefTrustSheet(project: project, verify: project.verify) }
    }
}
