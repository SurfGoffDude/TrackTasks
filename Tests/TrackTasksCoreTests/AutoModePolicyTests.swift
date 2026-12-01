import Testing
@testable import TrackTasksCore

struct AutoModePolicyTests {
    private let all = AutoModePolicy.Facts(enabled: true, agentHasAutoMode: true, codeLane: true, ownWorktree: true)

    @Test func everythingTogetherGivesAuto() {
        #expect(AutoModePolicy.mode(all) == .auto)
    }

    @Test func eachBanGivesAsk() {
        var cases: [(String, AutoModePolicy.Facts)] = []
        func ban(_ name: String, _ edit: (inout AutoModePolicy.Facts) -> Void) {
            var f = all
            edit(&f)
            cases.append((name, f))
        }
        ban("настройка выключена") { $0.enabled = false }
        ban("нет .autoMode у агента") { $0.agentHasAutoMode = false }
        ban("не код") { $0.codeLane = false }
        ban("не в своём worktree") { $0.ownWorktree = false }
        ban("планирование") { $0.planning = true }
        ban("ревью") { $0.review = true }
        ban("чужой текст") { $0.foreign = true }
        ban("контейнер или сервер") { $0.elsewhere = true }
        for (name, f) in cases { #expect(AutoModePolicy.mode(f) == .ask, Comment(rawValue: name)) }
        #expect(cases.count == 8)
    }

    @Test func fullAccessWinsOverEverything() {
        var f = all
        f.fullAccess = true
        #expect(AutoModePolicy.mode(f) == .bypass)
        f.enabled = false
        f.foreign = true
        #expect(AutoModePolicy.mode(f) == .bypass)
    }
}
