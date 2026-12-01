import Foundation
import Testing
@testable import TrackTasksCore

@Suite("Карточки «Главного»")
struct ChiefCardsTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func errand(_ question: String? = nil) -> ChiefErrand {
        var e = ChiefErrand(message: .init(id: "m1", text: "Сделай вход", typed: true), projects: ["/p/a"],
                            criterion: "вход работает", limit: 5, session: nil, now: now)
        e.question = question
        return e
    }

    @Test func cardShowsGoalStepTasksAndCost() {
        var e = errand()
        e.track(.init(path: "/p/a/tasks/x.md", folders: ["/p/a"]), job: nil)
        e.ownCost.add(0.5)
        e.note("queue_add: выполнено", now)
        let c = ChiefCards.card(e)
        #expect(c.goal == "вход работает" && c.step == "queue_add: выполнено" && c.tasks == ["/p/a/tasks/x.md"])
        #expect(c.cost == 0.5 && c.limit == 5 && c.canStop)
        e.state = .stopped
        #expect(!ChiefCards.card(e).canStop && ChiefCards.card(e).asks.isEmpty)
    }

    @Test func openFirstThenRecentClosed() {
        var done = errand(); done.state = .done
        let open = errand()
        let cards = ChiefCards.cards([open, done, errand()], closed: 1)
        #expect(cards.count == 3 && cards.last?.id == done.id && cards.first?.state == .active)
    }

    @Test func staleQuestionIsNotAnswered() {
        var e = errand("Слить в main?")
        let shown = ChiefCards.asks(e)[0]
        #expect(shown.choices == [.yes, .no] && ChiefCards.isCurrent(shown, in: [e]))
        // Another question in the same place: the old button must not answer it.
        e.question = "Удалить ветку на remote?"
        #expect(!ChiefCards.isCurrent(shown, in: [e]))
        // The same words, but the person has said something since.
        e.question = "Слить в main?"
        e.messages.append(.init(id: "m2", text: "подожди", typed: true))
        #expect(!ChiefCards.isCurrent(shown, in: [e]))
        // The same words after a new event of the errand.
        var f = errand("Слить в main?"), g = f
        let s2 = ChiefCards.asks(f)[0]
        f.seq += 1
        #expect(!ChiefCards.isCurrent(s2, in: [f]) && ChiefCards.isCurrent(s2, in: [g]))
        g.state = .stopped
        #expect(!ChiefCards.isCurrent(s2, in: [g]) && !ChiefCards.isCurrent(s2, in: []))
    }

    @Test func outcomeIsBoundToItsAction() {
        var e = errand()
        let push = ChiefErrand.Target(.push, project: "/p/a")
        e.actions = [.init(target: push, outcome: .unknown, seq: 1, at: now)]
        let shown = ChiefCards.asks(e)[0]
        #expect(shown.choices == [.happened, .notHappened] && shown.text.contains("push"))
        // The person settled it elsewhere, and another push is now in question: the old card is stale.
        e.actions[0].outcome = .succeeded
        e.actions.append(.init(target: push, outcome: .unknown, seq: 2, at: now))
        #expect(!ChiefCards.isCurrent(shown, in: [e]))
        #expect(ChiefCards.isCurrent(ChiefCards.asks(e)[0], in: [e]))
    }

    @Test func answerQuotesTheQuestion() {
        let a = ChiefCards.asks(errand("Слить?"))[0]
        #expect(ChiefCards.prompt(a, .no).contains("«Слить?» — Нет"))
    }
}
