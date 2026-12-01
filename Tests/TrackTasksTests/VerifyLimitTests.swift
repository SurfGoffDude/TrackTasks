import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// The shared limit of checks of all projects and their lowered priority.
@Suite struct VerifyLimitTests {
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    private func dir(_ name: String) throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("verify-limit-\(UUID().uuidString)/\(name)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Runs in the background, so the test thread may watch and cancel.
    private func background<T: Sendable>(_ work: @escaping @Sendable () -> T) -> Task<T, Never> {
        Task { await OwnThread.run(work) }
    }

    /// How many checks were running at once, as each of two projects' checks saw it.
    private func overlap(limit: Int) async throws -> [String] {
        let slots = Verify.Slots { limit }
        let shared = try dir("shared").path
        let (a, b) = (try dir("a"), try dir("b"))
        func cmd(_ n: String) -> String { "touch '\(shared)/\(n).run'; sleep 0.8; ls '\(shared)' | grep -c run; rm '\(shared)/\(n).run'" }
        let (ca, cb) = (cmd("a"), cmd("b"))
        let x = background { Verify.execute(ca, in: a, slots: slots) }
        let y = background { Verify.execute(cb, in: b, slots: slots) }
        let (rx, ry) = (await x.value, await y.value)
        #expect(rx.ok && ry.ok, "\(rx.output) \(ry.output)")
        #expect(slots.busy == 0)
        return [rx.output, ry.output].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    @Test func limitOfOneKeepsProjectsApartTwoLetsThemOverlap() async throws {
        #expect(try await overlap(limit: 1) == ["1", "1"])
        #expect(try await overlap(limit: 2).contains("2"))
    }

    @Test func cancelledWhileWaitingEndsAndTakesNoSlot() async throws {
        let slots = Verify.Slots { 1 }
        #expect(slots.acquire())
        let stop = Flag(), waited = Flag(), started = Flag()
        let d = try dir("c")
        let t = background {
            Verify.execute("echo ran", in: d, slots: slots, cancelled: { stop.isSet }, onWait: { waited.set() }) { _ in started.set() }
        }
        for _ in 0..<50 where !waited.isSet { try await Task.sleep(for: .milliseconds(20)) }
        #expect(waited.isSet)
        stop.set()
        let r = await t.value
        #expect(!r.ok && r.output == Verify.stoppedBeforeStart && !started.isSet)
        #expect(slots.busy == 1)
        slots.release()
        #expect(slots.busy == 0)
    }

    @Test func slotIsFreedAfterErrorAndTimeout() throws {
        let slots = Verify.Slots { 1 }
        let d = try dir("e")
        let failed = Verify.execute("exit 3", in: d, slots: slots)
        #expect(!failed.ok && !failed.timedOut && slots.busy == 0)
        let slow = Verify.execute("/bin/sleep 30", in: d, timeout: 0.5, slots: slots)
        #expect(slow.timedOut && slots.busy == 0)
    }

    @Test func waitingForASlotDoesNotSpendTheTimeout() async throws {
        let slots = Verify.Slots { 1 }
        #expect(slots.acquire())
        let waited = Flag()
        let d = try dir("w")
        let t = background { Verify.execute("echo ok", in: d, timeout: 1, slots: slots, onWait: { waited.set() }) }
        try await Task.sleep(for: .milliseconds(1500))
        slots.release()
        let r = await t.value
        #expect(waited.isSet && r.ok && !r.timedOut && r.output == "ok\n", "\(r.output)")
    }

    /// A merge holds its project's lock through two checks while a task check of another project and a check of the
    /// merging project wait: everything ends, with the shared slots of the app.
    @Test(.timeLimit(.minutes(1))) func checkAndMergeOfDifferentProjectsDoNotDeadlock() async throws {
        let (a, b) = (try dir("ma"), try dir("mb"))
        let merge = background { () -> Bool in
            guard let gate = Verify.acquire(a, cancelled: { false }) else { return false }
            defer { gate.unlock() }
            let first = Verify.execute("sleep 0.3", in: a)
            let second = Verify.execute("sleep 0.3", in: a)
            return first.ok && second.ok
        }
        let other = background { Verify.run("sleep 0.3", nil, in: b, project: b).ok }
        let same = background { Verify.run("sleep 0.3", nil, in: a, project: a).ok }
        let (m, o, x) = (await merge.value, await other.value, await same.value)
        #expect(m && o && x)
    }

    @Test func childProcessRunsWithLowerQoS() throws {
        // Default QoS is priority 31, utility 20; the command's own child inherits it.
        let r = Verify.execute("ps -o pri= -p $$; sh -c 'ps -o pri= -p $$'", in: try dir("q"))
        let pri = r.output.split(separator: "\n").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        #expect(r.ok && pri.count == 2, "\(r.output)")
        #expect(pri.allSatisfy { $0 < 31 }, "\(pri)")
    }
}
