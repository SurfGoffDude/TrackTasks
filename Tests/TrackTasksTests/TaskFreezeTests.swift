import Foundation
import Testing
@testable import TrackTasksCore
@testable import TrackTasks

@MainActor @Suite(.serialized) struct TaskFreezeTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tf-\(UUID().uuidString)", isDirectory: true)

    private func text(_ n: String, status: String = "todo", frozen: Bool = false) -> String {
        """
        ---
        title: "\(n)"
        status: \(status)        # todo | doing | done
        priority: medium
        created: 2026-11-25
        completed:\(frozen ? "\nfrozen: true" : "")
        tags: [x]
        ---

        Описание \(n).

        - [ ] раз
        """ + "\n"
    }

    private func put(_ n: String, status: String = "todo", frozen: Bool = false) throws -> TaskItem {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("20261125-100000-\(n).md")
        try Data(text(n, status: status, frozen: frozen).utf8).write(to: url)
        return Codec.task(at: url)!
    }

    private func raw(_ t: TaskItem) throws -> String { try String(contentsOf: t.url, encoding: .utf8) }

    @Test func freezesSeveralChangingOnlyTheField() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try put("a"), b = try put("b", status: "doing"), c = try put("c")
        let before = [try raw(a), try raw(b), try raw(c)]
        let out = await TaskFreeze.set([a, b, c], true)
        #expect(out.failed.isEmpty && out.saved.count == 3 && out.message == nil)
        for (t, old) in zip([a, b, c], before) {
            let now = try raw(t)
            #expect(Codec.task(at: t.url)?.isFrozen == true)
            #expect(now.replacingOccurrences(of: "frozen: true\n", with: "") == old)
        }
        let thawed = await TaskFreeze.set([a, b, c].compactMap { Codec.task(at: $0.url) }, false)
        #expect(thawed.saved.count == 3)
        #expect(try [raw(a), raw(b), raw(c)] == before)
    }

    @Test func oneFailureKeepsTheOthers() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try put("a"), b = try put("b"), c = try put("c")
        try FileManager.default.removeItem(at: b.url)
        let out = await TaskFreeze.set([a, b, c], true)
        #expect(out.saved.map(\.title) == ["a", "c"])
        #expect(out.failed.map(\.task.title) == ["b"])
        #expect(out.message?.hasPrefix("«b» не сохранена: ") == true)
        #expect(Codec.task(at: a.url)?.isFrozen == true && Codec.task(at: c.url)?.isFrozen == true)
    }

    @Test func doneAndAlreadyFrozenAreLeftAlone() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let done = try put("d", status: "done"), frozen = try put("f", frozen: true), open = try put("o")
        let before = try raw(done)
        let out = await TaskFreeze.set([done, frozen, open], true)
        #expect(out.saved.map(\.title) == ["o"])
        #expect(try raw(done) == before)
    }
}
