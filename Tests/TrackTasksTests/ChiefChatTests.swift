import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// The dialogue of «Главный» in the side panel, with a stand-in for claude.
@MainActor @Suite("Главный: диалог в панели", .serialized)
struct ChiefChatTests {
    private static let script = #"""
    #!/bin/sh
    d=$(dirname "$0")
    n=$(($(cat "$d/count" 2>/dev/null || echo 0) + 1))
    echo $n > "$d/count"
    read init; read prompt
    echo "$*" | tr '\n' ' ' >> "$d/args"; echo >> "$d/args"
    printf '%s\n' "$prompt" >> "$d/prompts"
    echo '{"type":"system","subtype":"init","session_id":"s'$n'","model":"m","mcp_servers":[{"name":"tracktasks","status":"connected","source":"sdk"}]}'
    echo '{"type":"assistant","session_id":"s'$n'","uuid":"u'$n'","message":{"model":"m","content":[{"type":"text","text":"ответ '$n'"}]}}'
    echo '{"type":"result","session_id":"s'$n'","is_error":false,"result":"ok"}'
    """#

    let dir: URL
    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-chief-chat-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("claude")
        try Self.script.write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
    }

    private var root: URL { dir.appendingPathComponent("chief-chats") }

    private func chat() -> ChiefChat {
        let d = dir
        return ChiefChat(historyRoot: root, cwd: d.appendingPathComponent("chief"), executable: d.appendingPathComponent("claude").path,
                         makeProcess: {
                             let p = ClaudeProcess()
                             p.sessions = AppSessions(url: d.appendingPathComponent("a.json"))
                             p.chatSessions = AppSessions(url: d.appendingPathComponent("c.json"))
                             return p
                         }, channel: { ChiefChannel() })
    }

    private func lines(_ name: String) -> [String] {
        ((try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func wait(_ what: String, _ done: () -> Bool) async throws {
        // By the clock, not by a count of sleeps: under a full parallel run the stand-in claude starts slowly.
        let end = ContinuousClock.now + .seconds(60)
        while !done(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done(), "не дождались: \(what)")
    }

    @Test func oneDialogueAcrossProjectsAndRestart() async throws {
        let c = chat(), s = c.session
        #expect(s.profile == .chief && s.profile.commands.contains("new") == false)
        c.project = .init(name: "Альфа", path: "/p/alpha")
        s.send("слей готовое")
        try await wait("первый ответ") { !s.isRunning && s.messages.contains { $0.role == .assistant } }
        let first = try #require(s.messages.first { $0.role == .user })
        #expect(lines("prompts").last?.contains("id: \(first.id.uuidString)") == true)
        #expect(c.message(first.id.uuidString) == ChiefErrand.Message(id: first.id.uuidString, text: "слей готовое", typed: true))
        #expect(c.message(UUID().uuidString) == nil)
        // Another project open: the same dialogue, the same claude session, only the hint differs.
        let sid = s.sessionID
        c.project = .init(name: "Бета", path: "/p/beta")
        #expect(c.session === s && s.sessionID == sid && sid == "s1")
        s.send("и в Альфе тоже")
        try await wait("второй ответ") { !s.isRunning && s.messages.filter { $0.role == .assistant }.count == 2 }
        let args = lines("args")
        #expect(args.count == 2 && args[1].contains("--resume s1") && !args[0].contains("--resume"))
        #expect(args.allSatisfy { $0.contains("mcp__tracktasks") || $0.contains("tracktasks") })
        let prompts = lines("prompts").joined(separator: "\n")
        #expect(prompts.contains("«Альфа»") && prompts.contains("«Бета»"))
        // The new project and its path go into the next prompt, the old one doesn't.
        let second = try #require(lines("prompts").last)
        #expect(second.contains("«Бета» (/p/beta)") && !second.contains("Альфа»"))
        // After a restart: the same chat, its messages and its session.
        let again = chat()
        #expect(again.session.chatID == s.chatID && again.session.messages.count == s.messages.count)
        #expect(again.session.sessionID == "s2")
        #expect(again.message(first.id.uuidString)?.typed == true)
    }

    @Test func oldChatsStillOpenAndStayApart() throws {
        // Project chats as earlier versions wrote them: none of the optional fields.
        let project = dir.appendingPathComponent("proj"), chats = dir.appendingPathComponent("chats"), id = UUID(), older = UUID()
        func record(_ id: UUID, _ title: String, _ day: String, _ session: String, _ text: String) -> String {
            """
            {"id":"\(id.uuidString)","title":"\(title)","created":"2026-11-\(day)T10:00:00Z","updated":"2026-11-\(day)T10:00:00Z",
             "sessionID":"\(session)","totalCost":0.1,"messages":[{"id":"\(UUID().uuidString)","role":"user","text":"\(text)"}]}
            """
        }
        let folder = ChatHistory.dir(for: project, in: chats)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(record(id, "старый", "02", "old", "привет").utf8).write(to: folder.appendingPathComponent("\(id.uuidString).json"))
        try Data(record(older, "ещё старше", "01", "older", "давно").utf8).write(to: folder.appendingPathComponent("\(older.uuidString).json"))
        let s = ClaudeSession(cwd: project, title: "p", systemPrompt: "x", historyRoot: chats)
        #expect(s.chatID == id && s.sessionID == "old" && s.messages.map(\.text) == ["привет"])
        // «Старые чаты» of the panel: both are listed, the chosen one opens with its messages and its claude session.
        #expect(Set(s.history.map(\.id)) == [id, older])
        let r = try #require(s.history.first { $0.id == older })
        s.open(r)
        #expect(s.chatID == older && s.sessionID == "older" && s.messages.map(\.text) == ["давно"])
        // «Главный» keeps its own folder: neither sees the other's chats.
        #expect(Set([ChatHistory.root, ChatHistory.filesRoot, ChatHistory.chiefRoot]).count == 3)
        #expect(ChatHistory.allSessionIDs(roots: [chats]).contains("old"))
        #expect(chat().session.history.isEmpty)
    }

    @Test func quickActionGoesToChiefNotTyped() async throws {
        let c = chat(), s = c.session
        c.project = .init(name: "Альфа", path: "/p/alpha")
        c.ask(ClaudePrompts.suggest, label: "Предложи задачи")
        try await wait("ответ на кнопку") { !s.isRunning && s.messages.contains { $0.role == .assistant } }
        let m = try #require(s.messages.first { $0.role == .user })
        #expect(m.text == "Предложи задачи")
        // The button's label is not the person's typing: no push or deploy on its words.
        #expect(c.message(m.id.uuidString) == ChiefErrand.Message(id: m.id.uuidString, text: "Предложи задачи", typed: false))
        let prompt = try #require(lines("prompts").last)
        #expect(prompt.contains("id: \(m.id.uuidString)") && prompt.contains("edit_doc") && prompt.contains("«Альфа» (/p/alpha)"))
        #expect(lines("args").count == 1 && lines("args")[0].contains("tracktasks"))
    }

    @Test func staleAnswerDoesNothing() async throws {
        let errands = ChiefErrandStore(url: dir.appendingPathComponent("errands.json")), c = chat()
        let id = try errands.start(.init(id: "m1", text: "Сделай", typed: true), projects: [dir], criterion: "готово", limit: nil, session: nil)
        try errands.ask(id, "Слить в main?")
        let e1 = try #require(errands.errands[id])
        let shown = try #require(ChiefCards.asks(e1).first)
        // The question changed after it was shown: the old «Да» answers nothing.
        try errands.ask(id, "Удалить ветку на remote?")
        #expect(!c.answer(shown, .yes, errands: errands))
        #expect(c.session.messages.isEmpty && lines("prompts").isEmpty)
        // A choice the card doesn't offer.
        let e2 = try #require(errands.errands[id])
        let now = try #require(ChiefCards.asks(e2).first)
        #expect(!c.answer(now, .happened, errands: errands))
        // The current one is sent: the person's words are only the choice.
        #expect(c.answer(now, .no, errands: errands))
        try await wait("ответ кнопкой") { !c.session.isRunning && lines("prompts").count == 1 }
        #expect(c.session.messages.first { $0.role == .user }?.text == "Нет")
        #expect(lines("prompts")[0].contains("«Удалить ветку на remote?» — Нет"))
        let m = try #require(c.session.messages.first { $0.role == .user })
        #expect(c.message(m.id.uuidString)?.text == "Нет")
    }
}
