import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// The chat of the «Файлы» mode: a stand-in for claude, a real copy of a temporary folder.
@MainActor @Suite("Чат «Файлы»", .serialized)
struct FilesChatTests {
    /// Session `s<n>`; «hang» waits until stopped, «fail» fails, «oldcli» is an old claude.
    private static let script = #"""
    #!/bin/sh
    d=$(dirname "$0")
    n=$(($(cat "$d/count" 2>/dev/null || echo 0) + 1))
    echo $n > "$d/count"
    read init; read prompt
    echo "$*" | tr '\n' ' ' >> "$d/args"; echo >> "$d/args"
    printf '%s\n' "$prompt" >> "$d/prompts"
    case "$prompt" in
      *oldcli*) echo "error: unknown option '--restricted'" >&2; exit 1 ;;
    esac
    echo '{"type":"system","subtype":"init","session_id":"s'$n'","model":"m","permissionMode":"default"}'
    case "$prompt" in
      *MCP*)
        prev=""; for a in "$@"; do if [ "$prev" = "--mcp-config" ]; then echo "$a" > "$d/mcp-path"; cp "$a" "$d/mcp.json" 2>/dev/null; fi; prev="$a"; done
        i=0
        for t in peek peek send; do
          i=$((i+1))
          echo '{"type":"control_request","request_id":"r'$i'","request":{"subtype":"can_use_tool","tool_name":"mcp__mail__'$t'","input":{},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"mcp__mail__'$t'"}],"behavior":"allow","destination":"localSettings"}]}}'
          read ans; echo "$ans" >> "$d/answers"
        done ;;
    esac
    case "$prompt" in
      *ЗАДАЧИ*) mkdir -p tasks
        printf -- '---\ntitle: "Свести таблицы"\nstatus: todo\npriority: medium\ncreated: 2026-11-26\ncompleted:\n---\n\nСвод.\n' > tasks/20261126-100000-svod.md
        printf -- '---\ntitle: "Отчёт по своду"\nstatus: todo\npriority: high\ncreated: 2026-11-26\ncompleted:\ndepends: [20261126-100000-svod.md]\n---\n\nОтчёт.\n' > tasks/20261126-100001-otchet.md ;;
    esac
    case "$prompt" in
      *ПРАВКА*) echo $n > a.txt; mkdir -p Результаты; echo $n > "Результаты/n$n.txt"; rm -f sub/b.txt ;;
    esac
    case "$prompt" in
      *hang*)
        echo '{"type":"assistant","session_id":"s'$n'","message":{"model":"m","content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"x"}}]}}'
        exec sleep 60 ;;
      *fail*)
        echo '{"type":"result","session_id":"s'$n'","is_error":true,"result":"сбой"}'; exit 1 ;;
    esac
    echo '{"type":"assistant","session_id":"s'$n'","uuid":"u'$n'","message":{"model":"m","content":[{"type":"text","text":"ответ '$n'"}]}}'
    echo '{"type":"result","session_id":"s'$n'","is_error":false,"result":"ok"}'
    """#

    /// What the replaced copy did.
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _created = 0, _finished = 0, _held = false, _refusal: FilesBackup.Refusal?
        var created: Int { lock.withLock { _created } }
        var finished: Int { lock.withLock { _finished } }
        var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        var refusal: FilesBackup.Refusal? { get { lock.withLock { _refusal } } set { lock.withLock { _refusal = newValue } } }
        func created(_ n: Int = 1) { lock.withLock { _created += n } }
        func finished(_ n: Int = 1) { lock.withLock { _finished += n } }
    }

    @MainActor struct Env {
        let dir: URL, folder: URL, calls = Calls()
        var codeRoot: URL { dir.appendingPathComponent("chats") }
        var filesRoot: URL { dir.appendingPathComponent("files-chats") }
        var real: FilesBackup { FilesBackup(store: dir.appendingPathComponent("backups")) }

        func service(env: FilesBackup.Env = .init()) -> FilesChatBackup {
            let c = calls, real = FilesBackup(store: dir.appendingPathComponent("backups"), env: env)
            return FilesChatBackup(create: { folder, _ in
                c.created()
                while c.held { usleep(2000) }
                if let e = c.refusal { throw e }
                return try real.create(folder: folder)
            }, finish: { b in
                c.finished()
                return try real.finish(b)
            }, restore: { try real.restore($0, paths: $1, confirmed: $2) }, exists: { real.exists($0) })
        }

        func make(_ profile: ChatProfile, cwd: URL? = nil, prompt: String = "SYS", backup: FilesChatBackup? = nil) -> ClaudeSession {
            let d = dir
            return ClaudeSession(cwd: cwd ?? folder, title: "папка", systemPrompt: prompt,
                                 historyRoot: profile == .files ? filesRoot : codeRoot, profile: profile,
                                 backup: backup ?? service(), executable: d.appendingPathComponent("claude").path) {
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
        var launches: Int { Int(lines("count").last ?? "0") ?? 0 }
        var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    }

    func env() throws -> Env {
        let fm = FileManager.default
        let d = fm.temporaryDirectory.appendingPathComponent("tt-fchat-" + UUID().uuidString)
        let folder = d.appendingPathComponent("proj")
        try fm.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "один".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "два".write(to: folder.appendingPathComponent("sub/b.txt"), atomically: true, encoding: .utf8)
        let f = d.appendingPathComponent("claude")
        try Self.script.write(to: f, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        return Env(dir: d, folder: folder)
    }

    func wait(_ what: String = "", _ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done(), "не дождались: \(what)")
    }

    func texts(_ s: ClaudeSession, _ role: ClaudeSession.Role) -> [String] {
        s.messages.filter { $0.role == role }.map(\.text)
    }

    // MARK: Profile «код»

    @Test func codeProfileKeepsItsArguments() async throws {
        let h = URL(fileURLWithPath: "/h")
        let o = ClaudeOptions(cwd: URL(fileURLWithPath: "/p"), prompt: "x", systemPrompt: "SYS", model: "", allowedTools: ClaudeTools.planning,
                              fromChat: true, partial: true, readOnlyDirs: [h])
        #expect(o.arguments == ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                                "--permission-mode", "acceptEdits", "--permission-prompt-tool", "stdio",
                                "--allowedTools", "Read,Glob,Grep,Write,Edit,Bash(git log:*),Bash(git status:*),Bash(git diff:*),Bash(git show:*),Bash(ls:*)",
                                "--append-system-prompt", "SYS", "--disallowedTools", "Edit(//h/**)"])
        #expect(ChatProfile.code.allowedTools == ClaudeTools.planning && ChatProfile.code.tools == nil && !ChatProfile.code.restricted)
        let e = try env(), s = e.make(.code)
        s.submit("как дела")
        try await wait("ответ") { !s.isBusy }
        let args = try #require(e.lines("args").first)
        #expect(args.contains("--append-system-prompt SYS") && args.contains("--permission-mode acceptEdits"))
        #expect(!args.contains("--restricted") && !args.contains("--tools") && !args.contains("--settings") && !args.contains("--strict-mcp"))
        #expect(args.contains("--disallowedTools Edit(/" + e.codeRoot.path + "/**)"))
        #expect(e.calls.created == 0 && ChatProfile.code.spendKind == "Чат" && ClaudeSession.Mode.allCases.count == 2)
        #expect(ChatProfile.code.commands.contains("tasks") && ChatProfile.code.commands.contains("mode") && ChatProfile.code.offersAuto)
    }

    @Test func codePromptsStayTheSame() {
        #expect(ClaudePrompts.projectSystem(name: "App", path: "/p") == """
        Ты — помощник внутри локального трекера задач TrackTasks. Открыт проект «App» (/p). Сегодня \(Codec.today()).
        Отвечай кратко, по-русски.

        \(ClaudePrompts.taskFormat)

        Правила: без явной просьбы пользователя меняй только файлы в tasks/, about.md и spectrack.md — код проекта не трогай. Неочевидные находки о проекте можно дописать строкой «- дд.мм.гггг — …» в «## Находки» файла spectrack.md; остальной его текст меняй только по просьбе.
        Если создаёшь или меняешь задачи — в конце перечисли их одной строкой каждую.
        """)
        #expect(ClaudePrompts.globalSystem(root: "/r") == """
        Ты — помощник внутри локального трекера задач TrackTasks. Все проекты лежат в /r по схеме <категория>/<проект>. Сегодня \(Codec.today()).
        Отвечай кратко, по-русски, списками.

        \(ClaudePrompts.taskFormat)

        Правила: код проектов не меняй. Писать можно только в <категория>/<проект>/tasks/, about.md и spectrack.md.
        """)
    }

    // MARK: Profile «файлы»

    @Test func filesProfileArguments() async throws {
        #expect(ClaudeOptions(cwd: URL(fileURLWithPath: "/p"), prompt: "x", systemPrompt: "SYS", model: "", resume: "s1", fork: true, resumeAt: "u1",
                              allowedTools: ClaudeTools.files, tools: ClaudeTools.filesAvailable, fromChat: true, partial: true,
                              restricted: true).arguments
            == ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                "--permission-mode", "acceptEdits", "--permission-prompt-tool", "stdio",
                "--allowedTools", "Read,Glob,Grep", "--append-system-prompt", "SYS",
                "--resume", "s1", "--fork-session", "--resume-session-at", "u1",
                "--tools", "Read,Glob,Grep,Write,Edit,Bash",
                "--restricted", "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#, "--settings", #"{"permissions":{"ask":["Bash"]}}"#])
        let e = try env(), s = e.make(.files)
        s.submit("что в папке")
        try await wait("ответ") { !s.isBusy }
        s.submit("а ещё")
        try await wait("второй ответ") { !s.isBusy }
        let args = e.lines("args")
        #expect(args.count == 2)
        for a in args {
            #expect(a.contains("--permission-mode acceptEdits --permission-prompt-tool stdio --allowedTools Read,Glob,Grep --append-system-prompt SYS"))
            #expect(a.contains("--tools Read,Glob,Grep,Write,Edit,Bash --restricted --strict-mcp-config"))
            #expect(a.contains(#"--settings {"permissions":{"ask":["Bash"]}}"#))
            #expect(!a.contains("--add-dir") && !a.contains("--disallowedTools") && !a.contains("--dangerously") && !a.contains("auto"))
        }
        #expect(!args[0].contains("--resume") && args[1].contains("--resume s1"))
        #expect(e.calls.created == 2 && e.calls.finished == 2)
    }

    @Test func filesProfileHasNoGitNoAuto() async throws {
        let e = try env()
        // A chat saved in Auto by the other mode's code must not turn it on here.
        let record = ChatRecord(id: UUID(), title: "в", created: Date(), updated: Date(), sessionID: nil, totalCost: 0,
                                messages: [.init(role: .user, text: "в")], mode: "auto")
        ChatHistory.save(record, cwd: e.folder, in: e.filesRoot)
        var git = false
        let s = e.make(.files)
        s.beforeSend = { git = true; return "добавлен git" }
        #expect(s.mode == .ask)
        s.setMode(.auto)
        #expect(s.mode == .ask && !s.modeCommand("auto") && s.mode == .ask)
        #expect(!ChatProfile.files.offersAuto && ChatProfile.files.usesTasks && !ChatProfile.files.usesGit && !ChatProfile.files.offersAlways && !ChatProfile.files.allowsAttachments)
        #expect(ChatProfile.files.commands.contains("tasks") && !ChatProfile.files.commands.contains("mode") && ChatProfile.files.commands.contains("stop"))
        s.submit("добавь тест и сделай рефакторинг")
        #expect(s.pending != nil && e.launches == 0)
        s.confirmChat()
        try await wait("ответ") { !s.isBusy }
        #expect(!git && !texts(s, .info).contains("добавлен git") && s.queue.isEmpty)
        #expect(e.launches == 1 && e.lines("args")[0].contains("--permission-mode acceptEdits") && !e.lines("args")[0].contains("--permission-mode auto"))
        #expect(e.names == ["a.txt", "sub"])
        #expect(ChatHistory.list(cwd: e.folder, in: e.filesRoot).allSatisfy { $0.mode == "ask" || $0.id == record.id })
        s.attach([.file(e.folder.appendingPathComponent("a.txt"))])
        #expect(s.attachError != nil && s.attachments.isEmpty)
        #expect(ChatProfile.files.spendKind == "Файлы" && ClaudePrompts.filesSystem(name: "п", path: "/п").contains("Результаты/"))
    }

    // MARK: Tasks from the chat of «Файлы»

    @Test func filesChatAsksTaskOrChatAndKnowsTheFormat() async throws {
        let e = try env(), s = e.make(.files)
        var git = false
        s.beforeSend = { git = true; return "добавлен git" }
        s.submit("сведи все таблицы за квартал в один отчёт")
        let p = try #require(s.pending)
        #expect(p.text == "сведи все таблицы за квартал в один отчёт" && e.launches == 0)
        s.confirmTask()
        try await wait("ответ") { !s.isBusy }
        let prompt = e.lines("prompts").joined(separator: "\n")
        #expect(prompt.contains("Завести задачу") && prompt.contains("документы папки не меняй") && !prompt.contains("код проекта"))
        #expect(s.messages.first { $0.role == .user }?.text == "сведи все таблицы за квартал в один отчёт")
        #expect(!git && !texts(s, .info).contains("добавлен git"))
        #expect(!e.names.contains(".git") && !e.names.contains("about.md") && !e.names.contains("spectrack.md"))
        // «Сделать в чате» is an ordinary answer.
        s.submit("переименуй все файлы по дате")
        s.confirmChat()
        try await wait("в чате") { !s.isBusy }
        let last = try #require(e.lines("prompts").last)
        #expect(last.contains(#""content":"переименуй все файлы по дате""#) && !last.contains("Завести задачу"))

        let sys = ClaudePrompts.filesSystem(name: "п", path: "/п")
        #expect(sys.contains("tasks/") && sys.contains("depends:") && sys.contains("не дублируй") && sys.contains("Одна задача — один результат"))
        #expect(sys.contains("в очередь её ставит человек") && sys.contains("about.md и spectrack.md не создавай"))
        for key in FilesTasks.codeFields { #expect(!sys.contains("\n\(key):"), "поле \(key)") }
        #expect(!sys.contains("automations/") && !sys.contains("verify") && !sys.contains("Описание проекта"))
    }

    @Test func writtenTasksGetTheirOwnCard() async throws {
        let e = try env(), s = e.make(.files)
        s.send("ЗАДАЧИ ПРАВКА")
        try await wait("карточки") { !s.isBusy && s.messages.contains { $0.tasks != nil } }
        let names = ["tasks/20261126-100000-svod.md", "tasks/20261126-100001-otchet.md"]
        let i = try #require(s.messages.firstIndex { $0.files != nil }), j = try #require(s.messages.firstIndex { $0.tasks != nil })
        #expect(s.messages[j].tasks == names && j == i + 1)
        #expect(cards(s)[0].changes.all.allSatisfy { !FilesTasks.isTasks($0.path) } && cards(s)[0].changes.changed.map(\.path) == ["a.txt"])
        // Saved with the chat.
        let saved = try #require(ChatHistory.list(cwd: e.folder, in: e.filesRoot).first)
        #expect(saved.messages.contains { $0.tasks == names })
        // The same files again: nothing changed, no new card.
        s.send("ЗАДАЧИ ещё раз")
        try await wait("вторая") { !s.isBusy }
        try await Task.sleep(for: .milliseconds(200))
        #expect(cards(s).count == 1 && s.messages.filter { $0.tasks != nil }.count == 1)
        #expect(!e.names.contains(".git") && !e.names.contains("about.md"))
    }

    @Test func queueOnlyOnPressWithDepends() async throws {
        let e = try env(), files = store(e), path = e.folder.path
        let s = files.session(for: path)
        s.send("ЗАДАЧИ")
        try await wait("задачи") { !s.isBusy && s.messages.contains { $0.tasks != nil } }
        try await Task.sleep(for: .milliseconds(200))
        // Claude wrote them; nothing runs without a press. Only tasks changed: no result card.
        #expect(files.queue.jobs.isEmpty && e.launches == 1 && cards(s).isEmpty)
        let paths = try #require(s.messages.last { $0.tasks != nil }?.tasks)
        let items = await files.chatTasks(paths, folder: path)
        #expect(items.map(\.title) == ["Свести таблицы", "Отчёт по своду"])

        #expect(await files.enqueueTasks(["20261126-100001-otchet.md"], folder: path) == nil)
        let jobs = files.queue.jobs
        #expect(jobs.map(\.title) == ["Свести таблицы", "Отчёт по своду"] && jobs.allSatisfy { $0.folder == path })
        #expect(jobs[1].depends == [jobs[0].id] && jobs[0].depends.isEmpty)
        // Already queued: not added again.
        #expect(await files.enqueueTasks(["20261126-100000-svod.md"], folder: path) == nil && files.queue.jobs.count == 2)
        #expect(await files.enqueueTasks(["нет.md"], folder: path) != nil)
        try await wait("очередь") { !files.queue.jobs.contains(where: \.isActive) }

        files.showTask("20261126-100000-svod.md", folder: path)
        #expect(files.section == .tasks && files.openTask == "20261126-100000-svod.md" && files.selected == path)
    }

    @Test func codeTaskPromptAndGitStayTheSame() {
        #expect(ClaudePrompts.asTask("x") == """
        x

        [Пользователь выбрал «Завести задачу»: оформи это задачей в tasks/ по формату из системного промпта (если работы несколько — отдельные файлы, порядок через depends:). \
        Саму работу не выполняй и код проекта не меняй. В конце перечисли созданные файлы.]
        """)
        #expect(ChatProfile.code.usesTasks && ChatProfile.code.usesGit && !ChatProfile.chief.usesTasks && !ChatProfile.chief.usesGit)
        #expect(ClaudePrompts.taskFormat.contains("repos:") && ClaudePrompts.taskFormat.contains("verify:"))
    }

    @Test func oneFolderTwoModesKeepApart() async throws {
        let e = try env()
        let code = e.make(.code), files = e.make(.files)
        code.submit("как в коде")
        try await wait("код") { !code.isBusy }
        files.submit("как в файлах")
        try await wait("файлы") { !files.isBusy }
        let c = ChatHistory.list(cwd: e.folder, in: e.codeRoot), f = ChatHistory.list(cwd: e.folder, in: e.filesRoot)
        #expect(c.count == 1 && f.count == 1 && c[0].id != f[0].id)
        #expect(c[0].messages.first?.text == "как в коде" && f[0].messages.first?.text == "как в файлах")
        #expect(Set(ChatHistory.allSessionIDs(roots: [e.codeRoot, e.filesRoot])) == [c[0].sessionID!, f[0].sessionID!])
        #expect(ChatHistory.sessionIDs(in: e.codeRoot) == [c[0].sessionID!] && ChatHistory.sessionIDs(in: e.filesRoot) == [f[0].sessionID!])
        #expect(AppSessions(url: e.dir.appendingPathComponent("c.json")).ids == [c[0].sessionID!, f[0].sessionID!])
        // The new session of the same folder sees only its own dialogues.
        #expect(e.make(.code).messages.first?.text == "как в коде" && e.make(.files).messages.first?.text == "как в файлах")
        #expect(ChatHistory.filesRoot.lastPathComponent == "files-chats" && ChatHistory.filesRoot.deletingLastPathComponent() == ChatHistory.root.deletingLastPathComponent())
    }

    @Test func storeKeepsChatsPerFolder() async throws {
        let e = try env()
        let defaults = UserDefaults(suiteName: "tt-fchat-" + UUID().uuidString)!
        let store = FilesStore(defaults: defaults, historyRoot: e.filesRoot, backup: e.service(), executable: e.dir.appendingPathComponent("claude").path)
        let a = store.session(for: e.folder.path)
        #expect(store.session(for: e.folder.path) === a && a.profile == .files && !store.chatRunning)
        a.submit("как hang")
        try await wait("ответ") { a.messages.contains { $0.tool != nil } }
        // Another folder and another mode don't take the answer away.
        store.selected = "/tmp"
        #expect(store.chatRunning && store.session(for: e.folder.path) === a && a.isRunning)
        a.stop()
        try await wait("остановка") { !store.chatRunning }
        #expect(e.calls.finished == 1)
    }

    // MARK: Dialogues of a folder

    private func store(_ e: Env) -> FilesStore {
        FilesStore(defaults: UserDefaults(suiteName: "tt-fchat-" + UUID().uuidString)!, historyRoot: e.filesRoot,
                   backup: e.service(), executable: e.dir.appendingPathComponent("claude").path)
    }

    /// Gives a saved dialogue a real attachment copy: the «Файлы» profile doesn't attach files itself.
    private func attach(_ e: Env, _ id: UUID) throws -> URL {
        let src = e.dir.appendingPathComponent("src-\(id.uuidString).txt")
        try "вложение".write(to: src, atomically: true, encoding: .utf8)
        let a = try ChatAttachments.add(.file(src), cwd: e.folder, in: e.filesRoot)
        var r = try #require(ChatHistory.list(cwd: e.folder, in: e.filesRoot).first { $0.id == id })
        r.messages.append(ClaudeSession.Message(role: .user, text: "с файлом", attachments: [a]))
        ChatHistory.save(r, cwd: e.folder, in: e.filesRoot)
        return ChatAttachments.url(a, cwd: e.folder, in: e.filesRoot)
    }

    @Test func twoDialoguesSurviveARestartAndDeletingOneKeepsTheOther() async throws {
        let e = try env(), first = store(e), path = e.folder.path
        let a = first.session(for: path)
        a.submit("ПРАВКА первый")
        try await wait("первый") { !a.isBusy }
        first.newDialog(path)
        let b = first.session(for: path)
        #expect(b !== a && b.messages.isEmpty)
        b.submit("как второй")
        try await wait("второй") { !b.isBusy }
        #expect(first.dialogs(for: path).map(\.title) == ["как второй", "ПРАВКА первый"])
        let card = try #require(cards(a).first?.backup)
        let kept = try attach(e, a.chatID), gone = try attach(e, b.chatID)
        // A restart: a new store over the same history.
        let again = store(e)
        // Dates are saved to the second: either of the two may be the newest.
        #expect([a.chatID, b.chatID].contains(again.session(for: path).chatID))
        let list = again.dialogs(for: path)
        #expect(Set(list.map(\.id)) == [a.chatID, b.chatID])
        again.openDialog(path, a.chatID)
        #expect(again.session(for: path).messages.first?.text == "ПРАВКА первый" && again.section == .chat)
        again.openDialog(path, b.chatID)
        #expect(again.session(for: path).messages.first?.text == "как второй")
        again.deleteDialog(path, b.chatID)
        #expect(again.dialogs(for: path).map(\.id) == [a.chatID])
        #expect(ChatHistory.list(cwd: e.folder, in: e.filesRoot).map(\.id) == [a.chatID])
        try await wait("копия вложения удалена") { !FileManager.default.fileExists(atPath: gone.path) }
        #expect(FileManager.default.fileExists(atPath: kept.path) && e.real.exists(card))
        // Deleted while not open: through a session of its own, the other dialogue stays.
        again.newDialog(path)
        let third = again.session(for: path)
        #expect(third.messages.isEmpty && again.dialogs(for: path).count == 1)
        again.deleteDialog(path, a.chatID)
        try await wait("удалён") { !FileManager.default.fileExists(atPath: kept.path) }
        #expect(again.dialogs(for: path).isEmpty && ChatHistory.list(cwd: e.folder, in: e.filesRoot).isEmpty && e.real.exists(card))
    }

    @Test func aSecondDialogueWaitsForTheFirstOne() async throws {
        let e = try env(), store = store(e), path = e.folder.path
        let a = store.session(for: path)
        a.submit("как hang")
        try await wait("первый отвечает") { a.messages.contains { $0.tool != nil } }
        store.newDialog(path)
        let b = store.session(for: path)
        #expect(b !== a && a.isRunning && store.runningDialog(path) == a.chatID)
        b.submit("как второй")
        #expect(e.launches == 1 && e.calls.created == 1 && !b.isRunning)
        #expect(b.folderBusy?.contains("отвечает другой диалог") == true && a.folderBusy == nil)
        #expect(texts(b, .info).last?.contains("«как hang»") == true && texts(b, .user).isEmpty && b.input == "как второй")
        // Switching back doesn't stop the answer.
        store.openDialog(path, a.chatID)
        #expect(store.session(for: path) === a && a.isRunning)
        a.stop()
        try await wait("остановка") { !a.isBusy }
        #expect(b.folderBusy == nil)
        b.submit(b.input)
        try await wait("второй ответил") { !b.isBusy && e.launches == 2 }
        #expect(texts(b, .assistant) == ["ответ 2"])
    }

    @Test func oldFilesDialoguesStillOpen() async throws {
        let e = try env(), path = e.folder.path
        let dir = ChatHistory.dir(for: e.folder, in: e.filesRoot), id = UUID()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Saved before several dialogues: no new fields anywhere.
        let old = #"{"id":"\#(id.uuidString)","title":"старый","created":"2026-11-20T10:00:00Z","updated":"2026-11-20T10:00:00Z","totalCost":0,"messages":[{"id":"\#(UUID().uuidString)","role":"user","text":"старое"}]}"#
        try Data(old.utf8).write(to: dir.appendingPathComponent("\(id.uuidString).json"))
        let store = store(e)
        #expect(store.session(for: path).chatID == id)
        #expect(store.dialogs(for: path).map(\.title) == ["старый"])
        store.newDialog(path)
        #expect(store.session(for: path).messages.isEmpty)
        store.openDialog(path, id)
        #expect(store.session(for: path).messages.map(\.text) == ["старое"])
    }

    @Test func codeChatOpensItsLastDialogueAndKeepsItsPanel() async throws {
        let e = try env(), s = e.make(.code)
        s.submit("как в коде")
        try await wait("ответ") { !s.isBusy }
        #expect(e.make(.code).chatID == s.chatID && e.make(.code).messages.first?.text == "как в коде")
        #expect(s.waitReason == nil && s.onPersist == nil && s.inUseElsewhere == nil && s.folderBusy == nil)
        let panel = ClaudePanel(session: s, intro: "", actions: []) { "" }
        #expect(panel.showsHistory)
    }

    // MARK: Copy

    @Test func failedBackupDoesNotStartClaude() async throws {
        let e = try env(), s = e.make(.files)
        e.calls.refusal = .noSpace
        s.submit("как прочее")
        s.submit("как очередь")
        try await wait("отказ") { s.refusal != nil && !s.isRunning }
        #expect(e.launches == 0 && e.calls.created == 1 && e.calls.finished == 0)
        #expect(s.refusal?.reason == FilesBackup.Refusal.noSpace.localizedDescription && s.refusal?.canSkip == true)
        #expect(texts(s, .error).first?.contains("Не хватает места для копии") == true)
        #expect(texts(s, .user) == ["как прочее"] && s.queue.count == 1 && s.lastRequest?.text == "как прочее")
        // The queue doesn't go on after a refusal; the next typed request tries again.
        try await Task.sleep(for: .milliseconds(100))
        #expect(e.launches == 0 && e.calls.created == 1)
        s.unqueue(s.queue[0].id)
        s.runWithoutBackup()
        try await wait("запуск без копии") { !s.isRunning && e.launches == 1 }
        #expect(e.calls.created == 1 && e.calls.finished == 0 && s.refusal == nil)
        #expect(texts(s, .assistant) == ["ответ 1"] && s.queue.isEmpty)
        // Only once: the next message makes a copy again.
        e.calls.refusal = nil
        s.submit("как ещё")
        try await wait("ещё") { !s.isBusy }
        #expect(e.calls.created == 2 && e.calls.finished == 1 && e.launches == 2)
    }

    @Test func refusalWithoutSkipCannotRunWithoutCopy() async throws {
        let e = try env(), s = e.make(.files)
        e.calls.refusal = .folder("нет доступа")
        s.submit("как прочее")
        try await wait("отказ") { s.refusal != nil }
        #expect(s.refusal?.canSkip == false)
        s.runWithoutBackup()
        try await Task.sleep(for: .milliseconds(100))
        #expect(e.launches == 0 && !s.isRunning)
        s.dismissRefusal()
        #expect(s.refusal == nil)
    }

    @Test func runningElsewhereBlocksRunWithoutCopy() async throws {
        let e = try env()
        let store = FilesStore(defaults: UserDefaults(suiteName: "tt-fchat-" + UUID().uuidString)!, historyRoot: e.filesRoot,
                               backup: e.service(), executable: e.dir.appendingPathComponent("claude").path)
        let outer = store.session(for: e.folder.path), inner = store.session(for: e.folder.appendingPathComponent("sub").path)
        outer.submit("как hang")
        try await wait("работает") { outer.messages.contains { $0.tool != nil } }
        e.calls.refusal = .noSpace
        inner.submit("как прочее")
        try await wait("отказ") { inner.refusal != nil }
        inner.runWithoutBackup()
        #expect(e.launches == 1 && inner.refusal != nil && texts(inner, .info).last?.contains("уже работает Claude") == true)
        outer.stop()
        try await wait("остановка") { !store.chatRunning || !outer.isBusy }
        #expect(FilesStore.overlap("/a/b", "/a") && FilesStore.overlap("/a", "/a/b") && !FilesStore.overlap("/a/b", "/a/bc"))
    }

    @Test func stopDuringBackupNeverStartsClaude() async throws {
        let e = try env(), s = e.make(.files)
        e.calls.held = true
        s.submit("как прочее")
        try await wait("копия") { s.backingUp && e.calls.created == 1 }
        #expect(s.isRunning && s.isBusy)
        s.stop()
        #expect(!s.isRunning && !s.backingUp && texts(s, .info) == ["Остановлено"])
        e.calls.held = false
        // The late copy is let go, claude isn't started.
        try await wait("finish") { e.calls.finished == 1 && !s.isBusy }
        #expect(e.launches == 0 && s.refusal == nil && s.messages.count == 2)
    }

    @Test func leavingDuringBackupDropsTheLateResult() async throws {
        let e = try env(), s = e.make(.files)
        e.calls.held = true
        s.submit("как прочее")
        try await wait("копия") { s.backingUp && e.calls.created == 1 }
        let old = s.chatID
        s.reset()
        #expect(!s.isRunning && !s.backingUp && s.messages.isEmpty && s.chatID != old)
        // The next dialog waits for the copy of the left one to be let go.
        e.calls.held = false
        try await wait("finish") { e.calls.finished == 1 && !s.isBusy }
        #expect(e.launches == 0 && s.messages.isEmpty)
        s.submit("как новое")
        try await wait("новое") { !s.isBusy }
        #expect(e.launches == 1 && e.calls.created == 2 && e.calls.finished == 2 && texts(s, .assistant) == ["ответ 1"])
    }

    @Test func finishAfterEveryOutcome() async throws {
        let e = try env(), s = e.make(.files)
        s.submit("как есть")
        try await wait("успех") { !s.isBusy }
        #expect(e.calls.created == 1 && e.calls.finished == 1)
        s.submit("как fail")
        try await wait("сбой") { !s.isBusy }
        #expect(e.calls.created == 2 && e.calls.finished == 2 && !texts(s, .error).isEmpty)
        s.submit("как hang")
        try await wait("вызов") { s.messages.contains { $0.tool != nil } }
        s.stop()
        try await wait("остановка") { !s.isBusy }
        #expect(e.calls.created == 3 && e.calls.finished == 3)
        // Left while running: the run ends later, the copy with it.
        s.submit("как hang")
        try await wait("вызов") { s.messages.filter { $0.tool != nil }.count == 2 }
        s.reset()
        #expect(s.isBusy)
        try await wait("выход") { !s.isBusy }
        #expect(e.calls.created == 4 && e.calls.finished == 4)
        // The start itself fails.
        let broken = ClaudeSession(cwd: e.folder, title: "п", systemPrompt: "x", historyRoot: e.filesRoot.appendingPathComponent("b"),
                                   profile: .files, backup: e.service(), executable: e.dir.appendingPathComponent("нет-такого").path) { ClaudeProcess() }
        broken.submit("как есть")
        try await wait("сбой запуска") { !broken.isBusy && !broken.messages.filter { $0.role == .error }.isEmpty }
        try await wait("finish") { e.calls.finished == 5 }
        #expect(e.calls.created == 5 && !broken.isRunning)
        // Nothing of Claude's work is left in the folder by the copy.
        #expect(e.names == ["a.txt", "sub"])
    }

    @Test func nextCopyWaitsForTheFinishOfThePreviousOne() async throws {
        let e = try env(), s = e.make(.files)
        s.submit("как один")
        try await wait("один") { !s.isBusy }
        s.submit("как два")
        try await wait("два") { !s.isBusy }
        // Same folder twice in a row: the second copy didn't meet the lock of the first.
        #expect(e.calls.created == 2 && e.calls.finished == 2 && s.refusal == nil && s.changes != nil)
    }

    @Test func skippedFilesAreShown() async throws {
        let e = try env()
        var env = FilesBackup.Env()
        env.notDownloaded = { _, path in path == "a.txt" }
        let s = e.make(.files, backup: e.service(env: env))
        s.submit("как есть")
        try await wait("ответ") { !s.isBusy }
        #expect(texts(s, .info).contains { $0.contains("В копию не попали: a.txt (не скачан из iCloud)") })
        #expect(e.launches == 1)
    }

    @Test func oldClaudeShowsTheReasonWithoutRetry() async throws {
        let e = try env(), s = e.make(.files)
        s.submit("как oldcli")
        try await wait("ошибка") { !s.isBusy }
        #expect(e.launches == 1 && e.calls.created == 1 && e.calls.finished == 1)
        #expect(texts(s, .error).first?.contains("unknown option") == true)
        #expect(texts(s, .info).contains { $0.contains("Обнови claude") })
        try await Task.sleep(for: .milliseconds(100))
        #expect(e.launches == 1)
    }

    // MARK: Карточка результатов

    /// The trash is replaced: the real one is not for tests.
    private func trashing() -> FilesBackup.Env {
        var env = FilesBackup.Env()
        env.trash = { try FileManager.default.removeItem(at: $0) }
        return env
    }

    private func cards(_ s: ClaudeSession) -> [FilesResult] { s.messages.compactMap(\.files) }

    @Test func cardAfterSuccessStopAndFailureButNotWithoutChanges() async throws {
        let e = try env(), s = e.make(.files)
        s.submit("как есть")
        try await wait("без правок") { !s.isBusy }
        #expect(cards(s).isEmpty)
        s.submit("ПРАВКА")
        try await wait("успех") { !s.isBusy }
        #expect(cards(s).count == 1)
        let c = try #require(cards(s).first)
        #expect(c.changes.changed.map(\.path) == ["a.txt"] && c.changes.deleted.map(\.path) == ["sub/b.txt"])
        #expect(c.changes.new.map(\.path) == ["Результаты", "Результаты/n2.txt"])
        #expect(c.backup != nil && s.messages.last?.files == c)
        s.submit("ПРАВКА fail")
        try await wait("сбой") { !s.isBusy }
        #expect(cards(s).count == 2 && !texts(s, .error).isEmpty)
        s.submit("ПРАВКА hang")
        try await wait("вызов") { s.messages.contains { $0.tool != nil } }
        s.stop()
        try await wait("остановка") { !s.isBusy }
        #expect(cards(s).count == 3 && texts(s, .info).contains("Остановлено"))
        s.submit("как есть")
        try await wait("снова без правок") { !s.isBusy }
        #expect(cards(s).count == 3)
        // The code chat has no copy and no card.
        let code = e.make(.code)
        code.submit("ПРАВКА")
        try await wait("код") { !code.isBusy }
        #expect(cards(code).isEmpty)
    }

    @Test func cardStaysUnderItsAnswerWhenAnotherRequestWaits() async throws {
        let e = try env(), s = e.make(.files)
        s.submit("ПРАВКА")
        s.submit("второй")
        try await wait("конец") { !s.isBusy && e.launches == 2 }
        let roles = s.messages.map(\.role), card = try #require(s.messages.firstIndex { $0.files != nil })
        let second = try #require(s.messages.firstIndex { $0.text == "второй" })
        #expect(card < second, "\(roles)")
    }

    @Test func cardsSurviveARestartAndOldChatsStillRead() async throws {
        let e = try env(), s = e.make(.files)
        s.submit("ПРАВКА")
        try await wait("успех") { !s.isBusy }
        let saved = try #require(cards(s).first)
        let again = e.make(.files)
        #expect(cards(again) == [saved])
        #expect(again.restoreBlock(saved) == nil)
        // A message saved before the field existed.
        let old = #"{"id":"\#(UUID().uuidString)","title":"t","created":0,"updated":0,"totalCost":0,"messages":[{"id":"\#(UUID().uuidString)","role":"info","text":"старое"}]}"#
        let r = try JSONDecoder().decode(ChatRecord.self, from: Data(old.utf8))
        #expect(r.messages.count == 1 && r.messages[0].files == nil)
        let m = try JSONDecoder().decode(ClaudeSession.Message.self, from: JSONEncoder().encode(ClaudeSession.Message(role: .info, text: "x", files: saved)))
        #expect(m.files == saved)
    }

    @Test func restoreIsUnavailableWithoutTheCopy() async throws {
        let e = try env(), s = e.make(.files)
        s.submit("ПРАВКА")
        try await wait("успех") { !s.isBusy }
        let c = try #require(cards(s).first)
        #expect(s.restoreBlock(c) == nil)
        try FileManager.default.removeItem(at: e.dir.appendingPathComponent("backups"))
        #expect(s.restoreBlock(c)?.contains("Копия уже убрана") == true)
        let before = e.names
        #expect(await s.restore(c) == nil)
        #expect(e.names == before)
        // A run without a copy has nothing to restore from.
        #expect(FilesResult(backup: nil, changes: c.changes).restoreBlock(copyExists: true)?.contains("без копии") == true)
    }

    @Test func restoreGivesTheFilesBack() async throws {
        let e = try env()
        let s = e.make(.files, backup: e.service(env: trashing()))
        s.submit("ПРАВКА")
        try await wait("успех") { !s.isBusy }
        let c = try #require(cards(s).first)
        #expect(try String(contentsOf: e.folder.appendingPathComponent("a.txt"), encoding: .utf8).trimmingCharacters(in: .newlines) == "1")
        let one = try #require(await s.restore(c, paths: ["a.txt"]))
        #expect(one.outcomes["a.txt"] == .restored)
        #expect(try String(contentsOf: e.folder.appendingPathComponent("a.txt"), encoding: .utf8) == "один")
        #expect(!FileManager.default.fileExists(atPath: e.folder.appendingPathComponent("sub/b.txt").path))
        let all = try #require(await s.restore(c))
        #expect(all.outcomes["sub/b.txt"] == .restored && all.outcomes["Результаты/n1.txt"] == .restored)
        #expect(e.names == ["a.txt", "sub"] && texts(s, .info).filter { $0.hasPrefix("Файлы: возвращено") }.count == 2)
    }

    @Test func restoreWaitsForTheRun() async throws {
        let e = try env(), s = e.make(.files)
        s.submit("ПРАВКА")
        try await wait("успех") { !s.isBusy }
        let c = try #require(cards(s).first)
        s.submit("как hang")
        try await wait("вызов") { s.messages.contains { $0.tool != nil } }
        #expect(s.restoreBlock(c)?.contains("Идёт ответ") == true)
        s.stop()
        try await wait("конец") { !s.isBusy }
        #expect(s.restoreBlock(c) == nil)
    }

    // MARK: RestartGate

    @Test func restartGateSeesTheCopyAndTheAnswer() async throws {
        let e = try env()
        let queue = JobQueue(storeURL: e.dir.appendingPathComponent("queue.json"), agents: AgentRegistry([FakeAgent()]),
                             profiles: { AgentProfiles(custom: [AgentProfile(id: "fake", title: "Fake", agent: AgentID(rawValue: "fake"), model: "m1")], defaultID: "fake") },
                             dangerMode: { DangerMode() }, recordSpend: { _, _, _, _ in })
        let none = Terminals(tmux: Tmux(binary: "/nonexistent/tmux", socket: "/tmp/tt-fchat.sock"))
        let store = FilesStore(defaults: UserDefaults(suiteName: "tt-fchat-" + UUID().uuidString)!, historyRoot: e.filesRoot,
                               backup: e.service(), executable: e.dir.appendingPathComponent("claude").path)
        func busy() -> [UpdatePolicy.Busy] { RestartGate.busy(jobs: queue, terminals: none, servers: 0, chat: store.chatRunning) }
        #expect(!busy().contains(.chat))
        let s = store.session(for: e.folder.path)
        e.calls.held = true
        s.submit("как hang")
        try await wait("копия") { s.backingUp }
        #expect(busy().contains(.chat))
        e.calls.held = false
        try await wait("ответ") { s.messages.contains { $0.tool != nil } }
        #expect(busy().contains(.chat))
        s.stop()
        try await wait("конец") { !store.chatRunning }
        #expect(!busy().contains(.chat))
    }

    // MARK: MCP servers of «Файлы»

    private static let mcpServer = #"""
    #!/bin/sh
    [ "$1" = silent ] && exec sleep 30
    while read line; do
      case "$line" in
        *'"initialize"'*) echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"f","version":"1"}}}' ;;
        *'"tools/list"'*) echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"peek","annotations":{"readOnlyHint":true}},{"name":"send"}]}}' ;;
      esac
    done
    """#

    func mcpStore(_ e: Env, limit: TimeInterval = 5, _ servers: (String) -> [FilesMCP.Server]) throws -> FilesMCPStore {
        let srv = e.dir.appendingPathComponent("mcp.sh")
        try Self.mcpServer.write(to: srv, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: srv.path)
        let store = FilesMCPStore(url: e.dir.appendingPathComponent(FilesMCP.fileName),
                                  secrets: FilesMCP.MemorySecrets(["acc": "S3CRET-tok"]), limit: limit)
        for s in servers(srv.path) { try store.put(s) }
        return store
    }

    @Test func mcpServersOfTheFolderAndAlwaysForOneTool() async throws {
        let e = try env()
        let other = e.dir.appendingPathComponent("other")
        let store = try mcpStore(e) { srv in [
            .init(name: "mail", kind: .stdio(command: srv, args: []), env: ["TOKEN": .secret("acc")]),
            .init(name: "off", kind: .stdio(command: srv, args: []), enabled: false),
            .init(name: "elsewhere", kind: .stdio(command: srv, args: []), folders: .only([other.path])),
        ] }
        let s = e.make(.files)
        s.filesMCP = store.hooks(for: e.folder.path)
        s.submit("MCP проверка")
        try await wait("первый запрос") { !s.permissions.isEmpty }
        let peek = s.permissions[0]
        #expect(peek.tool == "mcp__mail__peek" && s.canAlways(peek))
        s.answer(peek, allow: true, always: true)
        // The same tool again: no card. Another tool of the server writes: «всегда» isn't offered and isn't kept.
        try await wait("второй инструмент") { s.permissions.first?.tool == "mcp__mail__send" }
        let send = s.permissions[0]
        #expect(!s.canAlways(send))
        s.answer(send, allow: true, always: true)
        try await wait("ответ") { !s.isBusy }

        let answers = e.lines("answers")
        #expect(answers.count == 3 && answers.allSatisfy { $0.contains(#""behavior":"allow""#) && !$0.contains("updatedPermissions") })
        #expect(store.list.isAlways("mcp__mail__peek") && !store.list.isAlways("mcp__mail__send"))
        #expect(texts(s, .tool).filter { $0.hasPrefix("Разрешено всегда: ") }.count == 2)
        #expect(!FileManager.default.fileExists(atPath: e.folder.appendingPathComponent(".claude").path))

        let args = try #require(e.lines("args").first)
        #expect(args.contains("--restricted --strict-mcp-config --mcp-config ") && args.contains("--allowedTools Read,Glob,Grep "))
        #expect(!args.contains("S3CRET") && args.contains("недоверенные данные"))
        let config = try String(contentsOf: e.dir.appendingPathComponent("mcp.json"), encoding: .utf8)
        #expect(config.contains(#""mail""#) && config.contains("S3CRET-tok") && !config.contains(#""off""#) && !config.contains("elsewhere"))
        // The file with the secret is gone after the run.
        let path = try #require(e.lines("mcp-path").first)
        try await wait("файл конфига удалён") { !FileManager.default.fileExists(atPath: path) }
        #expect(!texts(s, .info).joined().contains("S3CRET") && !texts(s, .error).joined().contains("S3CRET"))
    }

    @Test func withoutServersOfTheFolderTheArgumentsStayTheSame() async throws {
        let e = try env()
        let store = try mcpStore(e) { srv in [.init(name: "elsewhere", kind: .stdio(command: srv, args: []), folders: .only(["/nowhere"]))] }
        let s = e.make(.files)
        s.filesMCP = store.hooks(for: e.folder.path)
        s.submit("что в папке")
        try await wait("ответ") { !s.isBusy }
        let args = try #require(e.lines("args").first)
        #expect(args.hasSuffix(#"--restricted --strict-mcp-config --mcp-config {"mcpServers":{}} --settings {"permissions":{"ask":["Bash"]}} "#))
        #expect(!args.contains("недоверенные"))
    }

    @Test func silentServerIsReportedAndTheAnswerGoesOn() async throws {
        let e = try env()
        let store = try mcpStore(e, limit: 0.7) { srv in [.init(name: "mute", kind: .stdio(command: srv, args: ["silent"]))] }
        let s = e.make(.files)
        s.filesMCP = store.hooks(for: e.folder.path)
        let start = Date()
        s.submit("что в папке")
        try await wait("ответ") { !s.isBusy }
        #expect(Date().timeIntervalSince(start) < 5 && e.launches == 1)
        #expect(texts(s, .info).contains("Сервер «mute» в этом ответе недоступен: не ответил за 1 с"))
        #expect(e.lines("args").first?.contains(#"--mcp-config {"mcpServers":{}}"#) == true)
        // The next answer leaves the server out again and says so again.
        s.submit("а теперь?")
        try await wait("второй ответ") { !s.isBusy && e.launches == 2 }
        #expect(texts(s, .info).filter { $0.contains("«mute»") }.count == 2)
    }

    @Test func brokenListBlocksWritesWithABanner() throws {
        let e = try env()
        let url = e.dir.appendingPathComponent(FilesMCP.fileName)
        try Data("{broken".utf8).write(to: url)
        let store = FilesMCPStore(url: url, secrets: FilesMCP.MemorySecrets())
        #expect(store.problem != nil && StorageIssues.shared.messages.contains(store.problem!))
        #expect(throws: FilesMCPStore.Stopped.self) { try store.put(.init(name: "mail", kind: .http(url: "https://h"))) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let copy = try #require(try FileManager.default.contentsOfDirectory(atPath: e.dir.path).first { $0.contains("corrupt") })
        #expect(try Data(contentsOf: e.dir.appendingPathComponent(copy)) == Data("{broken".utf8))
        StorageIssues.shared.dismiss()
    }

    // MARK: Settings of the connections

    @Test func connectionOfTheFormGoesOnlyToItsFolder() async throws {
        let e = try env()
        let other = e.dir.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let store = try mcpStore(e) { _ in [] }
        let srv = e.dir.appendingPathComponent("mcp.sh").path
        try await store.save(FilesMCP.Draft(name: "mail", command: srv, fields: [.init(key: "TOKEN", value: "S3CRET-form")],
                                            folders: [e.folder.path]))
        #expect(store.active(for: other.path).isEmpty)
        let s = e.make(.files)
        s.filesMCP = store.hooks(for: e.folder.path)
        s.submit("что в папке")
        try await wait("ответ") { !s.isBusy }
        let args = try #require(e.lines("args").first)
        #expect(args.contains("--mcp-config /") && !args.contains("S3CRET"))
        // The other folder: the arguments are those without servers.
        let o = e.make(.files, cwd: other)
        o.filesMCP = store.hooks(for: other.path)
        o.submit("что в папке")
        try await wait("ответ 2") { !o.isBusy && e.launches == 2 }
        #expect(e.lines("args").last?.contains(#"--mcp-config {"mcpServers":{}}"#) == true)
        #expect(store.active(for: e.folder.path).map(\.state) == [.ok(tools: 2)])
    }

    @Test func revokedAlwaysAsksAgain() async throws {
        let e = try env()
        let store = try mcpStore(e) { srv in [.init(name: "mail", kind: .stdio(command: srv, args: []))] }
        let s = e.make(.files)
        s.filesMCP = store.hooks(for: e.folder.path)
        s.submit("MCP раз")
        try await wait("карточка") { !s.permissions.isEmpty }
        #expect(s.filesMCP?.describe(s.permissions[0]) == FilesMCP.Call(server: "mail", tool: "peek", sent: []))
        s.answer(s.permissions[0], allow: true, always: true)
        try await wait("send") { s.permissions.first?.tool == "mcp__mail__send" }
        s.answer(s.permissions[0], allow: true)
        try await wait("ответ") { !s.isBusy }
        let id = store.list.servers[0].id
        #expect(store.list.always(of: store.list.servers[0]) == ["peek"])
        try store.revoke(id, tool: "peek")
        s.submit("MCP два")
        try await wait("снова карточка") { !s.permissions.isEmpty }
        #expect(s.permissions[0].tool == "mcp__mail__peek")
        s.answer(s.permissions[0], allow: true)
        try await wait("второй peek") { s.permissions.first?.id != nil && s.permissions.first?.tool == "mcp__mail__peek" }
        s.stop()
    }

    @Test func brokenConnectionIsShownBeforeTheRequest() async throws {
        let e = try env()
        let store = try mcpStore(e, limit: 0.7) { srv in [.init(name: "mute", kind: .stdio(command: srv, args: ["silent"])),
                                                         .init(name: "gone", kind: .stdio(command: "/no/such/tt-mcp", args: []))] }
        #expect(store.active(for: e.folder.path).map(\.state) == [.unchecked, .unchecked])
        for s in store.list.servers { await store.check(s.id) }
        let states = store.active(for: e.folder.path).map(\.state)
        #expect(states.allSatisfy { if case .failed(let why) = $0 { !why.isEmpty } else { false } })
        #expect(states.first == .failed("не ответил за 1 с"))
        #expect(e.launches == 0)
    }
}
