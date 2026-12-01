import Foundation
import Testing
@testable import TrackTasksCore
@testable import TrackTasks

/// «Задачи» of «Файлы»: quick add, the card's edit and its errors, the screen's words.
@MainActor @Suite("Файлы: экран задач", .serialized)
struct FilesTasksUITests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("fst-\(UUID().uuidString)", isDirectory: true)
    let suite = "FilesTasksUITests-\(UUID().uuidString)"
    let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: base.appendingPathComponent("Отчёты/Таблицы"), withIntermediateDirectories: true)
    }
    private var folder: URL { base.appendingPathComponent("Отчёты").standardizedFileURL }
    private func cleanUp() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: base)
    }
    private func store() async -> FilesStore {
        let files = FilesStore(defaults: defaults)
        files.add(folder)
        await files.reload().value
        return files
    }

    @Test func quickAddWritesFileWithNameAndFields() async throws {
        defer { cleanUp() }
        let files = await store()
        let made = try #require(await files.createTask(title: "  Сведи таблицы за квартал ", body: "Взять продажи и расходы"))
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("tasks").path)
        #expect(names == [made.fileName])
        #expect(made.fileName.range(of: #"^\d{8}-\d{6}-[a-z0-9-]+\.md$"#, options: .regularExpression) != nil, "\(made.fileName)")
        let text = try String(contentsOf: made.url, encoding: .utf8)
        let fields = Frontmatter.parse(text).fields
        #expect(Frontmatter.word(fields["title"]) == "Сведи таблицы за квартал" || fields["title"]?.contains("Сведи таблицы за квартал") == true)
        #expect(Frontmatter.word(fields["status"]) == "todo")
        #expect(Frontmatter.word(fields["priority"]) == "medium")
        #expect(Frontmatter.word(fields["created"]) == Codec.today())
        #expect(text.contains("Взять продажи и расходы"))
        #expect(files.tasks.map(\.title) == ["Сведи таблицы за квартал"] && files.tasks[0].problems.isEmpty)
        for key in FilesTasks.codeFields { #expect(fields[key] == nil, "\(key)") }
    }

    @Test func editChangesOnlyItsLines() async throws {
        defer { cleanUp() }
        let files = await store()
        _ = try #require(await files.createTask(title: "Сверка", body: "Сверить счета.\n\n- [ ] Выгрузить банк\n- [ ] Сравнить\n\n## Заметки\n- 01.11 10:00 — начато"))
        let t = try #require(files.tasks.first)
        // A comment and an unknown field written by a person stay.
        let original = try String(contentsOf: t.url, encoding: .utf8)
            .replacingOccurrences(of: "priority: medium", with: "priority: medium  # важно\nowner: Аня")
        try original.write(to: t.url, atomically: true, encoding: .utf8)
        await files.reloadTasks().value
        let editor = FilesTaskEditor(files: files, task: try #require(files.tasks.first))
        editor.draft.title = "Сверка счетов"
        editor.draft.body = MD.toggleTask(editor.draft.body, 1)
        editor.draft.files = ["Таблицы/"]
        #expect(await editor.save())
        #expect(editor.error == nil && !editor.changed)

        let after = try String(contentsOf: t.url, encoding: .utf8).components(separatedBy: "\n")
        let before = original.components(separatedBy: "\n")
        let removed = before.filter { !after.contains($0) }, added = after.filter { !before.contains($0) }
        #expect(removed == ["title: \"Сверка\"", "- [ ] Сравнить"] || removed == ["title: Сверка", "- [ ] Сравнить"], "\(removed)")
        #expect(added.count == 3 && added.contains("- [x] Сравнить") && added.contains { $0.hasPrefix("title:") && $0.contains("Сверка счетов") }
                && added.contains { $0.hasPrefix("files:") && $0.contains("Таблицы/") }, "\(added)")
        #expect(after.contains("priority: medium  # важно") && after.contains("owner: Аня"))
    }

    @Test func writeErrorIsShownAndFileNotCreatedAgain() async throws {
        defer { cleanUp() }
        let files = await store()
        let made = try #require(await files.createTask(title: "Письмо поставщику"))
        let editor = FilesTaskEditor(files: files, task: made)
        try FileManager.default.removeItem(at: made.url)
        editor.draft.title = "Письмо поставщику — срочно"
        #expect(await editor.save() == false)
        #expect(editor.error?.isEmpty == false)
        #expect(editor.changed, "the edit is kept for the person")
        #expect(!FileManager.default.fileExists(atPath: made.url.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("tasks").path).isEmpty)
    }

    @Test func descriptionLeadIsEditedApart() {
        let body = "Старое описание.\n\n- [ ] Пункт\n\n## Критерии готовности\n- [ ] Готово"
        #expect(FilesTaskText.lead(body) == "Старое описание.")
        #expect(FilesTaskText.setLead(body, "Новое") == "Новое\n\n- [ ] Пункт\n\n## Критерии готовности\n- [ ] Готово")
        #expect(FilesTaskText.lead("- [ ] Пункт") == "")
        #expect(FilesTaskText.setLead("- [ ] Пункт", "Текст") == "Текст\n\n- [ ] Пункт")
    }

    /// The screen is for a person without programming.
    @Test func screenHasNoServiceWords() throws {
        let banned = ["git", "worktree", "verify", "frontmatter", "ветк"]
        var texts = FilesSection.allCases.map(\.title) + FilesTaskWords.sizes.map(\.title)
            + [FilesTaskWords.emptyTitle, FilesTaskWords.emptyHint, FilesTaskWords.addPlaceholder, FilesTaskWords.addDetails]
        let kinds: [TaskProblem.Kind] = [.frontmatter, .missingCompleted, .fileName, .brokenDepend("x.md"), .parkedDepend("x.md"),
                                         .badParent("x.md"), .badRepo, .nameClash(.archive), .duplicate("x")]
            + ["status", "priority", "size", "created", "files", "verify", "repos", "worktree", "agent", "milestone", "workflow"].map { .field($0) }
        texts += kinds.map { FilesTaskWords.problem(TaskProblem($0, "")) }
        // And every string literal of the screen's source.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TrackTasks/FilesTasksView.swift")
        let code = try String(contentsOf: source, encoding: .utf8)
        let literals = try NSRegularExpression(pattern: #""([^"\\\n]|\\.)*""#)
            .matches(in: code, range: NSRange(code.startIndex..., in: code))
            .compactMap { Range($0.range, in: code).map { String(code[$0]) } }
        #expect(literals.count > 40)
        texts += literals.filter { $0.contains { $0.isLetter && !$0.isASCII } }
        for t in texts {
            for w in banned { #expect(!t.lowercased().contains(w), "«\(t)» содержит «\(w)»") }
        }
        // A real lint message of a code field is replaced with simple words.
        let lint = TaskLint.fileProblems(text: "---\ntitle: x\nstatus: todo\nverify: \"\"\nrepos: [~/a]\n---\n", fileName: "20261126-010101-x.md")
        for p in lint { #expect(!FilesTaskWords.problem(p).lowercased().contains("verify")) }
    }
}
