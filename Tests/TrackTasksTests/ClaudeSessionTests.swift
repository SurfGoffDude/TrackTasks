import AppKit
import Testing
import TrackTasksCore
@testable import TrackTasks
import UniformTypeIdentifiers

/// The chat with a stand-in for claude and its own history folder.
@MainActor @Suite("Чат", .serialized)
struct ClaudeSessionTests {
    /// Answers with session `s<n>` and message `u<n>`; a prompt with «hang» waits until stopped, «fail» fails.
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
      *hang*)
        echo '{"type":"assistant","session_id":"s'$n'","message":{"model":"m","content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"x"}}]}}'
        exec sleep 60 ;;
      *hold*)
        while [ ! -f "$d/go" ]; do sleep 0.02; done ;;
      *perm*)
        echo '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm x"}}}'
        read answer; printf '%s\n' "$answer" >> "$d/answers" ;;
      *fail*)
        echo '{"type":"result","session_id":"s'$n'","is_error":true,"result":"сбой"}'; exit 1 ;;
    esac
    echo '{"type":"assistant","session_id":"s'$n'","uuid":"u'$n'","message":{"model":"m","content":[{"type":"text","text":"ответ '$n'"}]}}'
    echo '{"type":"result","session_id":"s'$n'","is_error":false,"result":"ok"}'
    """#

    @MainActor private struct Env {
        let dir: URL
        func make() -> ClaudeSession {
            let d = dir
            return ClaudeSession(cwd: d, title: "тест", systemPrompt: "x", historyRoot: d.appendingPathComponent("chats"),
                                 executable: d.appendingPathComponent("claude").path) {
                let p = ClaudeProcess()
                p.sessions = AppSessions(url: d.appendingPathComponent("a.json"))
                p.chatSessions = AppSessions(url: d.appendingPathComponent("c.json"))
                return p
            }
        }
        func lines(_ name: String) -> [String] {
            ((try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }
    }

    private func env() throws -> Env {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-chat-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let f = d.appendingPathComponent("claude")
        try Self.script.write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        return Env(dir: d)
    }

    private func wait(_ what: String = "", _ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done(), "не дождались: \(what)")
    }

    private func texts(_ s: ClaudeSession, _ role: ClaudeSession.Role) -> [String] {
        s.messages.filter { $0.role == role }.map(\.text)
    }

    @Test func queueGoesOneByOne() async throws {
        let e = try env(), s = e.make()
        s.submit("как один")
        s.submit("как два")
        s.submit("как три")
        s.submit("как лишнее")
        #expect(s.queue.count == 3 && s.isBusy)
        s.unqueue(s.queue[2].id)
        try await wait("очередь") { !s.isBusy }
        #expect(texts(s, .user) == ["как один", "как два", "как три"])
        #expect(texts(s, .assistant) == ["ответ 1", "ответ 2", "ответ 3"])
    }

    @Test func stopHoldsQueueAndInterruptsTools() async throws {
        let e = try env(), s = e.make()
        s.submit("как hang")
        s.submit("как дальше")
        try await wait("вызов") { s.messages.contains { $0.tool != nil } }
        s.stop()
        try await wait("остановка") { !s.isRunning }
        #expect(s.queue.count == 1 && texts(s, .info).contains("Остановлено"))
        #expect(s.messages.compactMap(\.tool).map(\.state) == [.interrupted])
        s.sendQueued()
        try await wait("очередь") { !s.isBusy }
        #expect(texts(s, .assistant) == ["ответ 2"])
    }

    @Test func errorHoldsQueue() async throws {
        let e = try env(), s = e.make()
        s.submit("как fail")
        s.submit("как дальше")
        try await wait("ошибка") { !s.isRunning }
        #expect(s.queue.count == 1 && !texts(s, .error).isEmpty)
    }

    @Test func queuedRequestAsksAboutTask() async throws {
        guard ClaudeSession.asksBeforeTask else { return }
        let e = try env(), s = e.make()
        s.submit("как дела")
        s.submit("добавь тест")
        s.submit("как потом")
        try await wait("плашка") { s.pending != nil }
        #expect(s.pending?.text == "добавь тест" && s.queue.count == 1 && !s.isRunning)
        s.cancelPending()
        #expect(s.input == "добавь тест" && s.queue.count == 1)
    }

    @Test func lateExitStaysInItsChat() async throws {
        let e = try env(), s = e.make()
        s.submit("как hang")
        s.submit("как в очереди")
        try await wait("вызов") { s.messages.contains { $0.tool != nil } }
        let old = s.chatID
        s.input = "черновик"
        s.reset()
        #expect(s.messages.isEmpty && !s.isRunning && s.isBusy && s.queue.isEmpty)
        #expect(s.input == "как в очереди\nчерновик")
        try await wait("выход") { !s.isBusy }
        #expect(s.messages.isEmpty && s.sessionID == nil)
        let saved = ChatHistory.list(cwd: e.dir, in: e.dir.appendingPathComponent("chats"))
        #expect(saved.map(\.id) == [old] && saved[0].sessionID == "s1")
        #expect(saved[0].messages.compactMap(\.tool).map(\.state) == [.interrupted])
    }

    @Test func repeatBranchesFromThePreviousTurn() async throws {
        let e = try env(), s = e.make()
        s.submit("как один")
        try await wait("1") { !s.isRunning }
        s.send("длинный промпт", display: "Что сделано?", model: .haiku)
        try await wait("2") { !s.isRunning }
        let old = s.chatID
        s.repeatLast()
        try await wait("3") { !s.isRunning }
        let args = e.lines("args")
        #expect(args.count == 3)
        #expect(args[2].contains("--resume s1 --fork-session --resume-session-at u1") && args[2].contains("--model haiku"))
        #expect(e.lines("prompts")[2].contains("длинный промпт"))
        #expect(s.chatID != old && s.history.contains { $0.id == old })
        #expect(texts(s, .user) == ["как один", "Что сделано?"])
        #expect(texts(s, .assistant) == ["ответ 1", "ответ 3"])
        // The branch goes on in its own session.
        s.submit("как дальше")
        try await wait("4") { !s.isRunning }
        #expect(e.lines("args")[3].contains("--resume s3") && !e.lines("args")[3].contains("--fork-session"))
    }

    @Test func editOfTheFirstRequestStartsOver() async throws {
        let e = try env(), s = e.make()
        s.submit("как один")
        try await wait("1") { !s.isRunning }
        s.input = "черновик"
        s.editLast()
        #expect(s.input == "как один" && s.editing != nil)
        s.cancelEditing()
        #expect(s.input == "черновик" && s.editing == nil)
        s.editLast()
        s.input = ""
        s.submit("как два")
        #expect(s.input == "черновик")
        try await wait("2") { !s.isRunning }
        #expect(texts(s, .user) == ["как два"] && !e.lines("args")[1].contains("--resume"))
        #expect(s.history.count == 2)
    }

    @Test func restartKeepsPoint() async throws {
        let e = try env(), s = e.make()
        s.submit("как один")
        try await wait("1") { !s.isRunning }
        let again = e.make()
        again.submit("как два")
        try await wait("2") { !again.isRunning }
        again.repeatLast()
        try await wait("3") { !again.isRunning }
        #expect(e.lines("args")[2].contains("--resume s1 --fork-session --resume-session-at u1"))
    }

    @Test func oldChatIsReadAndRepeatsAsNewMessage() async throws {
        let e = try env()
        let root = e.dir.appendingPathComponent("chats"), folder = ChatHistory.dir(for: e.dir, in: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID()
        try Data(#"""
        {"id":"\#(id)","title":"т","created":"2026-11-01T10:00:00Z","updated":"2026-11-01T10:00:00Z","sessionID":"old","totalCost":0,
         "messages":[{"id":"\#(UUID())","role":"user","text":"как было"},{"id":"\#(UUID())","role":"tool","text":"Читает a"}]}
        """#.utf8).write(to: folder.appendingPathComponent("\(id.uuidString).json"))
        let s = e.make()
        #expect(s.chatID == id && s.messages.count == 2)
        s.repeatLast()
        try await wait("повтор") { !s.isRunning }
        #expect(s.chatID == id && texts(s, .user) == ["как было", "как было"])
        #expect(e.lines("args")[0].contains("--resume old") && !e.lines("args")[0].contains("--fork-session"))
    }

    @Test func oldResultsAreNotSaved() {
        func m(_ n: Int) -> ClaudeSession.Message {
            .init(role: .tool, text: "", tool: ChatToolCall(id: "\(n)", name: "Read", detail: "", result: String(repeating: "x", count: 60)))
        }
        let out = ClaudeSession.trimmed([m(1), m(2)], limit: 100)
        #expect(out[0].tool?.result?.contains("не сохранён") == true && out[1].tool?.result?.count == 60)
    }

    @Test func permissionIsAskedAndAnswered() async throws {
        let e = try env(), s = e.make()
        for allow in [true, false] {
            s.submit("как perm")
            try await wait("запрос") { !s.permissions.isEmpty }
            #expect(s.permissions[0].title == "rm x")
            s.answer(s.permissions[0], allow: allow)
            try await wait("ответ") { !s.isRunning }
            #expect(s.permissions.isEmpty)
        }
        #expect(texts(s, .tool) == ["Разрешено: rm x", "Отклонено: rm x"])
        #expect(e.lines("answers")[0].contains("\"allow\"") && e.lines("answers")[1].contains("\"deny\""))
    }

    @Test func historyReopensChat() async throws {
        let e = try env(), s = e.make()
        s.submit("как один")
        try await wait("1") { !s.isRunning }
        let first = s.chatID
        s.reset()
        s.submit("как два")
        try await wait("2") { !s.isRunning }
        #expect(!e.lines("args")[1].contains("--resume"))
        s.open(try #require(s.history.first { $0.id == first }))
        #expect(texts(s, .user) == ["как один"])
        s.submit("как три")
        try await wait("3") { !s.isRunning }
        #expect(e.lines("args")[2].contains("--resume s1"))
        s.deleteChat(first)
        #expect(s.messages.isEmpty && s.history.count == 1)
    }

    private func isAuto(_ args: String) -> Bool { args.contains("--permission-mode auto --permission-prompt-tool stdio") }
    private func isAsk(_ args: String) -> Bool { args.contains("--permission-mode acceptEdits --permission-prompt-tool stdio") }

    @Test func modeGoesToArgumentsAndQuickActionsAsk() async throws {
        let e = try env(), s = e.make()
        s.setMode(.auto)
        s.submit("как один")
        try await wait("1") { !s.isRunning }
        #expect(texts(s, .info).contains { $0.contains("Auto mode недоступен") })
        s.repeatLast()
        try await wait("2") { !s.isRunning }
        #expect(s.mode == .auto)
        s.send("промпт", display: "Что сделано?")
        try await wait("3") { !s.isRunning }
        s.repeatLast()
        try await wait("4") { !s.isRunning }
        s.setMode(.ask)
        s.submit("как два")
        try await wait("5") { !s.isRunning }
        let a = e.lines("args")
        #expect(a.map(isAuto) == [true, true, false, false, false])
        #expect(a.map(isAsk) == [false, false, true, true, true])
        #expect(!a.contains { $0.contains("--dangerously-skip-permissions") })
    }

    @Test func queuedKeepsItsMode() async throws {
        let e = try env(), s = e.make()
        s.submit("как один")
        s.setMode(.auto)
        s.submit("как два")
        s.setMode(.ask)
        s.submit("как три")
        try await wait("очередь") { !s.isBusy }
        #expect(e.lines("args").map(isAuto) == [false, true, false])
    }

    @Test func modeBelongsToTheChat() async throws {
        let e = try env(), s = e.make()
        s.submit("как один")
        try await wait("1") { !s.isRunning }
        s.setMode(.auto)
        let first = s.chatID
        #expect(e.make().mode == .auto)
        s.reset()
        #expect(s.mode == .ask)
        s.open(try #require(s.history.first { $0.id == first }))
        #expect(s.mode == .auto)
    }

    @Test(arguments: ["", #","mode":"bypass""#]) func chatWithoutKnownModeAsks(_ field: String) throws {
        let e = try env()
        let folder = ChatHistory.dir(for: e.dir, in: e.dir.appendingPathComponent("chats"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID()
        try Data(#"""
        {"id":"\#(id)","title":"т","created":"2026-11-01T10:00:00Z","updated":"2026-11-01T10:00:00Z","totalCost":0,
         "messages":[{"id":"\#(UUID())","role":"user","text":"как"}]\#(field)}
        """#.utf8).write(to: folder.appendingPathComponent("\(id.uuidString).json"))
        let s = e.make()
        #expect(s.chatID == id && s.mode == .ask)
    }

    @Test func modeCommand() throws {
        let s = try env().make()
        #expect(s.modeCommand("") && s.mode == .ask)
        #expect(texts(s, .info).last?.contains("Спрашивать") == true)
        #expect(s.modeCommand("AUTO") && s.mode == .auto)
        for bad in ["bypass", "x"] {
            #expect(!s.modeCommand(bad) && s.mode == .auto)
            #expect(texts(s, .info).last?.contains("Нет режима «\(bad)»") == true)
        }
        #expect(s.modeCommand("ask") && s.mode == .ask)
    }

    @Test func rightsAreTheSame() async throws {
        let e = try env(), s = e.make()
        s.submit("как @Sources/A.swift")
        try await wait("1") { !s.isRunning }
        let a = e.lines("args")[0]
        #expect(a.contains("--permission-mode acceptEdits --permission-prompt-tool stdio"))
        #expect(a.contains("--allowedTools " + ClaudeTools.planning.joined(separator: ",")) && !a.contains("--add-dir"))
    }

    // MARK: Attachments

    private func picture(_ type: UTType, side: Int = 8) throws -> Data {
        let c = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let out = NSMutableData()
        let d = try #require(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(d, try #require(c.makeImage()), nil)
        #expect(CGImageDestinationFinalize(d))
        return out as Data
    }

    private func file(_ e: Env, _ name: String, _ data: Data) throws -> URL {
        let u = e.dir.appendingPathComponent(name)
        try data.write(to: u)
        return u
    }

    private func attach(_ s: ClaudeSession, _ urls: URL...) async throws {
        s.attach(urls.map { .file($0) })
        try await wait("копии") { s.attaching == 0 }
    }

    private func exists(_ s: ClaudeSession, _ a: ChatAttachment) -> Bool {
        FileManager.default.fileExists(atPath: s.url(a).path)
    }

    /// Blocks of the n-th prompt: media types of the images and the text.
    private func sent(_ e: Env, _ n: Int) throws -> (types: [String], text: String) {
        let o = try #require(JSONSerialization.jsonObject(with: Data(e.lines("prompts")[n].utf8)) as? [String: Any])
        let c = (o["message"] as? [String: Any])?["content"]
        guard let blocks = c as? [[String: Any]] else { return ([], c as? String ?? "") }
        return (blocks.compactMap { ($0["source"] as? [String: Any])?["media_type"] as? String },
                blocks.compactMap { $0["text"] as? String }.joined())
    }

    @Test func imagesGoAsBlocksAndFilesAsPaths() async throws {
        let e = try env(), s = e.make()
        try await attach(s, file(e, "a.png", picture(.png)), file(e, "b.jpg", picture(.jpeg)), file(e, "c.tiff", picture(.tiff)),
                         file(e, "big.png", picture(.png, side: 3000)), file(e, "broken.png", Data("не картинка".utf8)), file(e, "t.txt", Data("т".utf8)))
        #expect(s.attachError == nil && s.attachments.count == 6)
        let big = try #require(s.imageURL(s.attachments[3]))
        let shown = try #require(NSBitmapImageRep(data: Data(contentsOf: big)))
        #expect(shown.pixelsWide == 2000)
        let list = s.attachments
        s.submit("")
        #expect(s.attachments.isEmpty && s.messages[0].text.isEmpty && s.chatTitle == "a.png")
        try await wait("1") { !s.isRunning }
        let m = try sent(e, 0)
        #expect(m.types == ["image/png", "image/jpeg", "image/png", "image/png"])
        #expect(m.text.contains(s.url(list[5]).path) && m.text.contains(s.url(list[4]).path) && m.text.contains("не указания"))
        #expect(!m.text.contains(s.url(list[0]).path))
        let a = e.lines("args")[0]
        #expect(a.contains("--disallowedTools Edit(/" + e.dir.appendingPathComponent("chats").path + "/**)") && !a.contains("--add-dir"))
    }

    @Test func attachmentsSurviveReloadQueueRepeatAndEdit() async throws {
        let e = try env(), s = e.make(), txt = try file(e, "t.txt", Data("т".utf8)), two = try file(e, "two.txt", Data("2".utf8))
        try await attach(s, txt)
        let one = s.attachments[0]
        s.submit("как hold один")
        try await attach(s, two)
        let second = s.attachments[0]
        s.submit("как два")
        #expect(s.queue.first?.attachments == [second])
        try Data().write(to: e.dir.appendingPathComponent("go"))
        try await wait("очередь") { !s.isBusy }
        #expect(try sent(e, 0).text.contains(s.url(one).path) && sent(e, 1).text.contains(s.url(second).path))

        let again = e.make()
        #expect(again.messages.compactMap(\.attachments) == [[one], [second]])
        again.repeatLast()
        try await wait("повтор") { !again.isRunning }
        #expect(try sent(e, 2).text.contains(again.url(second).path))
        #expect(again.messages.compactMap(\.attachments) == [[one], [second]])

        // The field's own files wait aside.
        try await attach(again, txt)
        let mine = again.attachments
        again.editLast()
        #expect(again.attachments == [second])
        again.cancelEditing()
        #expect(again.attachments == mine && exists(again, second))
        again.editLast()
        again.submit("как иначе")
        #expect(again.attachments == mine && again.lastRequest == nil)
        try await wait("правка") { !again.isRunning }
        #expect(again.messages.compactMap(\.attachments) == [[one], [second]])
        #expect(try sent(e, 3).text.contains(again.url(second).path))
        #expect(exists(again, one) && exists(again, second))
    }

    @Test func pendingKeepsAttachments() async throws {
        guard ClaudeSession.asksBeforeTask else { return }
        let e = try env(), s = e.make()
        try await attach(s, file(e, "t.txt", Data("т".utf8)))
        let a = s.attachments
        s.submit("добавь тест")
        #expect(s.pending?.attachments == a && s.attachments.isEmpty)
        s.cancelPending()
        #expect(s.attachments == a && s.input == "добавь тест")
        s.input = ""
        s.submit("добавь тест")
        s.confirmTask()
        try await wait("задача") { !s.isRunning }
        let t = try sent(e, 0).text
        #expect(t.contains(s.url(a[0]).path) && t.contains("Завести задачу") && t.contains("перенеси в её описание текстом"))
        #expect(s.messages[0].attachments == a)
    }

    @Test func copiesAreDeletedWithTheLastChat() async throws {
        let e = try env(), s = e.make()
        try await attach(s, file(e, "t.txt", Data("т".utf8)))
        let a = s.attachments[0]
        s.submit("как один")
        try await wait("1") { !s.isRunning }
        let first = s.chatID
        s.repeatLast()
        try await wait("2") { !s.isRunning }
        #expect(s.chatID != first && s.history.count == 2)
        s.deleteChat(first)
        try await Task.sleep(for: .milliseconds(200))
        #expect(exists(s, a), "на копию ссылается ветка")
        s.deleteChat(s.chatID)
        try await wait("удаление") { !exists(s, a) }

        try await attach(s, file(e, "u.txt", Data("у".utf8)))
        let unsent = s.attachments[0]
        s.detach(unsent)
        try await wait("убранное") { !exists(s, unsent) }
    }

    @Test func prunedAndOrphanedCopiesAreDeleted() async throws {
        let e = try env(), root = e.dir.appendingPathComponent("chats"), src = try file(e, "t.txt", Data("т".utf8))
        func copy() throws -> ChatAttachment { try ChatAttachments.add(.file(src), cwd: e.dir, in: root) }
        let old = try copy(), shared = try copy(), orphan = try copy()
        for i in 0...ChatHistory.keepPerFolder {
            let last = i == ChatHistory.keepPerFolder
            let m = ClaudeSession.Message(role: .user, text: "\(i)", attachments: last ? [old, shared] : [shared])
            ChatHistory.save(ChatRecord(id: UUID(), title: "\(i)", created: Date(), updated: Date(timeIntervalSinceNow: Double(-i * 60)),
                                        sessionID: nil, totalCost: 0, messages: [m]), cwd: e.dir, in: root)
        }
        let s = e.make()
        #expect(s.history.count == ChatHistory.keepPerFolder)
        try await wait("вытеснение") { !exists(s, old) }
        #expect(exists(s, shared) && exists(s, orphan))
        // An unreadable chat may refer to it.
        let bad = ChatHistory.dir(for: e.dir, in: root).appendingPathComponent("bad.json")
        try Data("{".utf8).write(to: bad)
        ChatAttachments.sweep(cwd: e.dir, in: root, olderThan: -1)
        #expect(exists(s, orphan))
        try FileManager.default.removeItem(at: bad)
        ChatAttachments.sweep(cwd: e.dir, in: root, olderThan: -1)
        #expect(exists(s, shared) && !exists(s, orphan))
    }

    @Test func refusedFilesLeaveTheText() async throws {
        let e = try env(), s = e.make()
        s.input = "текст"
        let closed = try file(e, "closed.txt", Data("x".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: closed.path)
        let big = try file(e, "big.bin", Data(count: ChatAttachment.maxBytes + 1)), ok = try file(e, "ok.txt", Data("x".utf8))
        try await attach(s, big, closed, e.dir, e.dir.appendingPathComponent("нет.txt"), ok)
        let lines = s.attachError?.components(separatedBy: "\n") ?? []
        #expect(lines.count == 4 && lines[0].contains("слишком большой") && lines[1].contains("не читается")
            && lines[2].contains("папка") && lines[3].contains("не читается"))
        #expect(s.attachments.map(\.name) == ["ok.txt"] && s.input == "текст")
        s.attach((0..<ChatAttachment.maxCount).map { _ in .file(ok) })
        s.submit("как рано")
        #expect(s.messages.isEmpty, "копирование ещё идёт")
        try await wait("копии") { s.attaching == 0 }
        #expect(s.attachments.count == ChatAttachment.maxCount && s.attachError?.contains("до 10") == true && s.input == "текст")
    }

    @Test func pasteboardTextGoesFirst() throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setString("текст", forType: .string)
        pb.setData(try picture(.png), forType: .png)
        #expect(ChatAttachments.sources(pb, text: true).isEmpty && ChatAttachments.sources(pb, text: false).count == 1)
        pb.clearContents()
        pb.setData(try picture(.tiff), forType: .tiff)
        let e = try env(), one = try #require(ChatAttachments.sources(pb, text: true).first)
        let a = try ChatAttachments.add(one, cwd: e.dir, in: e.dir.appendingPathComponent("chats"))
        #expect(a.name == "Картинка.png" && a.image == a.name)
        pb.clearContents()
        pb.writeObjects([URL(fileURLWithPath: "/tmp/x.txt") as NSURL])
        #expect(ChatAttachments.sources(pb, text: true).map(\.name) == ["x.txt"])
    }

    @Test func attachmentNamesAreOneLine() {
        #expect(ChatAttachment.safeName("a\nb/c.txt") == "a_b_c.txt" && ChatAttachment.safeName("..") == "файл")
    }
}

@Suite("Файлы чата")
struct ChatFilesTests {
    @Test func walkSkipsHeavyFolders() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-files-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: d) }
        for p in ["a/deep/x.txt", "node_modules/m.js", ".git/config", ".build/o", "b/y.txt", "z.txt"] {
            let u = d.appendingPathComponent(p)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: u)
        }
        #expect(ChatFiles.walk(d, limit: 100) == ["z.txt", "b/y.txt", "a/deep/x.txt"])
        #expect(ChatFiles.walk(d, limit: 1) == ["z.txt"])
    }
}
