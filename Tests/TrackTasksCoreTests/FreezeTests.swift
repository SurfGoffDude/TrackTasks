import Foundation
import Testing
@testable import TrackTasksCore

@Suite("Freeze")
struct FreezeTests {
    static func item(_ name: String, _ status: TaskStatus = .todo, _ priority: Priority = .high, frozen: Bool = false,
                     folder: TaskFolder = .active, depends: [String] = []) -> TaskItem {
        let dir = folder == .active ? "/p/tasks" : "/p/tasks/\(folder.rawValue)"
        var t = TaskItem(url: URL(fileURLWithPath: "\(dir)/\(name).md"), title: name, status: status, priority: priority,
                         created: "2026-11-25", completed: "", body: "")
        t.frozenMark = frozen
        t.depends = depends
        return t
    }

    @Test func massQueueingSkipsFrozen() {
        let all = [Self.item("a"), Self.item("b", frozen: true), Self.item("c", .done, frozen: true), Self.item("d", frozen: true)]
        #expect(Freeze.queueable(all).map(\.title) == ["a", "c"])
        #expect(Freeze.queueable([Self.item("b", frozen: true)]).isEmpty)
    }

    @Test func todayDoesNotRecommendFrozen() {
        let all = [Self.item("a"), Self.item("b", frozen: true), Self.item("c", .doing), Self.item("d", .todo, .low),
                   Self.item("e", .done, frozen: true)]
        #expect(Freeze.recommended(all).map(\.title) == ["a"])
    }

    @Test func whoCanBeChanged() {
        let open = Self.item("a"), frozen = Self.item("b", .doing, frozen: true), done = Self.item("c", .done)
        let parked = Self.item("d", folder: .drafts)
        #expect(Freeze.canChange(open) && Freeze.canChange(frozen))
        #expect(!Freeze.canChange(done) && !Freeze.canChange(parked))
        #expect(Freeze.targets([open, frozen, done, parked], freezing: true).map(\.title) == ["a"])
        #expect(Freeze.targets([open, frozen, done, parked], freezing: false).map(\.title) == ["b"])
    }

    @Test func wording() {
        let open = Self.item("a"), frozen = Self.item("b", frozen: true), done = Self.item("c", .done, frozen: true)
        #expect(Freeze.title(for: [open]) == "Заморозить")
        #expect(Freeze.title(for: [frozen]) == "Разморозить")
        #expect(Freeze.title(for: [frozen, done]) == "Разморозить")
        #expect(Freeze.title(for: [frozen, open]) == "Заморозить")
        #expect(Freeze.badge == "Заморожена" && Freeze.queueHint == "Задача заморожена")
        let running = Freeze.hint(freezing: true, running: true)
        #expect(running.contains("доработает") && running.contains("«Стоп»"))
        #expect(!Freeze.hint(freezing: true, running: false).contains("«Стоп»"))
        #expect(!Freeze.hint(freezing: false, running: true).contains("«Стоп»"))
    }

    @Test func graphTellsFrozenFromItsDependents() {
        typealias T = TaskGraph.Task
        let g = TaskGraph.build([T(name: "a", status: .todo, priority: .high, depends: [], frozen: true),
                                 T(name: "b", status: .todo, priority: .high, depends: ["a"]),
                                 T(name: "c", status: .todo, priority: .high, depends: ["b"]),
                                 T(name: "d", status: .todo, priority: .high, depends: []),
                                 T(name: "e", status: .todo, priority: .high, depends: ["d"])])
        #expect(g.nodes["a"]?.frozen == true && g.nodes["a"]?.behindFrozen == false)
        #expect(g.nodes["b"]?.frozen == false && g.nodes["b"]?.behindFrozen == true)
        #expect(g.nodes["c"]?.behindFrozen == true)
        #expect(g.nodes["d"]?.frozen == false && g.nodes["d"]?.behindFrozen == false)
        #expect(g.nodes["e"]?.behindFrozen == false)
        // Not hidden: still in the layout and in the counts.
        #expect(Set(g.columns.flatMap(\.tasks)) == ["a", "b", "c", "d", "e"])
    }

    @Test func graphIgnoresFrozenDone() {
        typealias T = TaskGraph.Task
        let g = TaskGraph.build([T(TaskItemMaker.make("a", .done, frozen: true)),
                                 T(name: "b", status: .todo, priority: .high, depends: ["a.md"])])
        #expect(g.nodes["a.md"]?.frozen == false)
        #expect(g.nodes["b"]?.behindFrozen == false)
    }
}

enum TaskItemMaker {
    static func make(_ name: String, _ status: TaskStatus, frozen: Bool) -> TaskItem { FreezeTests.item(name, status, frozen: frozen) }
}
