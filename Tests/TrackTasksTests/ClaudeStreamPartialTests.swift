import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

@MainActor @Suite("Частичные сообщения claude")
struct ClaudeStreamPartialTests {
    private func delta(_ t: String, parent: String = "null") -> String {
        #"{"type":"stream_event","parent_tool_use_id":\#(parent),"event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(t)"}}}"#
    }

    private let whole = #"{"type":"assistant","message":{"model":"m","content":[{"type":"text","text":"Привет, мир"}]}}"#

    private func read(_ lines: [String]) -> (deltas: [String], events: [AgentEvent]) {
        var deltas: [String] = [], events: [AgentEvent] = []
        let s = ClaudeStream(cwd: "/p")
        s.onDelta = { deltas.append($0) }
        s.onEvent = { events.append($0) }
        s.consume(Data((lines.joined(separator: "\n") + "\n").utf8))
        return (deltas, events)
    }

    @Test func piecesThenWholeMessage() {
        let r = read([delta("Привет"), delta(", мир"), whole])
        #expect(r.deltas == ["Привет", ", мир"])
        // The whole text is one event: the chat replaces the streamed one with it.
        #expect(r.events == [.text("Привет, мир")])
    }

    @Test func otherEventsAndSubagentsAreNotText() {
        let other = #"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"{"}}}"#
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{}}}"#
        let r = read([other, start, delta("x", parent: "\"toolu_1\""), delta("")])
        #expect(r.deltas.isEmpty && r.events.isEmpty)
    }

    @Test func stoppedInTheMiddle() {
        let r = read([delta("Начало отв"), #"{"broken"#])
        #expect(r.deltas == ["Начало отв"] && r.events.isEmpty)
    }

    @Test func flagIsOnlyForTheChat() {
        let o = ClaudeOptions(cwd: URL(fileURLWithPath: "/p"), prompt: "x", systemPrompt: "", model: "", allowedTools: [])
        #expect(!o.arguments.contains("--include-partial-messages"))
        var chat = o
        chat.partial = true
        #expect(chat.arguments.contains("--include-partial-messages"))
        #expect(!ClaudeOptions.oneShot(cwd: o.cwd, prompt: "x", model: .haiku).arguments.contains("--include-partial-messages"))
    }

    // MARK: The chat

    private func session() throws -> (ClaudeSession, URL) {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-partial-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let f = d.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        read init; read prompt
        echo '{"type":"system","subtype":"init","session_id":"s1","model":"m"}'
        echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Привет"}}}'
        echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":", мир"}}}'
        case "$prompt" in
          *cut*) exit 0 ;;
        esac
        echo '{"type":"assistant","session_id":"s1","uuid":"u1","message":{"model":"m","content":[{"type":"text","text":"Привет, мир"}]}}'
        echo '{"type":"result","session_id":"s1","is_error":false,"result":"ok"}'
        """
        try script.write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        let s = ClaudeSession(cwd: d, title: "т", systemPrompt: "x", historyRoot: d.appendingPathComponent("chats"),
                              executable: f.path) {
            let p = ClaudeProcess()
            p.sessions = AppSessions(url: d.appendingPathComponent("a.json"))
            p.chatSessions = AppSessions(url: d.appendingPathComponent("c.json"))
            return p
        }
        return (s, d)
    }

    private func wait(_ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }

    @Test func chatShowsAnswerOnceAndKeepsCutText() async throws {
        let (s, _) = try session()
        s.send("вопрос")
        try await wait { !s.isRunning }
        #expect(s.messages.filter { $0.role == .assistant }.map(\.text) == ["Привет, мир"])

        s.send("cut")
        try await wait { !s.isRunning }
        #expect(s.messages.filter { $0.role == .assistant }.map(\.text) == ["Привет, мир", "Привет, мир"])
    }
}
