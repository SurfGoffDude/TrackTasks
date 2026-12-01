import Foundation
import TrackTasksCore

/// Confirmations of `deploy:` commands: UserDefaults, like those of `setup:`. Not mixed with `ScriptApprovals`. Tests keep theirs in memory.
final class DeployStore: @unchecked Sendable {
    static let key = "deployApprovals"
    static let shared = DeployStore()
    private let defaults: UserDefaults?
    private var memory = DeployApprovals()
    private let lock = NSLock()
    /// nil — only in memory.
    init(_ defaults: UserDefaults? = .standard) { self.defaults = defaults }

    var approvals: DeployApprovals {
        get {
            lock.withLock {
                guard let defaults else { return memory }
                return defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(DeployApprovals.self, from: $0) } ?? DeployApprovals()
            }
        }
        set {
            lock.withLock {
                if let defaults { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.key) } else { memory = newValue }
            }
        }
    }

    func approve(_ t: DeployTarget, project: URL, files: [String: String]) {
        var a = approvals
        a.approve(t, project: project, files: files)
        approvals = a
    }
}
