import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// The «Файлы» queue with its own `storeURL`, a stand-in for claude and a real copy in a temporary store.
@MainActor @Suite("Очередь «Файлов»", .serialized)
struct FilesQueueTests {
    /// Session `s<n>`. In the prompt (task path or answer): «hold» waits for the file `go`, «perm» asks for Bash,
    /// «crit» checks the criteria of `tasks/*crit*.md`. Every run writes `Результаты/n<n>.txt`.
    private static let script = #"""
    #!/bin/sh
    d=$(dirname "$0")
    n=$(($(cat "$d/count" 2>/dev/null || echo 0) + 1))
    echo $n > "$d/count"
    read init; read prompt
    echo "$*" | tr '\n' ' ' >> "$d/args"; echo >> "$d/args"
    printf '%s\n' "$prompt" >> "$d/prompts"
    echo '{"type":"system","subtype":"init","session_id":"s'$n'","model":"m","permissionMode":"default"}'
    case "$prompt" in
      *hold*) while [ ! -f "$d/go" ]; do sleep 0.02; done ;;
    esac
    case "$prompt" in
      *perm*)
        echo '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}'
        read answer; printf '%s\n' "$answer" >> "$d/answers" ;;
    esac
    case "$prompt" in
      *crit*) for f in tasks/*crit*.md; do sed -i '' 's/- \[ \]/- [x]/' "$f"; done ;;
    esac
    mkdir -p Результаты; echo $n > "Результаты/n$n.txt"
    printf '%s\n' "$PWD" >> "$d/done"
    echo '{"type":"assistant","session_id":"s'$n'","uuid":"u'$n'","message":{"model":"m","content":[{"type":"text","text":"ответ '$n'"}]}}'
    echo '{"type":"result","session_id":"s'$n'","is_error":false,"result":"ok"}'
    """#

    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _created = 0, _refusal: FilesBackup.Refusal?
        var created: Int { lock.withLock { _created } }
        var refusal: FilesBackup.Refusal? { get { lock.withLock { _refusal } } set { lock.withLock { _refusal = newValue } } }
        func create() { lock.withLock { _created += 1 } }
    }

    final class Spent { var kinds: [String] = []; var tasks: [String] = [] }

    @MainActor struct Env {
        let dir: URL, calls = Calls(), spent = Spent()
        var store: URL { dir.appendingPathComponent("files-queue.json") }
        func folder(_ name: String) -> URL { dir.appendingPathComponent(name) }
        var claude: String { dir.appendingPathComponent("claude").path }

        var service: FilesChatBackup {
            let c = calls, real = FilesBackup(store: dir.appendingPathComponent("backups"))
            return FilesChatBackup(create: { folder, cancelled in
                c.create()
                if let e = c.refusal { throw e }
                return try real.create(folder: folder, cancelled: cancelled)
            }, finish: { try real.finish($0) }, restore: { try real.restore($0, paths: $1, confirmed: $2) }, exists: { real.exists($0) })
        }

        var process: @MainActor () -> ClaudeProcess {
            let d = dir
            return {
                let p = ClaudeProcess()
                p.sessions = AppSessions(url: d.appendingPathComponent("a.json"))
                p.chatSessions = AppSessions(url: d.appendingPathComponent("c.json"))
                return p
            }
        }

        func queue(sleep: SleepGuard? = nil, power: PowerWatch? = nil) -> FilesQueue {
            let s = spent
            return FilesQueue(storeURL: store, backup: service, executable: claude, makeProcess: process,
                              limits: { Limits.Snapshot() }, recordSpend: { _, _, kind, task in
                                  s.kinds.append(kind)
                                  s.tasks.append(task?.title ?? "")
                              }, sleep: sleep, power: power)
        }

        /// A task file in `tasks/` of the folder.
        func task(_ folder: String, _ name: String, depends: [String] = [], priority: String = "medium", criteria: Bool = false) throws {
            let dir = self.folder(folder).appendingPathComponent("tasks")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let deps = depends.isEmpty ? "" : "depends: [\(depends.map { $0 + ".md" }.joined(separator: ", "))]\n"
            let crit = criteria ? "\n## Критерии готовности\n- [ ] готово\n" : ""
            try "---\ntitle: \"\(name)\"\nstatus: todo\npriority: \(priority)\ncreated: 2026-11-26\ncompleted:\n\(deps)---\n\nСделать \(name).\n\(crit)"
                .write(to: dir.appendingPathComponent(name + ".md"), atomically: true, encoding: .utf8)
        }

        func tasks(_ folder: String) -> [TaskItem] { FilesTasks.read(self.folder(folder)) }
        func item(_ folder: String, _ name: String) -> TaskItem? { tasks(folder).first { $0.title == name } }

        @discardableResult
        func enqueue(_ q: FilesQueue, _ folder: String, _ names: [String]) -> String? {
            let all = tasks(folder)
            return q.enqueue(names.compactMap { n in all.first { $0.title == n } }, all: all, folder: self.folder(folder).path)
        }

        func lines(_ name: String) -> [String] {
            ((try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        /// Not `count` or `args`: two runs at once may read one and mix the lines of the other.
        var launches: Int { lines("prompts").count }
        func go() { FileManager.default.createFile(atPath: dir.appendingPathComponent("go").path, contents: Data()) }
    }

    func env(_ folders: [String] = ["a", "b", "c"]) throws -> Env {
        let fm = FileManager.default
        let d = fm.temporaryDirectory.appendingPathComponent("tt-fqueue-" + UUID().uuidString)
        for f in folders {
            try fm.createDirectory(at: d.appendingPathComponent(f), withIntermediateDirectories: true)
            try "один".write(to: d.appendingPathComponent(f + "/doc.txt"), atomically: true, encoding: .utf8)
        }
        let c = d.appendingPathComponent("claude")
        try Self.script.write(to: c, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: c.path)
        return Env(dir: d)
    }

    func wait(_ what: String = "", _ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done(), "не дождались: \(what)")
    }

    private func state(_ q: FilesQueue, _ title: String) -> FilesJobRecord.State? { q.jobs.first { $0.title == title }?.state }
    private func job(_ q: FilesQueue, _ title: String) throws -> FilesJobRecord { try #require(q.jobs.first { $0.title == title }) }

    @Test func oneFolderInTurnOtherFoldersAtOnceWithinTheLimit() async throws {
        let e = try env(["a", "b", "c", "d"])
        for (f, n) in [("a", "hold-a1"), ("a", "hold-a2"), ("b", "hold-b1"), ("c", "hold-c1"), ("d", "hold-d1")] { try e.task(f, n) }
        let q = e.queue()
        q.limit = { 3 }
        #expect(e.enqueue(q, "a", ["hold-a1", "hold-a2"]) == nil)
        e.enqueue(q, "b", ["hold-b1"])
        try await wait("два запуска") { e.launches == 2 }
        // A slot is free, but the folder is busy.
        #expect(q.waitReason(try job(q, "hold-a2").id) == FilesQueuePlan.folderWait)
        for f in ["c", "d"] { e.enqueue(q, f, ["hold-\(f)1"]) }
        try await wait("три запуска") { e.launches == 3 }
        #expect(state(q, "hold-a1") == .running && state(q, "hold-b1") == .running && state(q, "hold-c1") == .running)
        #expect(try state(q, "hold-a2") == .pending && q.waitReason(job(q, "hold-d1").id) == "ждёт свободный слот (3 параллельно)")
        try await Task.sleep(for: .milliseconds(200))
        #expect(e.launches == 3)
        e.go()
        try await wait("все готовы") { q.jobs.allSatisfy { $0.state == .done } }
        let prompts = e.lines("prompts")
        let a1 = try #require(prompts.firstIndex { $0.contains("hold-a1") }), a2 = try #require(prompts.firstIndex { $0.contains("hold-a2") })
        #expect(a1 < a2 && e.launches == 5)
        // Model by size, spending as «Файлы», a card of the changes with its copy, the task is done (no criteria).
        #expect(e.spent.kinds == Array(repeating: "Файлы", count: 5))
        let done = try job(q, "hold-a1")
        #expect(done.result?.changes.new.contains { $0.path.hasPrefix("Результаты/") } == true && done.result?.backup == done.backupID && done.backupID != nil)
        #expect(e.item("a", "hold-a1")?.status == .done && e.item("a", "hold-a1")?.completed == Codec.today())
        #expect(e.lines("args").joined().components(separatedBy: "--restricted").count == 6)
        #expect(e.lines("args").joined().components(separatedBy: "--model sonnet").count == 6)
    }

    @Test func chatAndTaskOfOneFolderWaitForEachOther() async throws {
        let e = try env(["a"])
        try FileManager.default.createDirectory(at: e.folder("a/sub"), withIntermediateDirectories: true)
        try e.task("a/sub", "after-chat")
        try e.task("a", "perm-task")
        let files = FilesStore(defaults: UserDefaults(suiteName: "tt-fqueue-" + UUID().uuidString)!, historyRoot: e.dir.appendingPathComponent("chats"),
                               backup: e.service, executable: e.claude, makeProcess: e.process, queueURL: e.store)
        let q = files.queue, chat = files.session(for: e.folder("a").path)
        // The chat of the folder answers: the task of a folder inside it waits and doesn't start.
        chat.submit("hold чат")
        try await wait("чат запущен") { e.launches == 1 }
        e.enqueue(q, "a/sub", ["after-chat"])
        let id = try job(q, "after-chat").id
        #expect(state(q, "after-chat") == .pending && q.waitReason(id) == FilesQueuePlan.chatWait)
        e.go()
        try await wait("задача после чата") { state(q, "after-chat") == .done }
        #expect(e.launches == 2)
        // And the other way round: the task asks, the chat waits for it.
        e.enqueue(q, "a", ["perm-task"])
        try await wait("задача спрашивает") { state(q, "perm-task") == .asking }
        chat.submit("вопрос в чат")
        #expect(chat.queue.count == 1 && !chat.isRunning)
        try await Task.sleep(for: .milliseconds(200))
        #expect(e.launches == 3)
        let p = try job(q, "perm-task")
        q.answer(p.id, try #require(q.permissions[p.id]?.first), allow: true)
        try await wait("чат после задачи") { e.launches == 4 && !chat.isBusy }
        #expect(state(q, "perm-task") == .done && e.lines("prompts").last?.contains("вопрос в чат") == true)
    }

    @Test func dependsAndPriorityOrderAndAFailedDependencyCancels() async throws {
        let e = try env(["a"])
        try e.task("a", "base", priority: "low")
        try e.task("a", "top", depends: ["base"], priority: "high")
        try e.task("a", "solo", priority: "high")
        let q = e.queue()
        q.limit = { 2 }
        // `top` brings its dependency in first.
        e.enqueue(q, "a", ["top", "solo"])
        #expect(q.jobs.map(\.title) == ["base", "top", "solo"])
        try await wait("все") { q.jobs.allSatisfy { $0.state == .done } }
        let order = e.lines("prompts").map { p in ["base", "top", "solo"].first { p.contains("/\($0).md") } ?? "" }
        // High priority first among the ready ones; the dependent after its dependency.
        #expect(order == ["solo", "base", "top"])
        // A cycle is refused with the reason.
        try e.task("a", "x", depends: ["y"])
        try e.task("a", "y", depends: ["x"])
        #expect(e.enqueue(q, "a", ["x"])?.hasPrefix("Цикл в depends") == true)
        // A failed dependency cancels the dependent.
        try e.task("a", "first")
        try e.task("a", "second", depends: ["first"])
        e.calls.refusal = .tooMany(5)
        e.enqueue(q, "a", ["second"])
        try await wait("отмена") { state(q, "second") == .cancelled }
        #expect(try state(q, "first") == .failed && job(q, "second").lastLine.contains("«first»"))
    }

    @Test func refusedCopyDoesNotStartClaude() async throws {
        let e = try env(["a"])
        try e.task("a", "doc")
        e.calls.refusal = .tooBig(1_000)
        let q = e.queue()
        e.enqueue(q, "a", ["doc"])
        try await wait("отказ") { state(q, "doc") == .failed }
        let j = try job(q, "doc")
        #expect(j.refusal == FilesBackup.Refusal.tooBig(1_000).localizedDescription && j.lastLine.contains("Claude не запущен"))
        #expect(e.launches == 0 && e.calls.created == 1 && e.item("a", "doc")?.status == .todo)
        // A copy held by somebody else is not a failure: the job waits and tries again by itself (no event needed).
        let retry = FilesQueue.copyRetry
        defer { FilesQueue.copyRetry = retry }
        FilesQueue.copyRetry = 0.2
        e.calls.refusal = .running
        q.retry(j.id)
        try await wait("ждёт копию") { try! job(q, "doc").lastLine.contains("держит") }
        #expect(state(q, "doc") == .pending && e.launches == 0 && q.waitReason(j.id) == FilesQueue.copyBusyWait)
        try await wait("попробовал снова") { e.calls.created >= 3 }
        e.calls.refusal = nil
        try await wait("готово") { state(q, "doc") == .done }
        // A failed job without a session takes no answer.
        e.calls.refusal = .tooBig(1)
        q.retry(j.id)
        try await wait("отказ снова") { state(q, "doc") == .failed }
        #expect(try job(q, "doc").sessionID == nil)
        q.reply(j.id, "ещё")
        #expect(state(q, "doc") == .failed && e.launches == 1)
    }

    @Test func permissionWaitsAndTheAnswerGoesOnInTheSameSession() async throws {
        let e = try env(["a", "b"])
        try e.task("a", "perm-crit", criteria: true)
        try e.task("b", "other")
        let q = e.queue()
        e.enqueue(q, "a", ["perm-crit"])
        try await wait("спрашивает") { state(q, "perm-crit") == .asking }
        let p = try job(q, "perm-crit")
        #expect(q.permissions[p.id]?.count == 1 && q.busy)
        // Other folders go on meanwhile.
        e.enqueue(q, "b", ["other"])
        try await wait("другая папка") { state(q, "other") == .done }
        #expect(state(q, "perm-crit") == .asking)
        q.answer(p.id, try #require(q.permissions[p.id]?.first), allow: true)
        #expect(state(q, "perm-crit") == .running)
        try await wait("готово") { state(q, "perm-crit") == .done }
        #expect(e.lines("answers").first?.contains("allow") == true)
        let done = try job(q, "perm-crit")
        // One process: the session of the first launch, criteria checked by the agent — the task is done.
        #expect(done.sessionID == "s1" && e.launches == 2)
        #expect(e.item("a", "perm-crit")?.status == .done)
        // The person's answer: the same session, a new copy before it.
        q.reply(done.id, "ещё раз")
        try await wait("продолжение") { e.launches == 3 && state(q, "perm-crit") == .done }
        #expect(e.lines("args").last?.contains("--resume s1") == true, "\(e.lines("args").last ?? "")")
        #expect(e.lines("prompts").last?.contains("\"ещё раз\"") == true)
        #expect(e.calls.created == 3)
    }

    @Test func stopKeepsTheCopyAndTheCard() async throws {
        let e = try env(["a"])
        try e.task("a", "perm-stop")
        let q = e.queue()
        e.enqueue(q, "a", ["perm-stop"])
        try await wait("спрашивает") { state(q, "perm-stop") == .asking }
        q.stop(try job(q, "perm-stop").id)
        try await wait("остановлено") { state(q, "perm-stop") == .cancelled }
        let j = try job(q, "perm-stop")
        #expect(j.backupID != nil && j.result?.backup == j.backupID && j.sessionID == "s1" && !q.busy)
    }

    @Test func aLatePermissionRequestDoesNotBringAStoppedJobBack() async throws {
        let e = try env(["a"])
        try e.task("a", "doc")
        let q = e.queue()
        q.paused = true
        e.enqueue(q, "a", ["doc"])
        let id = try job(q, "doc").id
        q.stop(id)
        q.asked(id, PermissionRequest(id: "late", tool: "Bash", title: "ls"))
        #expect(state(q, "doc") == .cancelled && q.permissions[id] == nil)
    }

    @Test func powerPolicyHoldsAndLowersTheLimitAsInCode() async throws {
        let e = try env(["a", "b"])
        try e.task("a", "hold-pa")
        try e.task("b", "hold-pb")
        final class Box { var state = PowerPolicy.State(source: .battery, chargePercent: 10) }
        let box = Box()
        let power = PowerWatch(read: { box.state }, config: { PowerPolicy.Settings(enabled: true, userLimit: 0, batteryLimit: 1, minCharge: 20) },
                               userLimit: { 3 })
        let q = e.queue(power: power)
        q.limit = { 3 }
        e.enqueue(q, "a", ["hold-pa"])
        e.enqueue(q, "b", ["hold-pb"])
        // Low charge: nothing starts, the reason is the one of «Код».
        try await Task.sleep(for: .milliseconds(100))
        #expect(try e.launches == 0 && q.waitReason(job(q, "hold-pa").id).contains("батарея 10 %"))
        // On battery with the limit 1: one at a time.
        box.state = PowerPolicy.State(source: .battery, chargePercent: 80)
        power.refresh()
        try await wait("один запуск") { e.launches == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(e.launches == 1 && q.jobs.filter { $0.state == .pending }.count == 1)
        // From the mains: the limit of the setting.
        box.state = PowerPolicy.State(source: .ac)
        power.refresh()
        try await wait("два запуска") { e.launches == 2 }
        e.go()
        try await wait("готово") { q.jobs.allSatisfy { $0.state == .done } }
    }

    @Test func afterARestartTheChainWaitsAndAReplyResumes() async throws {
        let e = try env(["a"])
        try e.task("a", "cut")
        try e.task("a", "next", depends: ["cut"])
        var cut = FilesJobRecord(folder: e.folder("a").path, taskPath: try #require(e.item("a", "cut")).url.path, title: "cut", state: .running)
        cut.sessionID = "s9"
        let next = FilesJobRecord(folder: e.folder("a").path, taskPath: try #require(e.item("a", "next")).url.path, title: "next",
                                  depends: [cut.id])
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode([cut, next]).write(to: e.store)
        let q = e.queue()
        q.pump()
        // Interrupted, not failed by itself: the dependent waits for it instead of being cancelled.
        #expect(state(q, "cut") == .failed && state(q, "next") == .pending && q.waitReason(next.id).contains("cut"))
        // An answer to a failed job goes on in its session.
        q.reply(cut.id, "продолжи")
        try await wait("оба готовы") { state(q, "cut") == .done && state(q, "next") == .done }
        #expect(e.lines("args").first?.contains("--resume s9") == true && e.launches == 2)
    }

    @Test func afterARestartDoneKeepResultInterruptedRetryBrokenFileKept() async throws {
        let e = try env(["a"])
        try e.task("a", "keep")
        try e.task("a", "cut", criteria: true)
        let q = e.queue()
        e.enqueue(q, "a", ["keep"])
        try await wait("готово") { state(q, "keep") == .done }
        let kept = try job(q, "keep")
        // A run that was going when the app quit.
        var cut = FilesJobRecord(folder: e.folder("a").path, taskPath: try #require(e.item("a", "cut")).url.path, title: "cut", state: .running)
        cut.sessionID = "s9"
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(q.jobs + [cut]).write(to: e.store)

        let again = e.queue()
        let back = try #require(again.jobs.first { $0.id == kept.id })
        #expect(back.state == .done && back.result == kept.result && back.backupID == kept.backupID && back.sessionID == kept.sessionID)
        let c = try job(again, "cut")
        #expect(c.state == .failed && c.interrupted && c.lastLine.contains("Повторить"))
        again.retry(c.id)
        try await wait("повтор") { state(again, "cut") == .done }
        // Criteria not checked by the agent: the task stays in work with a note.
        let t = try #require(e.item("a", "cut"))
        #expect(t.status == .doing && MD.notes(t.body).contains { $0.contains("не отмечены критерии") })
        #expect(try job(again, "cut").sessionID == "s2")

        // A broken file is moved aside, not overwritten.
        try "мусор".write(to: e.store, atomically: true, encoding: .utf8)
        let broken = e.queue()
        #expect(broken.jobs.isEmpty)
        broken.save()
        let names = try FileManager.default.contentsOfDirectory(atPath: e.dir.path)
        let corrupt = try #require(names.first { $0.hasPrefix("files-queue.corrupt-") })
        #expect(try String(contentsOf: e.dir.appendingPathComponent(corrupt), encoding: .utf8) == "мусор")
    }

    @Test func codeQueueAndItsPauseUntouched() async throws {
        let e = try env(["a"])
        try e.task("a", "doc")
        let before = try? FileManager.default.attributesOfItem(atPath: JobQueue.storeURL.path)[.modificationDate] as? Date
        let codePaused = UserDefaults.standard.object(forKey: "queuePaused") as? Bool
        let q = e.queue()
        #expect(q.storeURL != JobQueue.storeURL && FilesQueue.storeURL.deletingLastPathComponent() == JobQueue.storeURL.deletingLastPathComponent())
        #expect(FilesQueue.storeURL.lastPathComponent == "files-queue.json" && FilesQueue.pausedKey != "queuePaused")
        // Its own pause holds it.
        q.paused = true
        e.enqueue(q, "a", ["doc"])
        #expect(q.waitReason(try job(q, "doc").id) == "очередь на паузе")
        try await Task.sleep(for: .milliseconds(100))
        #expect(e.launches == 0)
        q.paused = false
        try await wait("готово") { state(q, "doc") == .done }
        let names = try FileManager.default.contentsOfDirectory(atPath: e.dir.path)
        #expect(!names.contains("queue.json") && names.contains("files-queue.json"))
        #expect((try? FileManager.default.attributesOfItem(atPath: JobQueue.storeURL.path)[.modificationDate] as? Date) == before)
        #expect(UserDefaults.standard.object(forKey: "queuePaused") as? Bool == codePaused)
    }

    @Test func sleepGuardHoldsWhileOnlyAFilesJobRuns() async throws {
        let e = try env(["a"])
        try e.task("a", "hold-sleep")
        let guardian = SleepGuard()
        let q = e.queue(sleep: guardian)
        guardian.update(busy: false)
        e.enqueue(q, "a", ["hold-sleep"])
        try await wait("запуск") { e.launches == 1 }
        // «Код» says it is idle: the Mac still stays awake for «Файлы».
        guardian.update(busy: false)
        #expect(guardian.isHeld == SleepGuard.enabled)
        e.go()
        try await wait("готово") { state(q, "hold-sleep") == .done }
        #expect(!guardian.isHeld)
    }
}
