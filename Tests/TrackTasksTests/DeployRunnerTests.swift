import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// Real git, real processes; the ledger and the confirmations are the test's.
@MainActor @Suite("Деплой: запуск", .serialized) struct DeployRunnerTests {
    let dir: URL, main: URL, ledger: URL
    let approvals = DeployStore(nil)
    let tag = UUID().uuidString

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-deploy-run-\(UUID().uuidString)")
        main = dir.appendingPathComponent("proj")
        ledger = dir.appendingPathComponent("deploys.json")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        try about(verify: "true")
        try Data("echo deployed\n".utf8).write(to: main.appendingPathComponent("deploy.sh"))
        try Data("echo token=supersecretvalue123\nsleep 30 &\necho $! > \"$TMPDIR/tt-deploy-child-$1\"\nwait\n".utf8)
            .write(to: main.appendingPathComponent("tree.sh"))
        git(["init", "-q", "-b", "main"])
        git(["add", "-A"])
        git(["commit", "-q", "-m", "base"])
    }

    func git(_ a: [String]) { _ = Worktrees.git(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + a, in: main) }
    func about(verify: String) throws {
        let deploy = #"{"prod": "sh deploy.sh", "fail": "echo no; exit 3", "slow": "sleep 30", "tree": "sh tree.sh \#(tag)"}"#
        try Data("---\nverify: \"\(verify)\"\ndeploy: \(deploy)\n---\n".utf8).write(to: main.appendingPathComponent("about.md"))
    }
    func runner(container: Bool = false, timeout: TimeInterval = DeployCommands.timeout) -> DeployRunner {
        DeployRunner(url: ledger, approvals: approvals, timeout: timeout, isContainer: { _ in container })
    }
    func confirm(_ r: DeployRunner, _ names: [String] = ["prod", "fail", "slow", "tree"]) async {
        for t in DeployCommands.load(projectAt: main) where names.contains(t.name) { await r.approve(t, project: main) }
    }
    func until(_ done: () -> Bool) async { for _ in 0..<500 where !done() { try? await Task.sleep(for: .milliseconds(20)) } }

    @Test func confirmedDeployRunsAfterVerify() async throws {
        let r = runner()
        #expect(await r.start("prod", project: main)?.contains("не подтверждена") == true)
        #expect(await r.start("nope", project: main)?.contains("нет цели") == true)
        await confirm(r)
        var ended: Bool?
        #expect(await r.start("prod", project: main, onEnd: { ok, _ in ended = ok }) == nil)
        await until { ended != nil }
        #expect(ended == true && r.ledger.last(main, "prod")?.outcome == .succeeded)
        #expect(r.ledger.last(main, "prod")?.log.contains("deployed") == true)
        // The script changed: the person confirms again.
        try Data("echo other\n".utf8).write(to: main.appendingPathComponent("deploy.sh"))
        git(["commit", "-q", "-am", "other"])
        #expect(await r.start("prod", project: main)?.contains("изменились файлы") == true)
    }

    @Test func nonZeroExitIsFailure() async {
        let r = runner()
        await confirm(r)
        var ended: Bool?
        #expect(await r.start("fail", project: main, onEnd: { ok, _ in ended = ok }) == nil)
        await until { ended != nil }
        #expect(ended == false && r.ledger.last(main, "fail")?.outcome == .failed)
    }

    @Test func dirtyFolderRedVerifyAndContainerAreRefused() async throws {
        let r = runner()
        await confirm(r)
        try Data("x".utf8).write(to: main.appendingPathComponent("new.txt"))
        #expect(await r.start("prod", project: main)?.contains("незакоммичено") == true)
        try FileManager.default.removeItem(at: main.appendingPathComponent("new.txt"))

        let boxed = runner(container: true)
        #expect(await boxed.start("prod", project: main)?.contains("контейнер") == true)

        // about.md is the tracker's: changing it doesn't make the folder dirty.
        try about(verify: "false")
        var text = ""
        #expect(await r.start("prod", project: main, onEnd: { _, t in text = t }) == nil)
        await until { !text.isEmpty }
        #expect(text.contains("verify") && r.ledger.records.isEmpty)
    }

    @Test func secondDeployIsRefusedAndRestartWaits() async throws {
        let r = runner()
        await confirm(r)
        var ended: Bool?
        #expect(await r.start("slow", project: main, onEnd: { ok, _ in ended = ok }) == nil)
        #expect(await r.start("prod", project: main) == "деплой проекта уже идёт")
        await until { r.live.values.first?.pid != nil }
        let none = Terminals(tmux: Tmux(binary: "/nonexistent/tmux", socket: "/tmp/tt-deploy.sock"))
        let busy = RestartGate.busy(jobs: JobQueue(storeURL: dir.appendingPathComponent("q.json"), dangerMode: { DangerMode() }),
                                    terminals: none, servers: 0, deploys: r, chat: false)
        // Merges of other tests running in parallel are global (MergeToken): only this runner's part is checked.
        #expect(busy.filter { if case .merge = $0 { false } else { true } } == [.deploy("«slow» proj")])
        r.stop(main)
        await until { ended != nil }
        #expect(ended == false && r.ledger.last(main, "slow")?.outcome == .failed && r.busy.isEmpty)
    }

    @Test func restartInTheMiddleIsUnknownAndNotRepeated() async throws {
        var l = DeployLedger()
        l.begin(.init(project: DeployLedger.key(main), target: "prod", command: "sh deploy.sh", commit: "x", started: Date()))
        try l.save(ledger)
        let r = runner()
        await confirm(r)
        let last = try #require(r.ledger.last(main, "prod"))
        #expect(last.outcome == .unknown)
        #expect(await r.start("prod", project: main)?.contains("неизвестен") == true)
        // The other targets aren't held by it.
        var ended: Bool?
        #expect(await r.start("fail", project: main, onEnd: { ok, _ in ended = ok }) == nil)
        await until { ended != nil }
        try r.resolve(last.id, happened: true)
        #expect(r.ledger.last(main, "prod")?.outcome == .succeeded)
        #expect(runner().ledger.last(main, "prod")?.outcome == .succeeded)
    }

    @Test func stopKillsChildrenAndLiveLogIsRedacted() async throws {
        let r = runner()
        await confirm(r)
        var ended: Bool?
        #expect(await r.start("tree", project: main, onEnd: { ok, _ in ended = ok }) == nil)
        let pidFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tt-deploy-child-\(tag)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        await until { r.live.values.first?.log.contains(Redactor.mark) == true && FileManager.default.fileExists(atPath: pidFile.path) }
        let log = r.live.values.first?.log ?? ""
        #expect(log.contains(Redactor.mark) && !log.contains("supersecretvalue123"))
        await until { (try? String(contentsOf: pidFile, encoding: .utf8))?.isEmpty == false }
        let child = try #require(pid_t((try String(contentsOf: pidFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(child, 0) == 0)
        r.stop(main)
        await until { ended != nil }
        #expect(ended == false && r.ledger.last(main, "tree")?.outcome == .failed)
        #expect(r.ledger.last(main, "tree")?.log.contains("supersecretvalue123") == false)
        await until { kill(child, 0) != 0 }
        #expect(kill(child, 0) != 0)
    }

    @Test func timeoutEndsDeployAsFailure() async {
        let r = runner(timeout: 1)
        await confirm(r)
        var ended: Bool?
        #expect(await r.start("slow", project: main, onEnd: { ok, _ in ended = ok }) == nil)
        await until { ended != nil }
        #expect(ended == false && r.ledger.last(main, "slow")?.outcome == .failed && r.busy.isEmpty)
    }
}
