import Foundation

/// What to do with an errand now. Pure: facts of the files and the queue decide, not the model's words.
/// Review, fixes, conflicts and repeats of a branch are the autopilot's: while it works, nobody is woken.
public enum ChiefEngine {
    public enum File: Equatable, Sendable { case open, done, frozen, missing }

    /// The newest run of the task.
    public enum Work: Equatable, Sendable {
        case none
        /// Waits, runs, or something is being done with its branch.
        case working
        /// The autopilot will take the branch further.
        case autopilot
        /// Only the person can move it.
        case held(String)
        case question, permission, plan
        case failed(String)
        case cancelled
        /// The autopilot gave up.
        case parked(String)
        /// A finished branch nobody merges by itself.
        case unmerged
        /// The branch is gone and was never merged.
        case discarded
        /// Merged, or there was nothing to merge.
        case landed
    }

    public struct TaskFacts: Equatable, Sendable {
        public var file: File
        public var work: Work
        public init(_ file: File, _ work: Work) { self.file = file; self.work = work }
    }

    /// A dev server of the errand, as the app sees it.
    public enum ServerFacts: Equatable, Sendable {
        /// Runs, the port isn't known yet.
        case starting
        case up(String)
        /// Exited or didn't start: the reason.
        case down(String)
    }

    public struct Reason: Equatable, Sendable {
        public enum Kind: String, Sendable {
            case begin, notQueued, question, permission, plan, failed, notClosed, parked, actionMissing, actionFailed, allDone
            case outcomeUnknown, asked, limit, costUnknown, held, frozen, missing, cancelled, unmerged, discarded, unconfirmed, serverUp, serverDown
        }
        public var kind: Kind
        /// Task path or target.
        public var subject: String
        public var text: String
        public init(_ kind: Kind, _ subject: String, _ text: String) { self.kind = kind; self.subject = subject; self.text = text }
        public var key: String { kind.rawValue + "|" + subject }
    }

    public enum Step: Equatable, Sendable {
        case idle
        case wake(Reason)
        case askHuman(Reason)
        case finished
    }

    /// Wake-ups by one reason.
    public static let maxWakes = 3
    /// Of a led errand (`ChiefErrand.led`): once, then the person.
    public static let maxLedWakes = 1

    public static func wakeLimit(_ e: ChiefErrand) -> Int { e.isLed ? maxLedWakes : maxWakes }

    /// `tasks` by path; a task that isn't there counts as missing.
    public static func step(_ e: ChiefErrand, _ tasks: [String: TaskFacts], servers: [String: ServerFacts] = [:]) -> Step {
        guard e.state.isOpen else { return .idle }
        if let a = e.actions.first(where: { $0.outcome == .unknown }) {
            return .askHuman(Reason(.outcomeUnknown, a.target.title, "\(a.target.title): приложение закрылось во время выполнения, исход неизвестен"))
        }
        if let q = e.question { return .askHuman(Reason(.asked, "", q)) }

        var working = e.actions.contains { $0.outcome == .started }
        var wakes: [Reason] = [], asks: [Reason] = []
        for t in e.tasks {
            switch look(t, tasks[t.path] ?? TaskFacts(.missing, .none), led: e.isLed) {
            case .settled: break
            case .working: working = true
            case .wake(let r): wakes.append(r)
            case .ask(let r): asks.append(r)
            }
        }
        for w in e.servers ?? [] {
            switch servers[w.key] {
            case .up(let url)? where w.told != "up": wakes.append(Reason(.serverUp, w.key, "сервер \(w.name) поднялся: \(url)"))
            case .down(let why)? where w.told != "down": wakes.append(Reason(.serverDown, w.key, "сервер \(w.name) не работает: \(why)"))
            default: break
            }
        }
        // Push and deploy come after the merges.
        if !working, wakes.isEmpty, asks.isEmpty {
            for w in e.wants where !e.isDone(w) {
                let failed = e.actions.last { $0.target == w }?.outcome == .failed
                wakes.append(Reason(failed ? .actionFailed : .actionMissing, "\(w.kind.rawValue) \(w.project) \(w.name)",
                                    w.title + (failed ? ": не удалось" : ": ещё не выполнен")))
            }
            for kind in [ChiefErrand.Target.Kind.push, .deploy]
            where !e.wants.contains(where: { $0.kind == kind }) && e.mentions(kind) {
                wakes.append(Reason(.actionMissing, kind.rawValue, "человек просил \(kind == .push ? "push" : "деплой"), он не выполнен"))
            }
        }
        if !working, wakes.isEmpty, asks.isEmpty {
            if e.tasks.isEmpty, e.wants.isEmpty {
                if e.claimed { return .askHuman(Reason(.unconfirmed, "", "результат нечем подтвердить: в поручении нет задач, push и деплоя")) }
                wakes = [Reason(.begin, "", "поручение не начато")]
            } else if e.claimed || e.isLed && !e.tasks.isEmpty {
                // A led errand ends by the merges themselves.
                return .finished
            } else {
                // The errand may have a next stage.
                wakes = [Reason(.allDone, "", "задачи слиты, запрошенное выполнено")]
            }
        }
        if let limit = e.limit {
            if e.cost.usd >= limit { return .askHuman(Reason(.limit, "", "исчерпан лимит расхода поручения")) }
            if e.cost.unknown { return .askHuman(Reason(.costUnknown, "", "стоимость части запусков неизвестна, лимит не проверить")) }
        }
        let most = wakeLimit(e)
        if let r = wakes.first(where: { e.wakes[$0.key, default: 0] < most }) { return .wake(r) }
        if let r = wakes.first {
            return .askHuman(Reason(r.kind, r.subject, r.text + (most == 1 ? " — «Главный» уже разбужен об этом" : " — не получилось за \(most) попытки")))
        }
        if let r = asks.first { return .askHuman(r) }
        return .idle
    }

    private enum Look { case settled, working, wake(Reason), ask(Reason) }

    private static func look(_ t: ChiefErrand.Task, _ f: TaskFacts, led: Bool) -> Look {
        let name = (t.path as NSString).lastPathComponent
        func wake(_ k: Reason.Kind, _ s: String) -> Look { .wake(Reason(k, t.path, "\(name): \(s)")) }
        func ask(_ k: Reason.Kind, _ s: String) -> Look { .ask(Reason(k, t.path, "\(name): \(s)")) }
        if f.file == .missing { return ask(.missing, "файла задачи нет или он не читается") }
        if f.file == .frozen, f.work != .landed { return ask(.frozen, "задача заморожена") }
        func closed() -> Look { f.file == .done ? .settled : wake(.notClosed, Autopilot.notClosedReason) }
        switch f.work {
        case .working, .autopilot: return .working
        case .held(let why): return ask(.held, why)
        case .question: return wake(.question, "агент задал вопрос")
        case .permission: return wake(.permission, "агент просит разрешение")
        case .plan: return wake(.plan, "план ждёт согласования")
        case .failed(let why): return wake(.failed, why.isEmpty ? "не выполнена" : why)
        // A led errand: the autopilot's attempts are spent, the person decides.
        case .parked(let why): return led ? ask(.parked, "автопилот отложил: \(why)") : wake(.parked, "автопилот отложил: \(why)")
        case .cancelled: return ask(.cancelled, "запуск отменён")
        case .unmerged: return f.file == .done ? ask(.unmerged, "ветку сливает человек") : closed()
        case .discarded: return ask(.discarded, "ветка удалена без слияния")
        case .landed: return closed()
        case .none:
            if t.landed != nil { return closed() }
            if !t.jobs.isEmpty { return ask(.unconfirmed, "запуска больше нет в очереди, слияние не подтверждено") }
            return f.file == .done ? ask(.unconfirmed, "закрыта без запуска, подтвердить нечем") : wake(.notQueued, "не поставлена в очередь")
        }
    }
}
