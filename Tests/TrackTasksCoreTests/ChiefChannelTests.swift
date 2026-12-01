import Foundation
import Testing
@testable import TrackTasksCore

@Suite("Канал «Главного»: протокол")
struct ChiefChannelTests {
    private struct Boom: LocalizedError { var errorDescription: String? { "нет доступа" } }

    private let channel = ChiefChannel(tools: [
        .ping,
        ChiefTool(name: "boom", description: "") { _ in throw Boom() },
        ChiefTool(name: "echo", description: "") { String(decoding: $0, as: UTF8.self) },
    ])

    private func ask(_ s: String, ready: Bool = true) async throws -> (ChiefChannel.Reply, [String: Any]) {
        let r = await channel.handle(Data(s.utf8), ready: ready)
        let o = try r.response.map { try #require(JSONSerialization.jsonObject(with: $0) as? [String: Any]) } ?? [:]
        return (r, o)
    }

    private func code(_ o: [String: Any]) -> Int? { (o["error"] as? [String: Any])?["code"] as? Int }

    private func call(_ name: String, _ args: String = "{}") async throws -> [String: Any] {
        try await ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(args),"_meta":{"progressToken":2}}}"#).1
    }

    private func text(_ o: [String: Any]) -> (String?, Bool?) {
        let r = o["result"] as? [String: Any]
        return ((r?["content"] as? [[String: Any]])?.first?["text"] as? String, r?["isError"] as? Bool)
    }

    @Test func handshake() async throws {
        // As 2.1.325 sends it.
        let (r, o) = try await ask(#"{"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"claude-code","version":"2.1.325"}},"jsonrpc":"2.0","id":0}"#, ready: false)
        #expect(r.ready && r.refused == nil && o["id"] as? Int == 0)
        #expect((o["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-11-25")
    }

    @Test func unknownVersionIsRefused() async throws {
        let (r, o) = try await ask(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2099-01-01"}}"#, ready: false)
        #expect(!r.ready && r.refused == "2099-01-01" && code(o) == -32602)
        let data = (o["error"] as? [String: Any])?["data"] as? [String: Any]
        #expect(data?["supported"] as? [String] == ChiefChannel.versions)
        let (none, _) = try await ask(#"{"jsonrpc":"2.0","id":0,"method":"initialize"}"#, ready: false)
        #expect(!none.ready && none.refused == "")
    }

    @Test func toolsNeedTheHandshake() async throws {
        for m in ["tools/list", "tools/call"] {
            let (_, o) = try await ask(#"{"jsonrpc":"2.0","id":1,"method":"\#(m)","params":{"name":"ping"}}"#, ready: false)
            #expect(code(o) == -32600)
        }
    }

    @Test func list() async throws {
        let (_, o) = try await ask(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let tools = try #require((o["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.compactMap { $0["name"] as? String } == ["ping", "boom", "echo"])
        #expect(tools.allSatisfy { ($0["inputSchema"] as? [String: Any])?["type"] as? String == "object" })
        #expect(ChiefChannel().allowedTools == ["mcp__tracktasks__ping"])
    }

    @Test func calls() async throws {
        #expect(text(try await call("ping")) == ("pong", false))
        #expect(text(try await call("boom")) == ("нет доступа", true))
        #expect(text(try await call("echo", #"{"a":1}"#)) == (#"{"a":1}"#, false))
        #expect(code(try await call("Bash")) == -32602)
        #expect(code(try await call("ping", "[1]")) == -32602)
    }

    @Test func pingMethodAndUnknownMethod() async throws {
        #expect(try await ask(#"{"jsonrpc":"2.0","id":"a","method":"ping"}"#).1["id"] as? String == "a")
        #expect(code(try await ask(#"{"jsonrpc":"2.0","id":1,"method":"resources/list"}"#).1) == -32601)
    }

    @Test func notificationsAndBrokenMessages() async throws {
        #expect(try await ask(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#).0.response == nil)
        #expect(code(try await ask("{oops").1) == -32700)
        #expect(code(try await ask("").1) == -32700)
        for s in ["[]", "1", #"{"id":1,"method":"ping"}"#, #"{"jsonrpc":"2.0","id":[1],"method":"ping"}"#, #"{"jsonrpc":"2.0","id":1}"#] {
            #expect(code(try await ask(s).1) == -32600)
        }
    }
}
