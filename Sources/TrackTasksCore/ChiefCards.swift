import Foundation

/// What the panel of «Главный» shows of errands, and what the person may answer there.
public enum ChiefCards {
    public struct Card: Equatable, Identifiable, Sendable {
        public var id: UUID
        /// `criterion`, or the first message when it is empty.
        public var goal: String
        public var state: ChiefErrand.State
        /// The last entry of the journal.
        public var step: String
        /// Task files, absolute paths.
        public var tasks: [String]
        public var cost: Double
        /// Part of the cost isn't known: `cost` is only the lower bound.
        public var costUnknown = false
        public var limit: Double?
        public var asks: [Ask]
        public var canStop: Bool { state.isOpen }
    }

    /// Where a task of the errand is now. Not part of `Card`: questions grow stale by it (`isCurrent`).
    public enum Stage: String, Sendable {
        case working, review, fix, conflict, check, landed
        public var title: String {
            switch self {
            case .working: "в работе"
            case .review: "ревью"
            case .fix: "исправление"
            case .conflict: "конфликт"
            case .check: "проверка"
            case .landed: "слито"
            }
        }
    }

    /// A question to the person, with buttons. The answer is bound to exactly what was shown: `Equatable` over
    /// everything the person saw, so a changed question, a new message or a new event of the errand makes it stale.
    public struct Ask: Equatable, Hashable, Identifiable, Sendable {
        public enum Kind: Equatable, Hashable, Sendable {
            /// `ask_human`.
            case question(String)
            /// A push or deploy cut off by a restart: did it happen?
            case outcome(action: UUID, title: String)
        }
        public var errand: UUID
        public var kind: Kind
        public var seq: Int
        public var messages: Int
        public var id: String {
            switch kind {
            case .question(let q): "q-\(errand.uuidString)-\(messages)-\(seq)"
            case .outcome(let a, _): "o-\(a.uuidString)"
            }
        }
        public var text: String {
            switch kind {
            case .question(let q): q
            case .outcome(_, let t): "\(t): прервано перезапуском, исход неизвестен. Выполнилось?"
            }
        }
        public var choices: [Choice] {
            switch kind {
            case .question: [.yes, .no]
            case .outcome: [.happened, .notHappened]
            }
        }
    }

    public enum Choice: String, Sendable, CaseIterable {
        case yes, no, happened, notHappened
        public var title: String {
            switch self {
            case .yes: "Да"
            case .no: "Нет"
            case .happened: "Выполнилось"
            case .notHappened: "Не выполнилось"
            }
        }
    }

    /// Open errands, then the last `closed` finished ones; newest first.
    public static func cards(_ list: [ChiefErrand], closed: Int = 3) -> [Card] {
        let open = list.filter(\.state.isOpen).reversed()
        let ended = list.filter { !$0.state.isOpen }.suffix(closed).reversed()
        return (Array(open) + Array(ended)).map(card)
    }

    public static func card(_ e: ChiefErrand) -> Card {
        let goal = e.criterion.trimmingCharacters(in: .whitespacesAndNewlines)
        return Card(id: e.id, goal: goal.isEmpty ? e.messages.first?.text ?? "" : goal, state: e.state,
                    step: e.journal.last?.text ?? "", tasks: e.tasks.map(\.path), cost: e.cost.usd, costUnknown: e.cost.unknown,
                    limit: e.limit, asks: asks(e))
    }

    public static func asks(_ e: ChiefErrand) -> [Ask] {
        var out: [Ask] = []
        if e.state.isOpen, let q = e.question?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            out.append(Ask(errand: e.id, kind: .question(q), seq: e.seq, messages: e.messages.count))
        }
        for a in e.actions where a.outcome == .unknown {
            out.append(Ask(errand: e.id, kind: .outcome(action: a.id, title: a.target.title), seq: e.seq, messages: e.messages.count))
        }
        return out
    }

    /// The answer may be carried out only while the errands still ask exactly this.
    public static func isCurrent(_ shown: Ask, in list: [ChiefErrand]) -> Bool {
        guard let e = list.first(where: { $0.id == shown.errand }) else { return false }
        return asks(e).contains(shown)
    }

    /// What the answer to a question says to «Главный». The person's own words are only the choice.
    public static func prompt(_ a: Ask, _ c: Choice) -> String {
        "Ответ человека кнопкой на твой вопрос в поручении \(a.errand.uuidString): «\(a.text)» — \(c.title)."
    }
}
