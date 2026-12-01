import Foundation
import Testing
@testable import TrackTasksCore

@Suite struct ExportDebounceTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func quietPauseJoinsASeries() {
        var d = ExportDebounce(quiet: 30, maxWait: 300)
        #expect(d.nextDeadline() == nil && d.isEmpty)
        for s in [0.0, 10, 20, 25] { d.note("a", at: t0.addingTimeInterval(s)) }
        #expect(d.nextDeadline() == t0.addingTimeInterval(55))
        #expect(d.due(at: t0.addingTimeInterval(54)).isEmpty)
        #expect(d.due(at: t0.addingTimeInterval(55)) == ["a"])
        #expect(d.isEmpty && d.nextDeadline() == nil)
    }

    @Test func continuousWritingIsNotPostponedForever() {
        var d = ExportDebounce(quiet: 30, maxWait: 300)
        for s in stride(from: 0.0, through: 290, by: 20) { d.note("a", at: t0.addingTimeInterval(s)) }
        #expect(d.nextDeadline() == t0.addingTimeInterval(300))
        #expect(d.due(at: t0.addingTimeInterval(299)).isEmpty)
        #expect(d.due(at: t0.addingTimeInterval(300)) == ["a"])
        // The next series counts from its own start.
        d.note("a", at: t0.addingTimeInterval(310))
        #expect(d.nextDeadline() == t0.addingTimeInterval(340))
    }

    @Test func projectsAreIndependentAndDroppable() {
        var d = ExportDebounce()
        d.note("a", at: t0)
        d.note("b", at: t0.addingTimeInterval(20))
        #expect(d.due(at: t0.addingTimeInterval(30)) == ["a"])
        d.drop("b")
        #expect(d.isEmpty)
    }

    @Test func changedFileBelongsToItsSession() {
        let root = "/Users/me/.claude/projects"
        #expect(SessionLog.sessionID(ofChanged: root + "/-p/abc-1.jsonl", root: root) == "abc-1")
        #expect(SessionLog.sessionID(ofChanged: root + "/-p/abc-1/subagents/agent-x.jsonl", root: root) == "abc-1")
        #expect(SessionLog.sessionID(ofChanged: root + "/-p/abc-1/tool-results/r.txt", root: root) == "abc-1")
        #expect(SessionLog.sessionID(ofChanged: root + "/-p", root: root) == nil)
        #expect(SessionLog.sessionID(ofChanged: "/elsewhere/-p/abc.jsonl", root: root) == nil)
    }
}
