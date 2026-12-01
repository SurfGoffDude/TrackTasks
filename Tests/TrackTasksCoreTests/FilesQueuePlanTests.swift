import Foundation
import Testing
@testable import TrackTasksCore

@Suite("Очередь «Файлов»: план")
struct FilesQueuePlanTests {
    private func job(_ folder: String, _ title: String = "", priority: Int = 1, at: Double = 0, state: FilesJobRecord.State = .pending,
                     depends: [UUID] = []) -> FilesJobRecord {
        FilesJobRecord(folder: folder, taskPath: folder + "/tasks/\(title).md", title: title, priority: priority,
                       depends: depends, enqueuedAt: Date(timeIntervalSince1970: at), state: state)
    }

    private func started(_ d: [UUID: FilesQueuePlan.Decision]) -> Set<UUID> { Set(d.filter { $0.value == .start }.keys) }

    @Test func oneFolderOneRunDifferentFoldersInParallel() {
        let a1 = job("/f/a", "a1", at: 1), a2 = job("/f/a", "a2", at: 2), b = job("/f/b", "b", at: 3)
        let d = FilesQueuePlan.decide(jobs: [a1, a2, b], chats: [], limit: 2)
        #expect(started(d) == [a1.id, b.id])
        #expect(d[a2.id] == .wait(FilesQueuePlan.folderWait))
        // The first one runs: the second of its folder still waits, another folder goes.
        var running = a1
        running.state = .running
        let d2 = FilesQueuePlan.decide(jobs: [running, a2, b], chats: [], limit: 2)
        #expect(started(d2) == [b.id] && d2[a2.id] == .wait(FilesQueuePlan.folderWait))
        // `asking` holds the folder and the slot too.
        running.state = .asking
        #expect(FilesQueuePlan.decide(jobs: [running, a2], chats: [], limit: 2)[a2.id] == .wait(FilesQueuePlan.folderWait))
        running.state = .done
        #expect(started(FilesQueuePlan.decide(jobs: [running, a2], chats: [], limit: 2)) == [a2.id])
    }

    @Test func limitIsOverAllFolders() {
        let jobs = (0..<4).map { job("/f/\($0)", "\($0)", at: Double($0)) }
        let d = FilesQueuePlan.decide(jobs: jobs, chats: [], limit: 2)
        #expect(started(d) == [jobs[0].id, jobs[1].id])
        #expect(d[jobs[2].id] == .wait("ждёт свободный слот (2 параллельно)"))
        var r = jobs
        r[0].state = .asking
        r[1].state = .running
        #expect(started(FilesQueuePlan.decide(jobs: r, chats: [], limit: 2)).isEmpty)
        #expect(started(FilesQueuePlan.decide(jobs: r, chats: [], limit: 3)) == [jobs[2].id])
    }

    @Test func nestedFoldersWaitForEachOther() {
        let outer = job("/f/a", "outer", at: 1), inner = job("/f/a/sub", "inner", at: 2), near = job("/f/ab", "near", at: 3)
        let d = FilesQueuePlan.decide(jobs: [outer, inner, near], chats: [], limit: 5)
        #expect(started(d) == [outer.id, near.id] && d[inner.id] == .wait(FilesQueuePlan.folderWait))
        #expect(FilesQueuePlan.groups(["/f/a", "/f/a/sub", "/f/ab"]) == ["/f/a": "/f/a", "/f/a/sub": "/f/a", "/f/ab": "/f/ab"])
    }

    @Test func chatOfTheFolderOrInsideItHoldsTheJob() {
        let a = job("/f/a", "a", at: 1), b = job("/f/b", "b", at: 2)
        for chat in ["/f/a", "/f/a/sub", "/f"] {
            let d = FilesQueuePlan.decide(jobs: [a, b], chats: [chat], limit: 1)
            if chat == "/f" {
                #expect(d[a.id] == .wait(FilesQueuePlan.chatWait) && d[b.id] == .wait(FilesQueuePlan.chatWait))
            } else {
                // Waiting for the chat takes no slot: the other folder goes even with the limit 1.
                #expect(d[a.id] == .wait(FilesQueuePlan.chatWait) && started(d) == [b.id], "\(chat)")
            }
        }
        #expect(started(FilesQueuePlan.decide(jobs: [a], chats: ["/f/ab"], limit: 1)) == [a.id])
    }

    @Test func dependsThenPriorityThenTime() {
        let low = job("/f/a", "low", priority: 0, at: 1), late = job("/f/a", "late", priority: 2, at: 5), early = job("/f/a", "early", priority: 2, at: 3)
        #expect(FilesQueuePlan.ordered([low, late, early]).map(\.title) == ["early", "late", "low"])
        #expect(started(FilesQueuePlan.decide(jobs: [low, late, early], chats: [], limit: 2)) == [early.id])
        // A high one that depends on a low one waits for it, the low one goes first.
        let base = job("/f/b", "base", priority: 0, at: 1), top = job("/f/b", "top", priority: 2, at: 2, depends: [base.id])
        let d = FilesQueuePlan.decide(jobs: [top, base], chats: [], limit: 2)
        #expect(started(d) == [base.id] && d[top.id] == .wait("ждёт зависимости: «base»"))
    }

    @Test func failedDependencyCancelsTheDependents() {
        let base = job("/f/a", "base", state: .failed), next = job("/f/a", "next", at: 1, depends: [base.id])
        let last = job("/f/b", "last", at: 2, depends: [next.id])
        let d = FilesQueuePlan.decide(jobs: [base, next, last], chats: [], limit: 2)
        #expect(d[next.id] == .cancel("Цепочка прервана: зависимость «base» не выполнена"))
        #expect(d[last.id] == .cancel("Цепочка прервана: зависимость «next» не выполнена"))
    }

    @Test func pauseAndLimitHold() {
        let a = job("/f/a", "a")
        #expect(FilesQueuePlan.decide(jobs: [a], chats: [], limit: 2, paused: true)[a.id] == .wait("очередь на паузе"))
        #expect(FilesQueuePlan.decide(jobs: [a], chats: [], limit: 2, hold: "мало лимита")[a.id] == .wait("мало лимита"))
    }

    @Test func plannerNeverAsksForAWorktree() {
        // Busy folder, worktrees «on»: the job of a folder must not get a worktree.
        let run = QueuePlanner.Job(state: .running, cwd: "/f/a", mustUseMain: true)
        let next = QueuePlanner.Job(cwd: "/f/a", mustUseMain: true)
        let d = QueuePlanner.decide(jobs: [run, next], settings: .init(limit: 3, worktreesEnabled: true))
        #expect(d[next.id] == .wait(.sameFolder(.plain)))
    }

    @Test func recordRoundTrip() throws {
        var j = job("/f/a", "a", state: .done)
        j.result = FilesResult(backup: "b1", changes: FilesChanges())
        j.sessionID = "s1"
        let enc = JSONEncoder(), dec = JSONDecoder()
        enc.dateEncodingStrategy = .iso8601
        dec.dateDecodingStrategy = .iso8601
        #expect(try dec.decode(FilesJobRecord.self, from: enc.encode(j)) == j)
    }
}
