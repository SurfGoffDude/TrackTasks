import Foundation
import Testing
@testable import TrackTasks

/// What app activation refreshes: git of all projects at most every 15 min, tasks as before.
@Suite struct ActivationRefreshTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func plan(after s: TimeInterval, lastPass: TimeInterval = 0, lastFull: TimeInterval = 0,
                      rescan: Bool = false, open: String? = "a", changed: Set<String> = []) -> ActivationRefresh.Plan {
        ActivationRefresh.plan(now: t0 + s, lastPass: t0 + lastPass, lastFull: t0 + lastFull, rescan: rescan,
                               open: open, changed: changed, hasProjects: true)
    }

    @Test func secondActivationRefreshesOnlyOpenThenAll() {
        // First activation after launch: nothing loaded yet → everything.
        #expect(ActivationRefresh.plan(now: t0, lastPass: .distantPast, lastFull: .distantPast, rescan: false,
                                       open: "a", changed: [], hasProjects: true).git == .all)
        #expect(plan(after: 120) == .init(tasks: true, git: .only(["a"])))
        #expect(plan(after: 120, changed: ["b"]).git == .only(["a", "b"]))
        #expect(plan(after: 120, open: nil).git == .only([]))
        // Partial passes in between don't postpone the full one.
        #expect(plan(after: 15 * 60, lastPass: 13 * 60).git == .all)
        #expect(plan(after: 30, lastPass: 0).git == .none)
    }

    @Test func mustRescanForcesFullPass() {
        #expect(plan(after: 120, rescan: true).git == .all)
        #expect(plan(after: 10, lastPass: 0, rescan: true) == .init(tasks: true, git: .all))
    }

    @Test func taskEditsSeenNoLaterThanBefore() {
        // Old rule: re-check tasks whenever more than 60 s passed since the last pass.
        for s in stride(from: 0.0, through: 3600, by: 15) {
            let p = plan(after: s, lastFull: -s)
            #expect(p.tasks == (s > 60), "after \(s) s")
        }
        #expect(!ActivationRefresh.plan(now: t0, lastPass: .distantPast, lastFull: .distantPast, rescan: true,
                                        open: nil, changed: [], hasProjects: false).tasks)
    }
}
