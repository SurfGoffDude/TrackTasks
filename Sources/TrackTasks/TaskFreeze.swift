import Foundation
import TrackTasksCore

/// Writes `frozen:` of several tasks: only that field, each file on its own, so a failure of one doesn't lose the rest.
@MainActor
enum TaskFreeze {
    struct Outcome {
        var saved: [TaskItem] = []
        var failed: [(task: TaskItem, message: String)] = []
        var message: String? {
            failed.isEmpty ? nil : failed.map { "«\($0.task.title)» не сохранена: \($0.message)" }.joined(separator: "\n")
        }
    }

    static func set(_ tasks: [TaskItem], _ on: Bool) async -> Outcome {
        var out = Outcome()
        for t in Freeze.targets(tasks, freezing: on) {
            let url = t.url
            switch await TaskWrites.run({ try TaskFile.change(url) { $0.frozenMark = on } }) {
            case .success(let saved): out.saved.append(saved)
            case .failure(let e): out.failed.append((t, TaskFile.message(e)))
            }
        }
        return out
    }
}
