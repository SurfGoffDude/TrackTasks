import Foundation
import Testing
@testable import TrackTasksCore

@Suite("ChiefPolicy")
struct ChiefPolicyTests {
    typealias A = ChiefPolicy.Action

    /// Everything else is in favour.
    func facts(trusted: Bool = true, foreign: Bool = false) -> ChiefPolicy.Facts {
        .init(knownProject: true, ownRun: true, trusted: trusted, verifyApproved: true, foreign: foreign, scheduled: false, pipeline: false, ownWorktree: true,
              severalRepos: false, reviewOK: true, verifyPassed: true, commandConfirmed: true, request: .asked, permission: .once)
    }
    func kind(_ a: A, _ f: ChiefPolicy.Facts) -> String {
        switch ChiefPolicy.decide(a, f) { case .allow: "allow"; case .ask: "ask"; case .deny: "deny" }
    }

    /// trusted, trusted + foreign, not trusted, not trusted + foreign.
    static let table: [(A, [String])] = [
        (.read, ["allow", "allow", "allow", "allow"]),
        (.editTask, ["allow", "allow", "allow", "allow"]),
        (.errand, ["allow", "allow", "allow", "allow"]),
        (.enqueue, ["allow", "allow", "ask", "ask"]),
        (.cancelRun, ["allow", "allow", "allow", "allow"]),
        (.followUp, ["allow", "allow", "ask", "ask"]),
        (.approvePlan, ["allow", "ask", "ask", "ask"]),
        (.merge, ["allow", "ask", "ask", "ask"]),
        (.resolveConflict, ["allow", "allow", "ask", "ask"]),
        (.answerAgent, ["allow", "allow", "ask", "ask"]),
        (.startServer, ["allow", "allow", "ask", "ask"]),
        (.push, ["allow", "ask", "ask", "ask"]),
        (.deploy, ["allow", "ask", "ask", "ask"]),
        (.approvePermission, ["allow", "ask", "ask", "ask"]),
        (.forcePush, ["ask", "ask", "ask", "ask"]),
        (.deleteData, ["ask", "ask", "ask", "ask"]),
        (.deleteRemoteBranch, ["ask", "ask", "ask", "ask"]),
        (.deleteRemoteTag, ["ask", "ask", "ask", "ask"]),
        (.unknownCommand, ["ask", "ask", "ask", "ask"]),
        (.secrets, ["ask", "ask", "ask", "ask"]),
        (.payment, ["ask", "ask", "ask", "ask"]),
        (.changeRights, ["ask", "ask", "ask", "ask"]),
    ]

    @Test func everyAction() {
        #expect(Set(Self.table.map(\.0)) == Set(A.allCases) && Self.table.count == A.allCases.count)
        for (a, want) in Self.table {
            let got = [(true, false), (true, true), (false, false), (false, true)].map { kind(a, facts(trusted: $0.0, foreign: $0.1)) }
            #expect(got == want, "\(a)")
        }
    }

    @Test func unknownProjectAndForeignRun() {
        var f = facts(); f.knownProject = false
        for (a, want) in Self.table {
            #expect(kind(a, f) == (want == ["ask", "ask", "ask", "ask"] ? "ask" : "deny"), "\(a)")
        }
        f = facts(); f.ownRun = false
        #expect(kind(.cancelRun, f) == "ask" && kind(.enqueue, f) == "allow")
    }

    @Test func schedulesAndPipelines() {
        for change in [{ (f: inout ChiefPolicy.Facts) in f.scheduled = true }, { $0.pipeline = true }] {
            var f = facts()
            change(&f)
            #expect([A.merge, .push, .deploy, .approvePlan].map { kind($0, f) } == ["ask", "ask", "ask", "ask"])
            #expect([A.resolveConflict, .answerAgent, .startServer, .approvePermission].map { kind($0, f) } == ["allow", "allow", "allow", "allow"])
        }
    }

    @Test func mergeConditions() {
        var f = facts(); f.reviewOK = false; #expect(kind(.merge, f) == "deny")
        f = facts(); f.verifyPassed = false; #expect(kind(.merge, f) == "deny")
        f = facts(); f.ownWorktree = false; #expect(kind(.merge, f) == "deny")
        f = facts(); f.verifyApproved = false; #expect(kind(.merge, f) == "ask")
        f = facts(); f.severalRepos = true; #expect(kind(.merge, f) == "ask")
    }

    @Test func otherConditions() {
        var f = facts(); f.request = .notAsked("x")
        #expect(kind(.push, f) == "ask" && kind(.deploy, f) == "ask" && kind(.merge, f) == "allow")
        f = facts(); f.commandConfirmed = false
        #expect(kind(.deploy, f) == "ask" && kind(.startServer, f) == "ask" && kind(.push, f) == "allow")
        f = facts(); f.permission = .ask("x"); #expect(kind(.approvePermission, f) == "ask")
        f = facts(); f.ownWorktree = false
        #expect(kind(.approvePermission, f) == "ask" && kind(.resolveConflict, f) == "ask")
    }

    // MARK: Quote

    func ask(_ text: String, _ quote: String, _ action: ChiefRequest.Action = .push, typed: Bool = true, errand: String = "e1",
             project: String = "Alpha", current: String? = "Alpha", later: [ChiefRequest.Message] = []) -> Bool {
        let m = ChiefRequest.Message(id: "1", errand: "e1", text: text, typed: typed)
        return ChiefRequest.check(quote: quote, messageID: "1", errand: errand, messages: [m] + later, action: action,
                                  project: project, current: current, projects: ["Alpha", "Beta", "Alpha Server"]) == .asked
    }

    @Test func literalQuote() {
        #expect(ask("Слей и запушь", "запушь"))
        #expect(ask("Слей ветку. Запушь в main!", "Запушь в main"))
        #expect(ask("Задеплой, пожалуйста", "Задеплой", .deploy))
        #expect(ask("merge and push it", "push it"))
        #expect(ask("Не трогай тесты. Запушь.", "Запушь"))
        #expect(ask("Слей и\nзапушь", "запушь"))
    }

    @Test func inventedQuote() {
        #expect(!ask("Слей ветку", "запушь"))
        #expect(!ask("Слей и запушь", "слей и  запушь"))
        #expect(!ask("Слей и запушь", "Запушь"))
        #expect(!ask("Запушь", "") && !ask("Запушь", "  "))
        // A part of a word.
        #expect(!ask("Исправь pushed_at", "push") && !ask("Починить пушку", "пуш"))
    }

    @Test func otherMessage() {
        #expect(!ask("Запушь", "Запушь", errand: "e2"))
        #expect(!ask("Запушь", "Запушь", typed: false))
        let m = ChiefRequest.Message(id: "1", errand: "e1", text: "Запушь", typed: true)
        func check(_ id: String, _ list: [ChiefRequest.Message]) -> Bool {
            ChiefRequest.check(quote: "Запушь", messageID: id, errand: "e1", messages: list, action: .push, project: "Alpha", current: "Alpha", projects: []) == .asked
        }
        #expect(check("1", [m]) && !check("2", [m]) && !check("1", []) && !check("1", [m, m]))
    }

    @Test func negation() {
        #expect(!ask("не деплой", "не деплой", .deploy))
        #expect(!ask("не деплой", "деплой", .deploy))
        #expect(!ask("Не\nдеплой", "деплой", .deploy))
        #expect(!ask("Слей, но без push", "push") && !ask("Don’t push", "push") && !ask("do not push", "push"))
        #expect(!ask("Не пушь. Я сам сделаю push", "push"))
        #expect(!ask("Запушь. Хотя нет, подожди", "Запушь"))
        #expect(!ask("деплой, но только не сейчас", "деплой", .deploy))
        let stop = ChiefRequest.Message(id: "2", errand: "e1", text: "Стоп", typed: true)
        #expect(!ask("Запушь", "Запушь", later: [stop]))
        let log = ChiefRequest.Message(id: "2", errand: "e1", text: "not pushed", typed: false)
        #expect(ask("Запушь", "Запушь", later: [log]))
    }

    @Test func wordFromATask() {
        // The word is only in the task's text, which isn't a typed message.
        let task = ChiefRequest.Message(id: "t", errand: "e1", text: "Задеплой на прод", typed: false)
        let mine = ChiefRequest.Message(id: "1", errand: "e1", text: "Сделай задачу", typed: true)
        for id in ["t", "1"] {
            let v = ChiefRequest.check(quote: "Задеплой", messageID: id, errand: "e1", messages: [task, mine], action: .deploy,
                                       project: "Alpha", current: "Alpha", projects: [])
            #expect(v != .asked)
        }
        #expect(!ask("Вот задача:\n> Запушь в main", "Запушь в main"))
        #expect(!ask("Лог:\n```\npush\n```", "push"))
    }

    @Test func pushAndDeployApart() {
        #expect(!ask("Запушь", "Запушь", .deploy) && !ask("Задеплой", "Задеплой", .push))
    }

    @Test func questionsAndConditions() {
        #expect(!ask("Запушить?", "Запушить") && !ask("Надо ли пушить", "пушить") && !ask("Почему push упал", "push"))
        #expect(!ask("Запушь, если тесты зелёные", "Запушь"))
    }

    @Test func otherProject() {
        #expect(!ask("Запушь Beta", "Запушь") && ask("Запушь Beta", "Запушь", project: "Beta"))
        #expect(!ask("Запушь", "Запушь", project: "Beta") && !ask("Запушь", "Запушь", current: nil))
        #expect(!ask("Запушь Beta и Alpha", "Запушь"))
        #expect(!ask("Почини Beta. Запушь", "Запушь") && ask("Почини Beta. Запушь", "Запушь", project: "Beta"))
    }

    // MARK: Requests of agents

    func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-perm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d.appendingPathComponent("src"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: d.appendingPathComponent("out").path, withDestinationPath: "/usr")
        return d
    }
    func may(_ tool: String, _ title: String, _ wt: URL?, agent: AgentID = .claude, foreign: Bool = false, whole: Bool = true) -> Bool {
        ChiefPermission.check(agent: agent, AgentPermission(id: "1", tool: tool, title: title, isWhole: whole), worktree: wt, foreign: foreign) == .once
    }

    @Test func localCommandsAreAllowedOnce() throws {
        let wt = try temp()
        for c in ["npm test", "swift build -c release", "make", "ls -la src", "rm -rf src/old", "mkdir -p src/a && touch src/a/b.txt",
                  "git status", "git commit -m 'fix it'", "echo hi > src/a.txt", "swift test 2>&1 | tail -5", "cat \(wt.path)/src/a", "cd src && ls",
                  "grep -rn 'a*b' src", "python3 src/x.py"] {
            #expect(may("Bash", c, wt), "\(c)")
        }
    }

    @Test func theRestGoesToThePerson() throws {
        let wt = try temp()
        for c in ["git push", "git push --force", "/usr/bin/git push", "git -C . push", "git branch -D x", "git reset --hard", "git config a b", "gh release create v1",
                  "npm publish", "npm run deploy", "make deploy", "cargo publish", "docker push x", "vercel", "npm login",
                  "sudo ls", "SUDO ls", "ls; sudo ls", "ls\nsudo ls", "ls & sudo ls", "ls | sudo tee x", "A=1 ls",
                  "rm -rf /", "rm -rf ../x", "rm -rf ~", "rm -rf .", "rm -rf out/x", "rm -rf \(wt.path)", "rm -rf src/..", "cp src/a /tmp/x", "echo x > /tmp/x", "echo x >../x",
                  "tar cf --file=/tmp/x .", "cat .env", "cat src/.env.local", "cat ~/.ssh/id_rsa", "cat key.pem", "env", "security dump-keychain",
                  "sh -c 'ls'", "bash x.sh", "eval ls", "echo $(ls)", "echo `ls`", "echo \"$HOME\"", "ls *", "cat <<E", "ls \\", "'ls", "", "   ", "Bash",
                  "python3 -c 'x'", "node -e x", "python3", "find . -exec rm x", "xargs rm", "curl example.com", "ssh host", "open x", "osascript x",
                  "echo x > .git/hooks/pre-commit", "touch .claude/settings.json", "tt queue add x", "kill 1", "npx x", "Сеть: example.com"] {
            #expect(!may("Bash", c, wt), "\(c)")
        }
        #expect(!may("WebFetch", "WebFetch: https://a", wt) && !may("mcp__x__y", "mcp__x__y {}", wt))
    }

    @Test func files() throws {
        let wt = try temp(), p = wt.path
        #expect(may("Edit", "Edit: \(p)/src/a.swift", wt) && may("Write", "Write: \(p)/new/dir/a.swift", wt))
        for path in ["/etc/hosts", "\(p)/../x", "\(p)/out/x", "\(p)/.env", "\(p)/.git/hooks/x", "\(p)/.GIT/config", "\(p)/.claude/settings.json", "\(p)-2/a", "src/a", ""] {
            #expect(!may("Write", "Write: \(path)", wt), "\(path)")
        }
        #expect(!may("Read", "Read: /Users/x/.ssh/id_rsa", wt))
    }

    @Test func onlyOwnWorktreeOwnTextAndClaude() throws {
        let wt = try temp()
        #expect(may("Bash", "ls", wt))
        #expect(!may("Bash", "ls", nil) && !may("Bash", "ls", wt, whole: false) && !may("Bash", "ls", wt, foreign: true))
        #expect(!may("Bash", "ls", wt, agent: .codex) && !may("Bash", "ls", wt, agent: .acp) && !may("Bash", "ls", wt, agent: .ssh))
    }
}
