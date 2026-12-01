import Foundation
import TrackTasksCore

/// `frozen: true` of a task: nothing of it starts in the background until a person removes the field.
/// The field counts whatever the status is: a running agent writes `done` itself, and that must not unfreeze its review.
extension JobQueue {
    private func taskFile(_ job: Job) -> String? { job.taskPath ?? self.job(job.parentID)?.taskPath }

    /// Also reviews, fixes and replies of the task. A run already going on a server is only watched on.
    func isFrozen(_ job: Job) -> Bool {
        guard !frozenTasks.isEmpty, !job.remoteUnclaimed, let path = taskFile(job) else { return false }
        return frozenTasks.contains(path)
    }

    /// Project files were read again (FSEvents).
    func syncFrozen(_ projects: [Project]) {
        var set = frozenTasks
        for p in projects {
            // Listed files may have another path than the project's when it is under a symlink.
            let dirs = Set([p.tasksURL.path] + p.tasks.map { ($0.id as NSString).deletingLastPathComponent })
            set = set.filter { !dirs.contains(($0 as NSString).deletingLastPathComponent) }
            for t in p.tasks where t.frozenMark { set.formUnion(dirs.map { $0 + "/" + t.fileName }) }
        }
        guard set != frozenTasks else { return }
        frozenTasks = set
        pump()
    }

    /// The last look before something starts: the file may be newer than what `syncFrozen` got.
    func frozenOnDisk(_ job: Job) -> Bool {
        guard !job.remoteUnclaimed, let path = taskFile(job),
              Codec.task(at: URL(fileURLWithPath: path))?.frozenMark == true else { return false }
        frozenTasks.insert(path)
        pumpAgain = true
        return true
    }

    /// A review that waits for the thaw: it doesn't keep the person from merging.
    private func waitsFrozen(_ job: Job) -> Bool {
        job.kind == .review && job.state == .pending && job.pipelineStep.isEmpty && isFrozen(job)
    }

    /// `hasActiveChild` for a merge.
    func childBlocksMerge(_ job: Job) -> Bool {
        let job = job.home
        return jobs.contains { $0.parentID == job.id && $0.isActive && !waitsFrozen($0) } || Terminals.shared.claudeRunning(job)
    }

    /// The person merges: a review must not start in the folder after a thaw.
    func dropFrozenReviews(_ job: Job) {
        for c in jobs where c.parentID == job.home.id && waitsFrozen(c) { cancel(c) }
    }
}
