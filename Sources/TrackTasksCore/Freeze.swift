import Foundation

/// What the interface does with `frozen: true` of a task: wording, who may be frozen, who is left out of queuing.
public enum Freeze {
    public static let badge = "Заморожена"
    public static let freezeTitle = "Заморозить"
    public static let thawTitle = "Разморозить"
    public static let queueHint = "Задача заморожена"

    /// Only an open task of the board: `done` has no action, drafts and archive don't run anyway.
    public static func canChange(_ t: TaskItem) -> Bool { t.folder == .active && t.status != .done }

    /// Those `on` really changes.
    public static func targets(_ tasks: [TaskItem], freezing on: Bool) -> [TaskItem] {
        tasks.filter { canChange($0) && $0.frozenMark != on }
    }

    /// For one task or a selection: «Разморозить» when everything that can be changed is frozen already.
    public static func title(for tasks: [TaskItem]) -> String {
        let open = tasks.filter(canChange)
        return !open.isEmpty && open.allSatisfy(\.frozenMark) ? thawTitle : freezeTitle
    }

    /// `running`: a run of the task is going on now.
    public static func hint(freezing on: Bool, running: Bool) -> String {
        guard on, running else { return on ? "Фоновые агенты не будут выполнять задачу, пока её не разморозят" : "Задача снова доступна очереди" }
        return "Идущий запуск доработает; остановить его можно кнопкой «Стоп»"
    }

    /// For «Все параллельно», «Волнами», «Строго по порядку» and the buttons of a milestone: frozen ones are neither counted nor taken.
    public static func queueable(_ tasks: [TaskItem]) -> [TaskItem] { tasks.filter { !$0.isFrozen } }

    /// «Сегодня»: open tasks of high priority that are worth starting.
    public static func recommended(_ tasks: [TaskItem]) -> [TaskItem] {
        tasks.filter { $0.status == .todo && $0.priority == .high && !$0.isFrozen }
    }
}
