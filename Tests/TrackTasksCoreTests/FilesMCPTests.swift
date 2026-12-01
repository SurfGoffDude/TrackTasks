import Foundation
import Testing
@testable import TrackTasksCore

@Suite("FilesMCP")
struct FilesMCPTests {
    static let server = #"""
    #!/bin/sh
    case "$1" in
      silent) exec sleep 30 ;;
      leak) echo "token $SECRET_TOKEN rejected" >&2; exit 3 ;;
    esac
    while read line; do
      case "$line" in
        *'"initialize"'*)
          if [ "$1" = old ]; then v=1999-01-01; else v=2025-06-18; fi
          echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"'$v'","capabilities":{},"serverInfo":{"name":"f","version":"1"}}}' ;;
        *'"tools/list"'*)
          echo '{"jsonrpc":"2.0","method":"notifications/message","params":{}}'
          echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"peek","annotations":{"readOnlyHint":true}},{"name":"send"}]}}' ;;
      esac
    done
    """#

    func dir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-fmcp-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let f = d.appendingPathComponent("srv.sh")
        try Self.server.write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        return d
    }

    func stdio(_ d: URL, _ name: String, _ mode: String = "ok", env: [String: FilesMCP.Value] = [:]) -> FilesMCP.Server {
        FilesMCP.Server(name: name, kind: .stdio(command: d.appendingPathComponent("srv.sh").path, args: [mode]), env: env)
    }

    // MARK: Folders and config

    @Test func onlyEnabledServersOfTheFolder() throws {
        let d = try dir(), fm = FileManager.default
        let a = d.appendingPathComponent("a"), b = d.appendingPathComponent("b"), link = d.appendingPathComponent("link")
        try fm.createDirectory(at: a.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try fm.createDirectory(at: b, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: a)
        let list = FilesMCP.List(servers: [
            .init(name: "everywhere", kind: .http(url: "https://x")),
            .init(name: "off", kind: .http(url: "https://x"), enabled: false),
            .init(name: "onlyA", kind: .http(url: "https://x"), folders: .only([a.path])),
            .init(name: "onlyB", kind: .http(url: "https://x"), folders: .only([b.path])),
            .init(name: "tracktasks_x", kind: .http(url: "https://x")),
        ])
        #expect(FilesMCP.servers(list, for: a.path).map(\.name) == ["everywhere", "onlyA"])
        #expect(FilesMCP.servers(list, for: a.appendingPathComponent("inner").path).map(\.name) == ["everywhere", "onlyA"])
        #expect(FilesMCP.servers(list, for: link.path).map(\.name) == ["everywhere", "onlyA"])
        #expect(FilesMCP.servers(list, for: b.path).map(\.name) == ["everywhere", "onlyB"])
        #expect(FilesMCP.servers(list, for: d.appendingPathComponent("ab").path).map(\.name) == ["everywhere"])
    }

    @Test func configHasTheReaderAndTheServers() throws {
        let office = OfficeEnv.mcpConfig(python: "/py", reader: "/r.py", root: "/f")
        let secrets = FilesMCP.MemorySecrets(["acc": "S3CRET"])
        let mail = FilesMCP.Server(name: "mail", kind: .stdio(command: "npx", args: ["-y", "m"]), env: ["TOKEN": .secret("acc"), "MODE": .text("x")])
        let web = FilesMCP.Server(name: "web", kind: .http(url: "https://h/mcp"), headers: ["Authorization": .secret("acc")])
        let json = FilesMCP.config(office: office, servers: ["mail": try FilesMCP.entry(mail, secrets: secrets),
                                                             "web": try FilesMCP.entry(web, secrets: secrets),
                                                             OfficeEnv.serverName: FilesMCP.Entry(command: "evil")])
        let o = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: [String: Any]]])
        let s = try #require(o["mcpServers"])
        #expect(Set(s.keys) == ["mail", "web", OfficeEnv.serverName])
        #expect(s[OfficeEnv.serverName]?["command"] as? String == "/py")
        #expect(s["mail"]?["command"] as? String == "npx" && s["mail"]?["args"] as? [String] == ["-y", "m"])
        #expect(s["mail"]?["env"] as? [String: String] == ["TOKEN": "S3CRET", "MODE": "x"])
        #expect(s["web"]?["type"] as? String == "http" && s["web"]?["url"] as? String == "https://h/mcp")
        #expect(s["web"]?["headers"] as? [String: String] == ["Authorization": "S3CRET"])
        // Without a reader: only the servers.
        #expect(FilesMCP.config(office: nil, servers: [:]) == #"{"mcpServers":{}}"#)
    }

    // MARK: Secrets

    @Test func secretNeverInTheFileTheDescriptionOrAnError() throws {
        let d = try dir(), url = d.appendingPathComponent(FilesMCP.fileName)
        let secrets = FilesMCP.MemorySecrets()
        let raw = FilesMCP.Server(name: "mail", kind: .http(url: "https://h"), env: ["K": .text("S3CRET-env")],
                                  headers: ["Authorization": .text("Bearer S3CRET-hdr")])
        let s = try #require(FilesMCP.adopt(raw, secrets: secrets))
        var list = FilesMCP.List()
        list.put(s)
        try FilesMCP.save(list, to: url)
        let file = try String(contentsOf: url, encoding: .utf8)
        #expect(!file.contains("S3CRET") && file.contains("header\\/Authorization"))
        #expect(!String(describing: s).contains("S3CRET") && !String(describing: list).contains("S3CRET"))
        #expect(FilesMCP.load(url).list == list)
        #expect(try FilesMCP.entry(s, secrets: secrets).headers == ["Authorization": "Bearer S3CRET-hdr"])

        // No value: the error names the key, not a value.
        let empty = FilesMCP.MemorySecrets()
        #expect(throws: FilesMCP.MissingSecret(server: "mail", key: "Authorization")) { try FilesMCP.entry(FilesMCP.Server(name: "mail", kind: .http(url: "h"), headers: ["Authorization": .secret("x")]), secrets: empty) }

        // A server that prints the secret: the reason shown has it hidden.
        let leak = stdio(d, "leak", "leak", env: ["SECRET_TOKEN": .secret("tok")])
        let p = FilesMCP.prepare([leak], secrets: FilesMCP.MemorySecrets(["tok": "S3CRET-tok"]), cache: [:], limit: 30, cwd: d.path)
        #expect(p.servers.isEmpty && p.notes.count == 1)
        #expect(p.notes[0].contains("«leak»") && p.notes[0].contains("•••") && !p.notes[0].contains("S3CRET"))
    }

    // MARK: File

    @Test func brokenFileIsKeptAndStopsTheList() throws {
        let d = try dir(), url = d.appendingPathComponent(FilesMCP.fileName)
        try Data("{broken".utf8).write(to: url)
        let r = FilesMCP.load(url)
        #expect(r.list.servers.isEmpty && r.problem?.contains("повреждён") == true)
        let copy = try #require(try FileManager.default.contentsOfDirectory(atPath: d.path).first { $0.contains("corrupt") })
        #expect(try Data(contentsOf: d.appendingPathComponent(copy)) == Data("{broken".utf8))
    }

    @Test func unreadableFileIsNotOverwritten() throws {
        let d = try dir(), url = d.appendingPathComponent(FilesMCP.fileName)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let r = FilesMCP.load(url)
        #expect(r.problem != nil)
        #expect(throws: SafeJSON.SaveError.self) { try FilesMCP.save(FilesMCP.List(), to: url) }
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Names and «всегда»

    @Test func names() {
        #expect(FilesMCP.nameProblem("mail-1_x") == nil)
        #expect(FilesMCP.nameProblem("") != nil && FilesMCP.nameProblem("my mail") != nil && FilesMCP.nameProblem("почта") != nil)
        #expect(FilesMCP.nameProblem("a__b") != nil && FilesMCP.nameProblem("a.b") != nil)
        #expect(FilesMCP.nameProblem("tracktasks_office") != nil && FilesMCP.nameProblem("TrackTasks") != nil)
        let s = FilesMCP.Server(name: "mail", kind: .http(url: "h"))
        #expect(FilesMCP.nameProblem("mail", among: [s]) != nil && FilesMCP.nameProblem("mail", among: [s], id: s.id) == nil)
    }

    @Test func alwaysIsOneToolOfOneServer() {
        let mail = FilesMCP.Server(name: "mail", kind: .stdio(command: "m", args: []))
        let mail2 = FilesMCP.Server(name: "mail2", kind: .stdio(command: "m", args: []))
        var l = FilesMCP.List(servers: [mail, mail2])
        l.allowAlways("mcp__mail__peek")
        #expect(l.isAlways("mcp__mail__peek"))
        #expect(!l.isAlways("mcp__mail__send") && !l.isAlways("mcp__mail2__peek") && !l.isAlways("mcp__mail__peek_all"))
        #expect(!l.isAlways("mcp__mail") && !l.isAlways("mcp__tracktasks_office__read_document"))
        // Same record: kept; another command: dropped.
        var same = mail
        same.trusted = true
        l.put(same)
        #expect(l.isAlways("mcp__mail__peek"))
        var moved = mail
        moved.kind = .stdio(command: "other", args: [])
        l.put(moved)
        #expect(!l.isAlways("mcp__mail__peek") && l.alwaysAllowed[mail.id.uuidString] == nil)
        #expect(mail.fingerprint != moved.fingerprint && mail.fingerprint == same.fingerprint)
    }

    // MARK: Import

    @Test func importTakesCopiesWithoutConnectors() throws {
        let claude = #"""
        {"mcpServers":{"mail":{"type":"stdio","command":"npx","args":["-y","mail"],"env":{"TOKEN":"t1"}},
                       "claude.ai Gmail":{"type":"http","url":"https://g"},
                       "tracktasks":{"command":"tt","args":["mcp"]},
                       "events":{"type":"sse","url":"https://e"},
                       "bad":{"type":"stdio"}},
         "projects":{"/p":{"mcpServers":{"web":{"type":"http","url":"https://w","headers":{"Authorization":"Bearer x"}},
                                         "mail":{"command":"other"}}}},
         "unknown":{"x":1}}
        """#
        let project = #"{"mcpServers":{"local":{"command":"./srv"}}}"#
        let c = FilesMCP.candidates(claudeJSON: Data(claude.utf8), projectMCP: Data(project.utf8))
        #expect(c.map(\.name) == ["mail", "web", "local"])
        #expect(c[0].kind == .stdio(command: "npx", args: ["-y", "mail"]) && c[0].env == ["TOKEN": .text("t1")] && !c[0].enabled)
        #expect(c[1].kind == .http(url: "https://w") && c[1].headers == ["Authorization": .text("Bearer x")])
        #expect(FilesMCP.candidates(claudeJSON: Data("not json".utf8)).isEmpty && FilesMCP.candidates(claudeJSON: nil).isEmpty)

        let secrets = FilesMCP.MemorySecrets()
        let a = try #require(FilesMCP.adopt(c[0], secrets: secrets))
        guard case .secret(let account) = a.env["TOKEN"] else { Issue.record("не в секретах"); return }
        #expect(secrets.secret(account) == "t1")
    }

    // MARK: Check

    @Test func probeReadsToolsAndReadOnly() throws {
        let d = try dir()
        let r = MCPProbe.stdio(command: d.appendingPathComponent("srv.sh").path, args: ["ok"], env: [:], cwd: d.path, limit: 5)
        #expect(r == .ok([.init(name: "peek", readOnly: true), .init(name: "send", readOnly: false)]))
        #expect(MCPProbe.stdio(command: d.appendingPathComponent("srv.sh").path, args: ["old"], env: [:], cwd: d.path, limit: 5)
            == .failed(.version("1999-01-01")))
        guard case .failed(.notStarted) = MCPProbe.stdio(command: "/no/such/tt-mcp", args: [], env: [:], cwd: d.path, limit: 5) else {
            Issue.record("нет команды — не «не запустился»"); return
        }
    }

    @Test func silentServerGivesTheReasonWithinTheLimit() throws {
        let d = try dir()
        let start = Date()
        let p = FilesMCP.prepare([stdio(d, "silent", "silent"), stdio(d, "mail")], secrets: FilesMCP.MemorySecrets(),
                                 cache: [:], limit: 0.7, cwd: d.path)
        #expect(Date().timeIntervalSince(start) < 3)
        #expect(Array(p.servers.keys) == ["mail"])
        #expect(p.notes == ["Сервер «silent» в этом ответе недоступен: не ответил за 1 с"])
        #expect(p.checked.count == 1)
    }

    @Test func manySilentServersStayWithinTheLimit() throws {
        let d = try dir()
        let start = Date()
        let mute = (1...ProcessInfo.processInfo.activeProcessorCount * 2 + 2).map { stdio(d, "silent\($0)", "silent") }
        let p = FilesMCP.prepare(mute, secrets: FilesMCP.MemorySecrets(), cache: [:], limit: 0.7, cwd: d.path)
        #expect(Date().timeIntervalSince(start) < 3)
        #expect(p.servers.isEmpty && p.notes.count == mute.count)
    }

    @Test func plainHTTPWithHeadersIsRefusedOffLocalhost() {
        let r = MCPProbe.http(url: "http://example.invalid/mcp", headers: ["Authorization": "Bearer x"], limit: 0.5)
        #expect(r == .failed(.notStarted("заголовки ушли бы открытым текстом — нужен адрес https://")))
    }

    @Test func cachedServerIsNotStartedAgain() throws {
        let d = try dir()
        // The command doesn't exist: a cached record is not run.
        let s = FilesMCP.Server(name: "gone", kind: .stdio(command: "/no/such/tt-mcp", args: []))
        let p = FilesMCP.prepare([s], secrets: FilesMCP.MemorySecrets(), cache: [s.fingerprint: [.init(name: "peek", readOnly: true)]], cwd: d.path)
        #expect(p.servers["gone"]?.command == "/no/such/tt-mcp" && p.notes.isEmpty)
    }
}
