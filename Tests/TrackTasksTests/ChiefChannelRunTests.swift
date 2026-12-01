import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

@MainActor @Suite("Канал «Главного»: запуск")
struct ChiefChannelRunTests {
    private struct Boom: LocalizedError { var errorDescription: String? { "нет доступа" } }

    /// What the handlers did.
    private actor Seen {
        var started = 0, finished = 0
        func start() { started += 1 }
        func finish() { finished += 1 }
    }

    // Messages as 2.1.325 sends them (docs/decisions/glavnyj-kanal.md).
    nonisolated private static func mcp(_ rid: String, _ message: String, server: String = "tracktasks") -> String {
        #"{"type":"control_request","request_id":"\#(rid)","request":{"subtype":"mcp_message","server_name":"\#(server)","message":\#(message)}}"#
    }
    nonisolated private static func hello(_ v: String = "2025-11-25") -> String {
        mcp("h", #"{"method":"initialize","params":{"protocolVersion":"\#(v)","capabilities":{},"clientInfo":{"name":"claude-code","version":"2.1.325"}},"jsonrpc":"2.0","id":0}"#)
    }
    nonisolated private static func call(_ rid: String, _ name: String, id: Int = 2) -> String {
        mcp(rid, #"{"method":"tools/call","params":{"name":"\#(name)","arguments":{},"_meta":{"progressToken":2}},"jsonrpc":"2.0","id":\#(id)}"#)
    }
    nonisolated private static let initialized = mcp("n", #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
    nonisolated private static func initLine(_ status: String = "connected") -> String {
        #"{"type":"system","subtype":"init","session_id":"s1","model":"m","tools":["mcp__tracktasks__ping"],"mcp_servers":[{"name":"tracktasks","status":"\#(status)","source":"sdk"}]}"#
    }
    nonisolated private static let result = #"{"type":"result","session_id":"s1","is_error":false,"result":"ok"}"#

    @MainActor private final class Run {
        let dir: URL
        let process = ClaudeProcess()
        var notices: [String] = []
        var stats: ClaudeRunStats?
        init(_ dir: URL) { self.dir = dir }
        /// What the fake claude read after the prompt, up to the end of its input.
        func answers() throws -> [[String: Any]] {
            try String(contentsOf: dir.appendingPathComponent("in"), encoding: .utf8).split(separator: "\n")
                .compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        func answer(_ rid: String) throws -> [String: Any]? {
            try answers().compactMap { $0["response"] as? [String: Any] }.first { $0["request_id"] as? String == rid }
        }
        func mcp(_ rid: String) throws -> [String: Any]? {
            (try answer(rid)?["response"] as? [String: Any])?["mcp_response"] as? [String: Any]
        }
    }

    /// `script`: lines of sh after the opening messages. `say` prints a message, `get` reads one answer into `in`.
    private func start(_ script: [String], channel: ChiefChannel = ChiefChannel(), options: ((URL) -> ClaudeOptions)? = nil) throws -> Run {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-chief-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let f = d.appendingPathComponent("claude"), log = d.appendingPathComponent("in").path
        let head = "#!/bin/sh\nsay() { printf '%s\\n' \"$1\"; }\nget() { read -r l; printf '%s\\n' \"$l\" >> '\(log)'; }\n: > '\(log)'\nread -r init; read -r prompt\n"
        try (head + script.joined(separator: "\n") + "\n").write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        let r = Run(d)
        r.process.sessions = AppSessions(url: d.appendingPathComponent("a.json"))
        r.process.onEvent = { [unowned r] in if case .notice(let t) = $0 { r.notices.append(t) } }
        r.process.onExit = { [unowned r] in r.stats = $0 }
        let o = try options?(d) ?? ClaudeOptions.chief(prompt: "x", systemPrompt: "", model: "", channel: channel, cwd: d)
        try r.process.start(o, executable: f.path)
        return r
    }

    private func say(_ s: String) -> String { "say '\(s)'" }
    /// Reads to the end of input: hangs unless the app closes it.
    private let rest = "cat >> \"$(dirname \"$0\")/in\""

    private func wait(_ done: () async throws -> Bool) async throws {
        for _ in 0..<1000 {
            if try await done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timeout")
    }

    private var tools: [ChiefTool] { [.ping, ChiefTool(name: "boom", description: "") { _ in throw Boom() }] }

    @Test func resultErrorAndUnknownName() async throws {
        let r = try start([say(Self.hello()), "get", say(Self.initialized), "get",
                           say(Self.mcp("l", #"{"method":"tools/list","jsonrpc":"2.0","id":1}"#)), "get", say(Self.initLine()),
                           say(Self.call("c1", "ping")), "get", say(Self.call("c2", "boom", id: 3)), "get",
                           say(Self.call("c3", "Bash", id: 4)), "get",
                           say(Self.mcp("x", #"{"method":"tools/list","jsonrpc":"2.0","id":5}"#, server: "other")), "get",
                           say(Self.mcp("bad", "7")), "get",
                           say(Self.result), rest], channel: ChiefChannel(tools: tools))
        try await wait { r.stats != nil }
        func content(_ rid: String) throws -> (String?, Bool?) {
            let x = try r.mcp(rid)?["result"] as? [String: Any]
            return ((x?["content"] as? [[String: Any]])?.first?["text"] as? String, x?["isError"] as? Bool)
        }
        #expect(try content("c1") == ("pong", false))
        #expect(try content("c2") == ("нет доступа", true))
        #expect((try r.mcp("c3")?["error"] as? [String: Any])?["message"] as? String == "unknown tool: Bash")
        #expect(try r.answer("n")?["subtype"] as? String == "success")
        #expect(try r.answer("x")?["error"] as? String == "unsupported")
        #expect((try r.mcp("bad")?["error"] as? [String: Any])?["code"] as? Int == -32700)
        #expect(r.stats?.gotResult == true && r.stats?.exitCode == 0 && r.notices.isEmpty)
    }

    @Test func callNextToResultIsAnsweredBeforeInputCloses() async throws {
        let slow = ChiefTool(name: "slow", description: "") { _ in
            try await Task.sleep(for: .milliseconds(200))
            return "done"
        }
        let r = try start([say(Self.hello()), "get", say(Self.initLine()), say(Self.call("c", "slow")), say(Self.result), rest],
                          channel: ChiefChannel(tools: [slow]))
        try await wait { r.stats != nil }
        #expect(try r.mcp("c")?["result"] != nil)
    }

    @Test func stuckCallIsAnsweredByTheLimit() async throws {
        let stuck = ChiefTool(name: "stuck", description: "") { _ in
            // Ignores cancellation.
            await withCheckedContinuation { c in DispatchQueue.global().asyncAfter(deadline: .now() + 3) { c.resume() } }
            return "late"
        }
        let r = try start([say(Self.hello()), "get", say(Self.initLine()), say(Self.call("c", "stuck")), "get", say(Self.result), rest],
                          channel: ChiefChannel(tools: [stuck], timeout: .milliseconds(200)))
        try await wait { r.stats != nil }
        #expect((try r.mcp("c")?["result"] as? [String: Any])?["isError"] as? Bool == true)
        #expect(try r.answers().count == 2)
    }

    @Test(arguments: [#"{"type":"control_cancel_request","request_id":"c"}"#,
                      ChiefChannelRunTests.mcp("k", #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2,"reason":"x"}}"#)])
    func cancelledCallIsDropped(cancel: String) async throws {
        let long = ChiefTool(name: "long", description: "") { _ in
            try await Task.sleep(for: .seconds(60))
            return "late"
        }
        let r = try start([say(Self.hello()), "get", say(Self.initLine()), say(Self.call("c", "long")), say(cancel), say(Self.result), rest],
                          channel: ChiefChannel(tools: [long]))
        try await wait { r.stats != nil }
        #expect(r.stats?.gotResult == true)
        #expect(try r.answer("c") == nil)
    }

    @Test func stopDropsTheCall() async throws {
        let seen = Seen()
        let long = ChiefTool(name: "long", description: "") { _ in
            await seen.start()
            try await Task.sleep(for: .seconds(60))
            await seen.finish()
            return "late"
        }
        let r = try start([say(Self.hello()), "get", say(Self.initLine()), say(Self.call("c", "long")), "exec sleep 30"],
                          channel: ChiefChannel(tools: [long]))
        try await wait { await seen.started == 1 }
        r.process.stop()
        try await wait { r.stats != nil }
        #expect(r.stats?.stopped == true)
        #expect(await seen.finished == 0)
    }

    @Test func callAfterStopIsNotCarriedOut() async throws {
        let seen = Seen()
        let t = ChiefTool(name: "ping", description: "") { _ in await seen.start(); return "x" }
        let s = ClaudeStream(channel: ChiefChannel(tools: [t]))
        var sent: [[String: Any]] = []
        s.onSend = { sent.append($0) }
        s.consume(Data((Self.hello() + "\n").utf8))
        try await wait { sent.count == 1 }
        s.closeChannel()
        s.consume(Data((Self.call("c", "ping") + "\n").utf8))
        #expect((sent.last?["response"] as? [String: Any])?["error"] as? String == "unsupported")
        try await Task.sleep(for: .milliseconds(50))
        #expect(await seen.started == 0)
    }

    // MARK: Refusal

    @Test func unknownVersionIsSeen() async throws {
        let again = Self.hello("2099-01-01")
        let r = try start([say(again), "get", say(again), "get", say(Self.initLine("failed")), say(Self.result), rest])
        try await wait { r.stats != nil }
        #expect(r.notices.count == 1)
        #expect(r.notices.first?.contains("2099-01-01") == true && r.notices.first?.contains("2025-11-25") == true)
        #expect((try r.mcp("h")?["error"] as? [String: Any])?["code"] as? Int == -32602)
    }

    @Test(arguments: [#"{"type":"system","subtype":"init","mcp_servers":[]}"#, ChiefChannelRunTests.initLine("failed"),
                      ChiefChannelRunTests.initLine("pending")])
    func noConnectionIsSeen(line: String) async throws {
        let r = try start([say(line), say(Self.result), rest])
        try await wait { r.stats != nil }
        #expect(r.notices.count == 1)
    }

    // MARK: Only «Главный» has it

    @Test func profile() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-chief-" + UUID().uuidString)
        var o = try ClaudeOptions.chief(prompt: "x", systemPrompt: "s", model: "haiku", cwd: d)
        #expect(FileManager.default.fileExists(atPath: d.path))
        let a = o.arguments
        #expect(a == ClaudeArgs.chief(ChiefChannel(), systemPrompt: "s", model: "haiku"))
        // The other options can't widen it.
        o.permissionMode = .bypass
        o.allowedTools = ClaudeTools.coding
        o.tools = nil
        o.isolated = false
        o.addDirs = [URL(fileURLWithPath: "/p")]
        #expect(o.arguments == a)
    }

    @Test func queueChatAndOneShotHaveNoChannel() {
        var all = [ClaudeOptions.oneShot(cwd: URL(fileURLWithPath: "/p"), prompt: "x", model: .haiku)]
        for access in [AgentAccess.planning, .coding, .answer] {
            for isolated in [false, true] {
                var q = AgentRequest(cwd: URL(fileURLWithPath: "/p"), prompt: "x", systemPrompt: "", model: "", access: access)
                q.isolated = isolated
                all.append(ClaudeOptions(q))
            }
        }
        // As ClaudeSession builds them.
        for p in [ChatProfile.code, .files] {
            all.append(ClaudeOptions(cwd: URL(fileURLWithPath: "/p"), prompt: "x", systemPrompt: "", model: "",
                                     allowedTools: p.allowedTools, tools: p.tools, restricted: p.restricted))
        }
        for o in all {
            #expect(o.channel == nil)
            #expect(!o.arguments.contains { $0.contains("tracktasks") || $0.contains(#""sdk""#) })
        }
        #expect(ClaudeStream.opening(prompt: "x").allSatisfy { ($0["request"] as? [String: Any])?["sdkMcpServers"] == nil })
    }

    @Test func otherRunsRefuseMCPMessages() async throws {
        let r = try start([say(Self.hello()), "get", say(Self.call("c", "ping")), "get", say(Self.result), rest], options: { d in
            ClaudeOptions(AgentRequest(cwd: d, prompt: "x", systemPrompt: "", model: "", access: .coding))
        })
        try await wait { r.stats != nil }
        for rid in ["h", "c"] { #expect(try r.answer(rid)?["error"] as? String == "unsupported") }
        #expect(r.notices.isEmpty)
    }
}
