import Foundation
import Testing
@testable import TrackTasksCore

@Suite("DevIdlePolicy")
struct DevIdlePolicyTests {
    typealias P = DevIdlePolicy
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    func at(_ min: Double) -> Date { t0.addingTimeInterval(min * 60) }

    @Test func outputPreviewAndTaskPreventIdle() {
        let s = P.Server(lastOutput: t0)
        #expect(P.isIdle(s, now: at(30), minutes: 30))
        #expect(!P.isIdle(s, now: at(29), minutes: 30))
        // Вывод сбрасывает отсчёт.
        #expect(!P.isIdle(P.Server(lastOutput: at(25)), now: at(30), minutes: 30))
        #expect(!P.isIdle(P.Server(lastOutput: t0, previewOpen: true), now: at(90), minutes: 30))
        #expect(!P.isIdle(P.Server(lastOutput: t0, taskRunning: true), now: at(90), minutes: 30))
        #expect(!P.isIdle(P.Server(running: false, lastOutput: t0), now: at(90), minutes: 30))
    }

    @Test func autoStopOnlyWhenEnabledAndAfterThreshold() {
        let s = P.Server(lastOutput: t0)
        #expect(!P.shouldAutoStop(s, now: at(120), minutes: 30, autoStop: false))
        #expect(!P.shouldAutoStop(s, now: at(29), minutes: 30, autoStop: true))
        #expect(P.shouldAutoStop(s, now: at(30), minutes: 30, autoStop: true))
        #expect(!P.shouldAutoStop(P.Server(lastOutput: t0, previewOpen: true), now: at(120), minutes: 30, autoStop: true))
    }

    @Test func noTimerWithoutServers() {
        #expect(P.nextCheck([], now: t0, minutes: 30) == nil)
        #expect(P.nextCheck([P.Server(running: false, lastOutput: t0)], now: t0, minutes: 30) == nil)
    }

    @Test func nextCheckIsNearestDeadline() {
        let list = [P.Server(lastOutput: at(10)), P.Server(lastOutput: at(2)), P.Server(lastOutput: t0, previewOpen: true)]
        #expect(P.nextCheck(list, now: at(11), minutes: 30) == at(32))
        // Используемый сервер перепроверяется через порог.
        #expect(P.nextCheck([P.Server(lastOutput: t0, previewOpen: true)], now: at(100), minutes: 30) == at(130))
        // Уже простаивает — срока нет, опроса нет.
        #expect(P.nextCheck([P.Server(lastOutput: t0)], now: at(50), minutes: 30) == nil)
    }
}
