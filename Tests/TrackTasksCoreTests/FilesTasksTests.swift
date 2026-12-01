import Foundation
import Testing
@testable import TrackTasksCore

@Suite("FilesTasks")
struct FilesTasksTests {
    @Test func createdTaskReadsEditsInPlaceAndLints() throws {
        let b = try FilesBox()
        try b.put("Договоры/2026.docx", "x")
        let made = try TaskFile.create(FilesTasks.new(title: "Собери отчёт по договорам", body: "Свести суммы.\n",
                                                      files: ["Договоры/", "/abs", "../up"], in: b.dir), in: FilesTasks.url(in: b.dir))
        #expect(made.url.deletingLastPathComponent().lastPathComponent == "tasks")
        #expect(made.item.files == ["Договоры/"])
        let read = FilesTasks.read(b.dir)
        #expect(read.map(\.title) == ["Собери отчёт по договорам"])
        #expect(read[0].problems.isEmpty)

        var mine = read[0]
        mine.status = .done
        mine.body += "\n## Итог\nГотово.\n"
        let saved = try TaskFile.save(mine, base: read[0])
        #expect(saved.url.standardizedFileURL.path == made.url.standardizedFileURL.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: FilesTasks.url(in: b.dir).path) == [made.url.lastPathComponent])
        let text = try String(contentsOf: made.url, encoding: .utf8)
        #expect(TaskLint.fileProblems(text: text, fileName: made.url.lastPathComponent).isEmpty)
        let again = FilesTasks.read(b.dir)
        #expect(again[0].status == .done && !again[0].completed.isEmpty && again[0].problems.isEmpty)
        for f in FilesTasks.codeFields { #expect(!text.contains("\n\(f):")) }
    }

    @Test func listingHidesOnlyTopTasks() throws {
        let b = try FilesBox()
        try b.put("tasks/20261126-100000-a.md", "---\ntitle: a\nstatus: todo\n---\n")
        try b.put("Отчёты/tasks/план.txt", "x")
        try b.put("tasks.txt", "x")
        let rels = FilesListings.walk(b.dir.path).items.map(\.rel)
        #expect(!rels.contains { FilesTasks.isTasks($0) })
        #expect(rels.contains("Отчёты/tasks/план.txt") && rels.contains("tasks.txt"))
    }

    @Test func tasksChangesAreNotResultsButComeBackFromCopy() throws {
        let b = try FilesBox()
        try b.put("Отчёт.txt", "было")
        let task = try TaskFile.create(FilesTasks.new(title: "Сведи таблицы", in: b.dir), in: FilesTasks.url(in: b.dir))
        let before = try String(contentsOf: task.url, encoding: .utf8)
        let run = try b.backup.create(folder: b.dir)
        try b.put("Отчёт.txt", "Claude")
        try TaskFile.change(task.url) { $0.status = .doing }
        try b.put("tasks/20261126-120000-new.md", "---\ntitle: новая\nstatus: todo\n---\n")
        let changes = try b.backup.finish(run)
        #expect(changes.all.contains { $0.path == "tasks/" + task.url.lastPathComponent })

        let card = FilesResult(backup: run.id, changes: changes)
        #expect(card.changes.all.map(\.path) == ["Отчёт.txt"])
        #expect(!card.summary.contains("новых"))
        #expect(FilesResult(backup: run.id, changes: FilesChanges(all: changes.all.filter { FilesTasks.isTasks($0.path) })).changes.isEmpty)

        _ = try b.backup.restore(run.id)
        #expect(b.read("Отчёт.txt") == "было")
        #expect(try String(contentsOf: task.url, encoding: .utf8) == before)
        #expect(!b.exists("tasks/20261126-120000-new.md"))
    }

    @Test func sameTasksAsCodeAndNoProjectFiles() throws {
        let b = try FilesBox()
        _ = try TaskFile.create(FilesTasks.new(title: "Первая", in: b.dir), in: FilesTasks.url(in: b.dir))
        var second = FilesTasks.new(title: "Вторая", in: b.dir)
        second.depends = ["нет-такой.md"]
        _ = try TaskFile.create(second, in: FilesTasks.url(in: b.dir))
        let code = Codec.project(at: b.dir, category: "x").tasks
        let files = FilesTasks.read(b.dir)
        #expect(files == code)
        #expect(files.count == 2 && files.contains { !$0.problems.isEmpty })
        #expect(try FileManager.default.contentsOfDirectory(atPath: b.dir.path) == ["tasks"])
    }

    @Test func touches() {
        let f = "/Users/x/Docs"
        #expect(FilesTasks.touches(["/Users/x/Docs/tasks/a.md"], folder: f))
        #expect(FilesTasks.touches(["/Users/x/Docs/tasks"], folder: f))
        #expect(FilesTasks.touches(["/Users/x/Docs"], folder: f))
        #expect(!FilesTasks.touches(["/Users/x/Docs/Отчёт.docx", "/Users/x/Docs/a/tasks/b.md", "/Users/x/Docs2/tasks/a.md"], folder: f))
        #expect(FilesTasks.touches(["/Users/x/Docs/Отчёт.docx"], folder: f, rescan: true))
    }
}
