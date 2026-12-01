import Foundation
import Testing
@testable import TrackTasksCore

@Suite("DeployCommands")
struct DeployCommandsTests {
    let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-deploy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("scripts"), withIntermediateDirectories: true)
    }

    func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: dir.appendingPathComponent(path)) }

    @Test func parse() {
        #expect(DeployCommands.parse(["deploy": " ./deploy.sh "]) == [DeployTarget(name: "default", command: "./deploy.sh")])
        #expect(DeployCommands.parse([:]).isEmpty && DeployCommands.parse(["deploy": "  "]).isEmpty)
        let named = DeployCommands.parse(["deploy": #"{"staging": "./deploy.sh staging", "prod": "make deploy", "bad": ""}"#])
        #expect(named.map(\.name) == ["prod", "staging"])
        #expect(named.first?.command == "make deploy")
    }

    @Test func namedFiles() throws {
        try write("deploy.sh", "echo hi\n")
        try write("scripts/up.sh", "echo up\n")
        try write("Makefile", "deploy:\n")
        try write("package.json", "{}")
        #expect(DeployCommands.namedFiles("./deploy.sh prod && scripts/up.sh --env=x", in: dir) == ["deploy.sh", "scripts/up.sh"])
        #expect(DeployCommands.namedFiles("make deploy", in: dir) == ["Makefile"])
        #expect(DeployCommands.namedFiles("npm run deploy", in: dir) == ["package.json"])
        // Outside the folder, folders, missing files.
        #expect(DeployCommands.namedFiles("../x.sh /etc/hosts scripts missing.sh ~/x", in: dir).isEmpty)
    }

    // MARK: Confirmation

    @Test func newSameChangedCommandAndChangedScript() throws {
        try write("deploy.sh", "echo one\n")
        let t = DeployTarget(name: "prod", command: "./deploy.sh")
        func files() -> [String: String] { DeployCommands.fingerprint(DeployCommands.namedFiles(t.command, in: dir), in: dir) }
        var a = DeployApprovals()
        #expect(a.status(t, project: dir, files: files()) == .new)
        a.approve(t, project: dir, files: files())
        #expect(a.status(t, project: dir, files: files()) == .confirmed)
        // Another target of the same project isn't confirmed by it.
        #expect(a.status(DeployTarget(name: "staging", command: "./deploy.sh"), project: dir, files: files()) == .new)
        #expect(a.status(DeployTarget(name: "prod", command: "./deploy.sh --force"), project: dir, files: files()) == .commandChanged)
        try write("deploy.sh", "echo two\n")
        #expect(a.status(t, project: dir, files: files()) == .filesChanged(["deploy.sh"]))
        a.approve(t, project: dir, files: files())
        #expect(a.status(t, project: dir, files: files()) == .confirmed)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("deploy.sh"))
        #expect(a.status(t, project: dir, files: files()) == .filesChanged(["deploy.sh"]))
    }

    // MARK: Gate

    func facts(_ change: (inout DeployGate.Facts) -> Void = { _ in }) -> DeployGate.Facts {
        var f = DeployGate.Facts(status: .confirmed, container: false, dirty: [], operation: nil, commit: "abc", verify: "swift test",
                                 verifyPassed: true, running: false, unknown: false)
        change(&f)
        return f
    }

    @Test func gate() {
        #expect(DeployGate.check(facts()) == .allow)
        #expect(DeployGate.check(facts { $0.verifyPassed = nil }) == .needsVerify)
        let refused: [(String, DeployGate.Facts)] = [
            ("грязная папка", facts { $0.dirty = ["a.swift"] }),
            ("красная verify", facts { $0.verifyPassed = false }),
            ("идущее слияние", facts { $0.operation = "merge" }),
            ("второй деплой", facts { $0.running = true }),
            ("исход неизвестен", facts { $0.unknown = true }),
            ("контейнер", facts { $0.container = true }),
            ("не подтверждена", facts { $0.status = .new }),
            ("изменился скрипт", facts { $0.status = .filesChanged(["deploy.sh"]) }),
            ("без verify", facts { $0.verify = "" }),
            ("без git", facts { $0.commit = "" }),
        ]
        for (name, f) in refused {
            guard case .refuse = DeployGate.check(f) else { Issue.record("\(name): не отказ"); continue }
        }
        // Even with a red check a second deploy is refused for being second.
        #expect(DeployGate.check(facts { $0.running = true; $0.verifyPassed = nil }) == .refuse("деплой проекта уже идёт"))
    }

    // MARK: Ledger

    @Test func startedBeforeRestartIsUnknownAndNotRepeated() throws {
        let url = dir.appendingPathComponent("deploys.json"), now = Date()
        var l = DeployLedger()
        let r = DeployLedger.Record(project: DeployLedger.key(dir), target: "prod", command: "./deploy.sh", commit: "abc", started: now)
        l.begin(r)
        try l.save(url)
        var after = DeployLedger.load(url).ledger
        #expect(after.last(dir, "prod")?.outcome == .unknown && after.isUnknown(dir, "prod"))
        // A late end of the lost run changes nothing.
        after.finish(r.id, ok: true, log: "", now: now)
        #expect(after.isUnknown(dir, "prod"))
        after.resolve(r.id, happened: false, now: now)
        #expect(after.last(dir, "prod")?.outcome == .failed && !after.isUnknown(dir, "prod"))
    }

    @Test func verifyIsForTheCommit() {
        var l = DeployLedger()
        #expect(l.verifyPassed(dir, commit: "a", command: "t") == nil)
        l.passed(dir, commit: "a", command: "t")
        #expect(l.verifyPassed(dir, commit: "a", command: "t") == true)
        #expect(l.verifyPassed(dir, commit: "b", command: "t") == nil && l.verifyPassed(dir, commit: "a", command: "u") == nil)
    }
}
