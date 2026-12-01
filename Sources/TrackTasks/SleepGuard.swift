import Foundation

/// Keeps the Mac awake while a queue («Код» or «Файлы») works (running job or its verification).
/// Paused queue and waiting for the limit allow sleep. Closed lid still sleeps — the system decides that.
@MainActor
final class SleepGuard {
    static let shared = SleepGuard()
    static let enabledKey = "preventSleep"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    private var activity: NSObjectProtocol?
    var isHeld: Bool { activity != nil }

    private var code = false
    private var files = false
    private var allowed = true

    /// Call on every queue event; `busy` = something is running and the queue isn't paused,
    /// `allowed` = power and heat let the Mac stay awake (`PowerPolicy.Decision.keepAwake`).
    func update(busy: Bool, allowed: Bool = true) {
        code = busy
        self.allowed = allowed
        apply()
    }

    /// The same for the «Файлы» queue: the Mac stays awake while either queue works
    /// (power/heat permission comes from the last «Код» queue update).
    func update(files busy: Bool) {
        files = busy
        apply()
    }

    private func apply() {
        let want = (code || files) && allowed && Self.enabled
        if want, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled], reason: "TrackTasks: очередь выполняет задачи")
        } else if !want, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }
}
