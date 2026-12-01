import Foundation
import Testing
@testable import TrackTasksCore

@Suite("ReviewWishes")
struct ReviewWishesTests {
    let review = """
    ВЕРДИКТ: ОК

    Тесты я не запускал. Замечания:

    1. **Желательно** — `consumer.go`, `handleOrderStatusChanged`.
       - Отметка лежит только в памяти, `sync.Map` растёт.
       - Возможны дубли после рестарта.

    2. **Критично** — `order.go`: падает на nil.

    3. *желательно*: `order_service.go` — нет outbox и ретраев.

    Критерии готовности:
    - Оба критерия отмечены.

    Критичных замечаний нет.
    """

    @Test func onlyWishesWithTheirSubLines() {
        let items = ReviewWishes.items(in: review)
        #expect(items == [
            "`consumer.go`, `handleOrderStatusChanged`.\n   - Отметка лежит только в памяти, `sync.Map` растёт.\n   - Возможны дубли после рестарта.",
            "`order_service.go` — нет outbox и ретраев.",
        ])
    }

    @Test func dashItemsAndNoWishes() {
        #expect(ReviewWishes.items(in: "ВЕРДИКТ: ОК\n- желательно: a.swift:3 — нет теста\n- критично: b.swift:1") == ["a.swift:3 — нет теста"])
        #expect(ReviewWishes.items(in: "ВЕРДИКТ: ОК\nЗамечаний нет.").isEmpty)
        #expect(ReviewWishes.items(in: "").isEmpty)
    }

    @Test func boldLineIsNotABullet() {
        #expect(ReviewWishes.items(in: "**Желательно** — вынести в функцию").isEmpty)
    }

    @Test func bodyIsAChecklist() {
        let b = ReviewWishes.body(["a\n   - b", "c"], task: "Задача", file: "x.md")
        #expect(b.contains("«Задача» (tasks/x.md)"))
        #expect(b.hasSuffix("- [ ] a\n     - b\n- [ ] c"))
        #expect(ReviewWishes.title(String(repeating: "я", count: 100)).count == "Пожелания ревью: ".count + 70)
    }
}
