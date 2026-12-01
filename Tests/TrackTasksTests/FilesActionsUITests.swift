import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// Quick actions of the «Файлы» chat: scope from the list, availability, the presentation form. A stand-in for claude, a temporary folder.
@MainActor @Suite("Файлы: быстрые действия", .serialized)
struct FilesActionsUITests {
    private static let script = #"""
    #!/bin/sh
    d=$(dirname "$0")
    n=$(($(cat "$d/count" 2>/dev/null || echo 0) + 1))
    echo $n > "$d/count"
    read init; read prompt
    printf '%s\n' "$prompt" >> "$d/prompts"
    echo '{"type":"system","subtype":"init","session_id":"s'$n'","model":"m","permissionMode":"default"}'
    echo '{"type":"assistant","session_id":"s'$n'","uuid":"u'$n'","message":{"model":"m","content":[{"type":"text","text":"ответ"}]}}'
    echo '{"type":"result","session_id":"s'$n'","is_error":false,"result":"ok"}'
    """#

    @MainActor private struct Env {
        let dir: URL, folder: URL, store: FilesStore
        var path: String { folder.path }
        var list: FilesListStore { store.list(for: path) }
        var prompts: String { (try? String(contentsOf: dir.appendingPathComponent("prompts"), encoding: .utf8)) ?? "" }
        var launches: Int { Int((try? String(contentsOf: dir.appendingPathComponent("count"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0") ?? 0 }
    }

    private func env() async throws -> Env {
        let fm = FileManager.default
        let d = fm.temporaryDirectory.appendingPathComponent("tt-fact-" + UUID().uuidString)
        let folder = d.appendingPathComponent("proj")
        try fm.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        for f in ["a.txt", "b.docx", "sub/c.xlsx", "Шаблон.pptx", "sub/Другой.PPTX", "d.pdf"] {
            try "x".write(to: folder.appendingPathComponent(f), atomically: true, encoding: .utf8)
        }
        let exe = d.appendingPathComponent("claude")
        try Self.script.write(to: exe, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        let backup = FilesChatBackup.live(FilesBackup(store: d.appendingPathComponent("backups")))
        let store = FilesStore(defaults: UserDefaults(suiteName: "tt-fact-" + UUID().uuidString)!, historyRoot: d.appendingPathComponent("files-chats"),
                               backup: backup, executable: exe.path) {
            let p = ClaudeProcess()
            p.sessions = AppSessions(url: d.appendingPathComponent("a.json"))
            p.chatSessions = AppSessions(url: d.appendingPathComponent("c.json"))
            return p
        }
        let e = Env(dir: d, folder: folder, store: store)
        await e.list.reload().value
        return e
    }

    private func wait(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done(), "не дождались: \(what)")
    }

    // MARK: Scope

    @Test func selectionIsManyFilesAndPreviewIsOne() async throws {
        let e = try await env()
        #expect(e.list.scope.isEmpty && e.list.selected == nil)
        e.list.selection = ["sub/c.xlsx", "a.txt"]
        #expect(e.list.scope == ["a.txt", "sub/c.xlsx"] && e.list.selected == nil && e.list.selectedItem == nil)
        e.list.selection = ["a.txt"]
        #expect(e.list.selected == "a.txt" && e.list.selectedItem?.name == "a.txt")
        e.list.selected = "b.docx"
        #expect(e.list.scope == ["b.docx"])
        e.list.selection = ["a.txt", "gone.txt"]
        await e.list.reload().value
        #expect(e.list.scope == ["a.txt"])
    }

    @Test func templatesAreThePowerPointFilesOfTheFolder() async throws {
        let e = try await env()
        #expect(e.list.templates == ["sub/Другой.PPTX", "Шаблон.pptx"])
    }

    @Test func oneListPerFolder() async throws {
        let e = try await env()
        #expect(e.store.list(for: e.path) === e.list && e.store.list(for: "/other") !== e.list)
    }

    // MARK: Availability and buttons

    @Test func buttonsMatchTheRulesWithAndWithoutTheEnvironment() async throws {
        let e = try await env()
        let off = e.store.quickActions(folder: e.path, officeReady: false) {}
        #expect(off.map(\.title) == FilesAction.allCases.map(\.title))
        for a in off {
            let needs = ["Разобрать таблицу", "Презентация", "Отчёт", "Извлечь данные"].contains(a.title)
            #expect((a.blocked != nil) == needs && a.needsSettings == needs, "\(a.title)")
        }
        let on = e.store.quickActions(folder: e.path, officeReady: true) {}
        #expect(on.allSatisfy { $0.blocked == nil && !$0.needsSettings })
        // A chosen Word file blocks reading actions without the environment; a chosen PDF doesn't.
        e.list.selection = ["b.docx"]
        let word = e.store.quickActions(folder: e.path, officeReady: false) {}
        #expect(word.first { $0.title == "Краткое содержание" }?.blocked != nil)
        e.list.selection = ["d.pdf"]
        #expect(e.store.quickActions(folder: e.path, officeReady: false) {}.first { $0.title == "Краткое содержание" }?.blocked == nil)
    }

    @Test func compareNeedsTwoChosenFiles() async throws {
        let e = try await env()
        e.list.selection = ["a.txt"]
        let one = e.store.quickActions(folder: e.path, officeReady: true) {}.first { $0.title == "Сравнить" }
        #expect(one?.blocked != nil && one?.needsSettings == false)
        e.list.selection = ["a.txt", "d.pdf"]
        #expect(e.store.quickActions(folder: e.path, officeReady: true) {}.first { $0.title == "Сравнить" }?.blocked == nil)
    }

    @Test func withoutAnEnvironmentStoreTheActionsAreOff() async throws {
        let e = try await env()
        #expect(!e.store.officeReady)
        #expect(e.store.availability(of: .presentation, folder: e.path) != .available)
        #expect(e.store.availability(of: .letter, folder: e.path) == .available)
    }

    @Test func presentationButtonAsksTheFormAndOthersSend() async throws {
        let e = try await env()
        var asked = 0
        let actions = e.store.quickActions(folder: e.path, officeReady: true) { asked += 1 }
        actions.first { $0.title == "Презентация" }?.run()
        #expect(asked == 1 && e.launches == 0)
        actions.first { $0.title == "Письмо или заметка" }?.run()
        try await wait("запуск") { e.launches == 1 }
        #expect(asked == 1 && e.prompts.contains("Область: вся папка."))
    }

    // MARK: Prompt

    @Test func wholeFolderWithoutSelectionAndOnlyChosenFilesWith() async throws {
        let e = try await env()
        let all = try #require(e.store.request(.summary, folder: e.path, officeReady: true))
        #expect(all.contains("Область: вся папка.") && all.contains("Результаты/"))
        e.list.selection = ["sub/c.xlsx", "a.txt"]
        let some = try #require(e.store.request(.summary, folder: e.path, officeReady: true))
        #expect(some.contains("- \"a.txt\"") && some.contains("- \"sub/c.xlsx\"") && !some.contains("вся папка") && !some.contains("b.docx"))
    }

    @Test func presentationFormAnswersGoIntoThePrompt() async throws {
        let e = try await env()
        let form = FilesAction.Presentation(audience: "совет директоров", slides: 12, template: "sub/Другой.PPTX")
        let p = try #require(e.store.request(.presentation, folder: e.path, presentation: form, date: Date(timeIntervalSince1970: 0), officeReady: true))
        #expect(p.contains("Аудитория: \"совет директоров\"") && p.contains("Число слайдов: 12") && p.contains("Шаблон: \"sub/Другой.PPTX\""))
        #expect(p.contains("план слайдов") && p.contains("только после моего согласия") && p.contains("Результаты/"))
    }

    @Test func templateOutsideTheFolderIsDroppedAndSlidesAreClamped() async throws {
        let e = try await env()
        let form = FilesAction.Presentation(audience: "", slides: 500, template: "../чужой.pptx")
        let p = try #require(e.store.request(.presentation, folder: e.path, presentation: form, officeReady: true))
        #expect(!p.contains("Шаблон:") && !p.contains("чужой") && p.contains("Число слайдов: 40") && p.contains("Аудитория не указана"))
    }

    @Test func unavailableActionSendsNothing() async throws {
        let e = try await env()
        #expect(e.store.request(.presentation, folder: e.path, officeReady: false) == nil)
        #expect(!e.store.run(.presentation, folder: e.path, officeReady: false))
        e.list.selection = ["a.txt"]
        #expect(!e.store.run(.compare, folder: e.path, officeReady: true))
        try await Task.sleep(for: .milliseconds(200))
        #expect(e.launches == 0 && e.store.session(for: e.path).messages.isEmpty)
    }

    @Test func runSendsTheChosenFilesAndShowsAShortRequest() async throws {
        let e = try await env()
        e.list.selection = ["a.txt", "d.pdf"]
        let date = Date(timeIntervalSince1970: 86400 * 365)
        #expect(e.store.run(.compare, folder: e.path, date: date, officeReady: true))
        try await wait("запуск") { e.launches == 1 }
        let user = e.store.session(for: e.path).messages.first { $0.role == .user }
        #expect(user?.text == "Сравнить · файлов: 2")
        #expect(user?.prompt?.contains("- \"d.pdf\"") == true && user?.prompt?.contains(FilesStore.day(date)) == true)
        #expect(e.prompts.contains("- \"a.txt\""))
    }
}
