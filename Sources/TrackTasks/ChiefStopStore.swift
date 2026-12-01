import Foundation
import TrackTasksCore

/// «Стоп всё» of «Главный» on disk: survives a restart, only the person lifts it.
@Observable @MainActor
final class ChiefStopStore {
    static let shared = ChiefStopStore()
    nonisolated static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrackTasks/chief-stop.json")
    }
    nonisolated static var journalURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrackTasks/chief-journal.jsonl")
    }

    private(set) var state: ChiefStop
    @ObservationIgnored private let url: URL

    init(url: URL = ChiefStopStore.defaultURL) {
        self.url = url
        state = ChiefStop.load(url)
    }

    var stopped: Bool { state.stopped }

    /// At once in memory, even when the file can't be written.
    func stop(servers: Bool, now: Date = Date()) {
        state = ChiefStop(stopped: true, at: now, servers: servers)
        do { try state.save(url) } catch {
            StorageIssues.shared.report("«Стоп всё» не записан (\(error.localizedDescription)): после перезапуска его не будет")
        }
    }

    /// Written first: a lift that isn't on disk didn't happen.
    func lift() throws {
        let s = ChiefStop()
        try s.save(url)
        state = s
    }
}

extension ChiefErrandStore {
    /// «Стоп всё»: merges are stopped only the safe way (`cancelMerge`), deploys and the errands' own runs are stopped,
    /// branches and edits stay. Dev servers only when asked.
    func stopAll(_ queue: JobQueue, deploys: DeployRunner, servers: Bool) {
        let open = errands.list.filter(\.state.isOpen)
        for e in open {
            for j in queue.jobs where e.owns(j.id) || j.parentID.map(e.owns) == true {
                for m in j.members where m.mergePhase != nil { queue.cancelMerge(m) }
            }
            for a in e.actions where a.target.kind == .deploy && a.outcome == .started {
                deploys.stop(URL(fileURLWithPath: a.target.project))
            }
            if servers {
                for w in e.servers ?? [] {
                    DevServers.shared.servers(in: URL(fileURLWithPath: w.project)).filter { $0.command.name == w.name }.forEach { $0.stop() }
                }
            }
            stop(e.id, queue)
        }
    }
}
