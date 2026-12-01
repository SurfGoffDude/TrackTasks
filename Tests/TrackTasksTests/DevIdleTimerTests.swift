import Foundation
import Testing
@testable import TrackTasks

@MainActor
@Suite("DevServers idle timer", .serialized)
struct DevIdleTimerTests {
    func stopAll() {
        let d = DevServers.shared
        for (_, list) in d.servers { for s in list { s.stop() } }
    }

    var anyRunning: Bool { DevServers.shared.servers.values.joined().contains { $0.isRunning } }

    @Test func noServersNoTimer() async throws {
        let d = DevServers.shared
        stopAll()
        for _ in 0..<100 where anyRunning { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!anyRunning)
        d.checkIdle()
        #expect(d.idleDeadline == nil)
    }

    @Test func runningServerArmsTimerThenIdleMarkRearmsNothing() async throws {
        let d = DevServers.shared
        let key = DevServers.autoStopKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            stopAll()
            d.checkIdle()
        }
        UserDefaults.standard.set(false, forKey: key)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("idle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        d.start([RunCommand(name: "idle-test", command: "sleep 60")], in: dir, main: dir)
        let s = try #require(d.servers(in: dir).first)
        #expect(s.isRunning)
        #expect(d.idleDeadline != nil)

        // Прошло больше порога, автоостановка выключена: пометка есть, сервер жив, таймер не перевзведён.
        let later = Date().addingTimeInterval(3 * 3600)
        d.checkIdle(now: later)
        #expect(d.idle.contains(s.id))
        #expect(s.isRunning)
        #expect(d.idleDeadline == nil)

        // Автоостановка включена: сервер останавливается.
        UserDefaults.standard.set(true, forKey: key)
        d.checkIdle(now: later)
        for _ in 0..<100 where s.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!s.isRunning)
    }

    @Test func previewCountedPerWindow() {
        let d = DevServers.shared
        let id = UUID()
        d.setPreview(id, open: true)
        d.setPreview(id, open: true)
        d.setPreview(id, open: false)
        #expect(d.previewOpen[id] == 2 - 1)
        d.setPreview(id, open: false)
        #expect(d.previewOpen[id] == nil)
    }
}
