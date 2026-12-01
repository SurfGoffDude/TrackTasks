import Foundation
import Testing
@testable import TrackTasksCore

@Suite("FilesMCP: форма подключения")
struct FilesMCPDraftTests {
    @Test func formGivesARecordOfTheChosenFolders() throws {
        let secrets = FilesMCP.MemorySecrets()
        var d = FilesMCP.Draft(name: "mail", command: #"npx -y "@x/mail mcp" --dir '/a b'"#,
                               fields: [.init(key: "TOKEN", value: "S3CRET"), .init(key: "MODE", value: "x", secret: false), .init()],
                               folders: ["/tmp/a"])
        let (s, replaced) = try d.server(secrets: secrets)
        #expect(replaced)
        #expect(s.kind == .stdio(command: "npx", args: ["-y", "@x/mail mcp", "--dir", "/a b"]))
        #expect(s.env == ["TOKEN": .secret(d.account("TOKEN")), "MODE": .text("x")] && s.folders == .only(["/tmp/a"]))
        #expect(secrets.secret(d.account("TOKEN")) == "S3CRET" && !String(describing: s).contains("S3CRET"))
        // Back to the form: the command reads the same.
        #expect(FilesMCP.Draft.words(FilesMCP.Draft(s).command) == ["npx", "-y", "@x/mail mcp", "--dir", "/a b"])

        d.name = "bad name"
        #expect(throws: FilesMCP.Note.self) { try d.server(secrets: secrets) }
        #expect(throws: FilesMCP.Note.self) { try FilesMCP.Draft(name: "web", isHTTP: true, url: "ftp://x").server(secrets: secrets) }
        #expect(throws: FilesMCP.Note.self) { try FilesMCP.Draft(name: "m", fields: [.init(key: "K")]).server(secrets: secrets) }
    }

    @Test func savedSecretIsNotReadBackAndCanBeReplaced() throws {
        let secrets = FilesMCP.MemorySecrets()
        let first = FilesMCP.Draft(name: "web", isHTTP: true, url: "https://h/mcp", fields: [.init(key: "Authorization", value: "Bearer OLD")])
        let s = try first.server(secrets: secrets).server
        // The form of the saved record: no value, only «сохранено».
        var again = FilesMCP.Draft(s)
        #expect(again.fields.count == 1 && again.fields[0].value.isEmpty && again.fields[0].saved && again.fields[0].secret)
        #expect(!String(describing: again).contains("OLD"))
        // Saved without a new value: the old one stays, nothing is replaced.
        let kept = try again.server(among: [s], secrets: secrets)
        #expect(!kept.replaced && kept.server == s)
        #expect(try FilesMCP.entry(s, secrets: secrets).headers == ["Authorization": "Bearer OLD"])
        // A new value replaces it.
        again.fields[0].value = "Bearer NEW"
        let new = try again.server(among: [s], secrets: secrets)
        #expect(new.replaced && new.server.fingerprint == s.fingerprint)
        #expect(try FilesMCP.entry(new.server, secrets: secrets).headers == ["Authorization": "Bearer NEW"])
        // A removed secret is to be dropped from the Keychain.
        again.fields = []
        let bare = try again.server(among: [s], secrets: secrets).server
        #expect(FilesMCP.dropped(s, bare) == [first.account("Authorization")] && FilesMCP.dropped(s, nil).count == 1)
    }

    @Test func revokedAlwaysIsAskedAgain() {
        let mail = FilesMCP.Server(name: "mail", kind: .stdio(command: "m", args: []))
        var l = FilesMCP.List(servers: [mail])
        l.allowAlways("mcp__mail__peek")
        l.allowAlways("mcp__mail__list")
        #expect(l.always(of: mail) == ["peek", "list"])
        l.revoke(mail.id, tool: "peek")
        #expect(!l.isAlways("mcp__mail__peek") && l.isAlways("mcp__mail__list"))
        l.revoke(mail.id, tool: "list")
        #expect(l.alwaysAllowed.isEmpty)
    }

    @Test func stateShowsTheReason() {
        var s = FilesMCP.Server(name: "mail", kind: .http(url: "https://h"))
        #expect(FilesMCP.state(s, checked: [:], failed: [:]) == .unchecked)
        #expect(FilesMCP.state(s, checked: [s.fingerprint: [.init(name: "a", readOnly: true)]], failed: [:]) == .ok(tools: 1))
        let failed = FilesMCP.state(s, checked: [:], failed: [s.fingerprint: "не ответил за 5 с"])
        #expect(failed == .failed("не ответил за 5 с") && failed.text == "не отвечает: не ответил за 5 с")
        s.enabled = false
        #expect(FilesMCP.state(s, checked: [:], failed: [s.fingerprint: "x"]) == .off)
    }

    @Test func callIsNamedInPlainWords() {
        let l = FilesMCP.List(servers: [.init(name: "mail", kind: .http(url: "https://h"))])
        let c = FilesMCP.call("mcp__mail__send", title: #"mcp__mail__send {"body":"Привет","to":["a@b"]}"#, in: l)
        #expect(c == FilesMCP.Call(server: "mail", tool: "send", sent: ["body: Привет", #"to: ["a@b"]"#]))
        #expect(FilesMCP.call("mcp__mail__peek", title: "mcp__mail__peek {}", in: l)?.sent == [])
        #expect(FilesMCP.call("mcp__mail__peek", title: #"mcp__mail__peek {"a":"обре"#, in: l)?.sent == [#"{"a":"обре"#])
        #expect(FilesMCP.call("Bash", title: "ls", in: l) == nil)
    }
}
