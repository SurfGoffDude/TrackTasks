import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// Files named in a request of the «Файлы» chat: a stand-in for claude, a real temporary folder.
@MainActor @Suite("Чат «Файлы»: файлы в запросе", .serialized)
struct FilesRefsChatTests {
    private static let script = #"""
    #!/bin/sh
    d=$(dirname "$0")
    n=$(($(cat "$d/count" 2>/dev/null || echo 0) + 1))
    echo $n > "$d/count"
    read init; read prompt
    printf '%s\n' "$prompt" >> "$d/prompts"
    echo '{"type":"system","subtype":"init","session_id":"s'$n'","model":"m","permissionMode":"default"}'
    echo '{"type":"assistant","session_id":"s'$n'","uuid":"u'$n'","message":{"model":"m","content":[{"type":"text","text":"ответ '$n'"}]}}'
    echo '{"type":"result","session_id":"s'$n'","is_error":false,"result":"ok"}'
    """#

    private struct Env {
        let dir: URL, folder: URL, outside: URL
        var root: URL { dir.appendingPathComponent("files-chats") }
        var prompts: [String] {
            ((try? String(contentsOf: dir.appendingPathComponent("prompts"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        var launches: Int { Int((try? String(contentsOf: dir.appendingPathComponent("count"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0") ?? 0 }
        var inbox: URL { folder.appendingPathComponent(ChatFileRefs.inbox) }

        @MainActor func make(_ profile: ChatProfile = .files) -> ClaudeSession {
            let d = dir
            let backup = FilesChatBackup.live(FilesBackup(store: dir.appendingPathComponent("backups")))
            return ClaudeSession(cwd: folder, title: "папка", systemPrompt: "SYS", historyRoot: profile == .files ? root : dir.appendingPathComponent("code"),
                                 profile: profile, backup: backup, executable: d.appendingPathComponent("claude").path) {
                let p = ClaudeProcess()
                p.sessions = AppSessions(url: d.appendingPathComponent("a.json"))
                p.chatSessions = AppSessions(url: d.appendingPathComponent("c.json"))
                return p
            }
        }
    }

    private func env() throws -> Env {
        let fm = FileManager.default
        let d = fm.temporaryDirectory.appendingPathComponent("tt-frefs-" + UUID().uuidString)
        let folder = d.appendingPathComponent("proj"), outside = d.appendingPathComponent("out")
        try fm.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try "один".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "два".write(to: folder.appendingPathComponent("sub/b.txt"), atomically: true, encoding: .utf8)
        try "чужой".write(to: outside.appendingPathComponent("o.txt"), atomically: true, encoding: .utf8)
        let f = d.appendingPathComponent("claude")
        try Self.script.write(to: f, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        return Env(dir: d, folder: folder, outside: outside)
    }

    private func wait(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done(), "не дождались: \(what)")
    }

    // MARK: Outside of the folder

    @Test func outsideFileNeedsConfirmation() async throws {
        let e = try env(), s = e.make()
        let o = e.outside.appendingPathComponent("o.txt")
        s.addFiles([o])
        #expect(s.external.count == 1 && s.fileRefs.isEmpty && s.attachError == nil)
        #expect(!FileManager.default.fileExists(atPath: e.inbox.path))
        // Sending waits for the answer: nothing starts, nothing is written.
        s.input = "прочти"
        s.submit(s.input)
        #expect(e.launches == 0 && s.attachError != nil && s.messages.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: e.inbox.path))
        s.declineExternal()
        #expect(s.external.isEmpty && !FileManager.default.fileExists(atPath: e.inbox.path))
        s.submit("прочти")
        try await wait("ответ") { !s.isBusy && e.launches == 1 }
        let p = try #require(e.prompts.first)
        #expect(p.contains("прочти") && !p.contains("o.txt") && !p.contains(ChatFileRefs.inbox) && !p.contains("Файлы, на которые"))
        #expect(!FileManager.default.fileExists(atPath: e.inbox.path))
    }

    @Test func confirmedCopyGoesToInboxAndSameNameStays() async throws {
        let e = try env(), s = e.make()
        let o = e.outside.appendingPathComponent("o.txt")
        s.addFiles([o])
        s.confirmExternal()
        try await wait("копия") { s.attaching == 0 && s.fileRefs.count == 1 }
        #expect(s.fileRefs.map(\.rel) == ["Входящие/o.txt"] && s.external.isEmpty)
        // Another file with the same name, then the same file once more.
        try "второй".write(to: o, atomically: true, encoding: .utf8)
        s.addFiles([o])
        s.confirmExternal()
        try await wait("вторая копия") { s.attaching == 0 && s.fileRefs.count == 2 }
        #expect(s.fileRefs.map(\.rel) == ["Входящие/o.txt", "Входящие/o 2.txt"])
        #expect(try String(contentsOf: e.inbox.appendingPathComponent("o.txt"), encoding: .utf8) == "чужой")
        #expect(try String(contentsOf: e.inbox.appendingPathComponent("o 2.txt"), encoding: .utf8) == "второй")
        s.submit("сравни")
        // A request: the «task or chat» card holds it.
        s.confirmChat()
        try await wait("ответ") { !s.isBusy && e.launches == 1 }
        let p = try #require(e.prompts.first)
        #expect(p.contains("- Входящие/o.txt") && p.contains("- Входящие/o 2.txt") && p.contains("сравни"))
        #expect(s.messages.first { $0.role == .user }?.refs?.count == 2 && s.fileRefs.isEmpty)
    }

    @Test func insideFileGoesAtOnceAndCodeProfileIgnores() async throws {
        let e = try env(), s = e.make()
        s.addFiles([.file(e.folder.appendingPathComponent("sub/b.txt")), .file(e.folder.appendingPathComponent("sub/b.txt")), .image(Data())])
        #expect(s.fileRefs.map(\.rel) == ["sub/b.txt"] && s.external.isEmpty && s.attachError != nil)
        s.removeFile(s.fileRefs[0])
        #expect(s.fileRefs.isEmpty)
        let code = e.make(.code)
        code.addFiles([e.folder.appendingPathComponent("a.txt")])
        #expect(code.fileRefs.isEmpty && code.external.isEmpty)
    }

    // MARK: Dialog

    @Test func listSurvivesRestartRepeatAndEdit() async throws {
        let e = try env(), s = e.make()
        s.addFiles([e.folder.appendingPathComponent("a.txt"), e.folder.appendingPathComponent("sub/b.txt")])
        s.submit("сведи")
        // A request: the «task or chat» card holds it.
        s.confirmChat()
        try await wait("первый ответ") { !s.isBusy && e.launches == 1 }
        let refs = [ChatFileRef(rel: "a.txt"), ChatFileRef(rel: "sub/b.txt")]
        #expect(s.messages.first { $0.role == .user }?.refs == refs)
        // Restart: a new session reads the saved dialog.
        let again = e.make()
        #expect(again.messages.first { $0.role == .user }?.refs == refs)
        try await wait("пауза") { !again.isBusy }
        // Repeat.
        again.repeatLast()
        try await wait("повтор") { !again.isBusy && e.launches == 2 }
        #expect(e.prompts.count == 2 && e.prompts.allSatisfy { $0.contains("- a.txt") && $0.contains("- sub/b.txt") })
        #expect(again.messages.last { $0.role == .user }?.refs == refs)
        // Edit: the list comes back to the field and goes on with the new text.
        again.editLast()
        #expect(again.fileRefs == refs && again.input == "сведи")
        again.removeFile(refs[1])
        again.submit("сведи только первый")
        // A request: the «task or chat» card holds it.
        again.confirmChat()
        try await wait("правка") { !again.isBusy && e.launches == 3 }
        let last = try #require(e.prompts.last)
        #expect(last.contains("только первый") && last.contains("- a.txt") && !last.contains("sub/b.txt"))
        #expect(again.messages.last { $0.role == .user }?.refs == [refs[0]])
        // Saved: the second of the history may be the branch, so any record of the folder will do.
        #expect(ChatHistory.list(cwd: e.folder, in: e.root).contains { $0.messages.last { $0.role == .user }?.refs == [refs[0]] })
    }

    @Test func oldDialogWithoutFilesReads() throws {
        let e = try env()
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","title":"старый","created":"2025-01-01T00:00:00Z","updated":"2025-01-01T00:00:00Z","totalCost":0,"messages":[
         {"id":"\(UUID().uuidString)","role":"user","text":"привет","attachments":[{"id":"\(UUID().uuidString)","name":"x.pdf"}]},
         {"id":"\(UUID().uuidString)","role":"assistant","text":"здравствуй"}]}
        """
        let dir = ChatHistory.dir(for: e.folder, in: e.root)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try json.write(to: dir.appendingPathComponent("\(id.uuidString).json"), atomically: true, encoding: .utf8)
        let s = e.make()
        #expect(s.messages.count == 2 && s.messages[0].refs == nil && s.messages[0].text == "привет" && s.fileRefs.isEmpty)
    }

    // MARK: Deleted before sending

    @Test func fileDeletedBeforeSendingIsAnError() async throws {
        let e = try env(), s = e.make()
        s.addFiles([e.folder.appendingPathComponent("a.txt"), e.folder.appendingPathComponent("sub/b.txt")])
        try FileManager.default.removeItem(at: e.folder.appendingPathComponent("a.txt"))
        s.input = "прочти"
        s.submit(s.input)
        #expect(e.launches == 0 && s.messages.isEmpty && s.isRunning == false)
        #expect(s.attachError?.contains("a.txt") == true && !(s.attachError?.contains("b.txt") ?? true))
        #expect(s.missingRefs == ["a.txt"] && s.fileRefs.count == 2 && s.input == "прочти")
        s.removeFile(ChatFileRef(rel: "a.txt"))
        #expect(s.missingRefs.isEmpty)
        s.submit("прочти")
        try await wait("ответ") { !s.isBusy && e.launches == 1 }
        #expect(try #require(e.prompts.first).contains("- sub/b.txt"))
    }

    @Test func fileGoneWhileRequestWaitsStaysInTheField() async throws {
        let e = try env(), s = e.make()
        // The request reaches `send` later (queue, repeat): the check is repeated there.
        s.send("прочти", refs: [ChatFileRef(rel: "gone.txt")])
        #expect(e.launches == 0 && !s.isRunning)
        #expect(s.messages.map(\.role) == [.error] && s.messages[0].text.contains("gone.txt"))
        #expect(s.fileRefs == [ChatFileRef(rel: "gone.txt")] && s.input == "прочти")
    }
}
