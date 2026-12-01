import Foundation
import Testing
@testable import TrackTasksCore
@testable import TrackTasks

@MainActor @Suite(.serialized) struct FilesStoreTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("fs-\(UUID().uuidString)", isDirectory: true)
    let suite = "FilesStoreTests-\(UUID().uuidString)"
    let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        for d in ["code/cat/proj", "code2/cat/other", "files/a", "files/b", "single"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(d), withIntermediateDirectories: true)
        }
    }
    private func path(_ s: String) -> String { base.appendingPathComponent(s).standardizedFileURL.path }
    private func cleanUp() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: base)
    }

    /// `Store` itself can't be created in tests (it starts the user's queue); its settings and scan are checked.
    @Test func independentOfCode() async {
        defer { cleanUp() }
        defaults.set(path("code"), forKey: "rootPath")
        defaults.set([path("single")], forKey: "extraFolders")
        func code() -> [String] {
            Store.scan(root: URL(fileURLWithPath: defaults.string(forKey: "rootPath")!),
                       extras: defaults.stringArray(forKey: "extraFolders")!).map(\.folderName)
        }
        let before = code()
        #expect(before.contains("proj"))
        let files = FilesStore(defaults: defaults)
        files.root = path("files")
        files.add(URL(fileURLWithPath: path("single")))
        await files.reload().value
        #expect(files.folders.map(\.name) == ["a", "b", "single"])
        #expect(defaults.string(forKey: "rootPath") == path("code"))
        #expect(defaults.stringArray(forKey: "extraFolders") == [path("single")])
        #expect(code() == before)

        defaults.set(path("code2"), forKey: "rootPath")
        defaults.set([String](), forKey: "extraFolders")
        #expect(code() != before)
        let again = FilesStore(defaults: defaults)
        await again.reload().value
        #expect(again.root == path("files"))
        #expect(again.folders == files.folders)
    }

    @Test func remembersAndKeepsUnavailable() async throws {
        defer { cleanUp() }
        let files = FilesStore(defaults: defaults)
        #expect(files.isEmpty)
        files.root = path("files")
        files.add(URL(fileURLWithPath: path("single")))
        files.selected = path("files/b")
        await files.reload().value
        try FileManager.default.removeItem(atPath: path("files"))
        try FileManager.default.removeItem(atPath: path("single"))

        let again = FilesStore(defaults: defaults)
        #expect(again.folders.map(\.name) == ["a", "b", "single"])
        await again.reload().value
        #expect(again.rootProblem == .missing)
        #expect(again.folders.allSatisfy { $0.problem == .missing })
        #expect(again.selectedFolder?.name == "b")
        #expect(defaults.stringArray(forKey: "filesFolders")?.count == 1)
    }

    @Test func addAndRemoveDontTouchDisk() async throws {
        defer { cleanUp() }
        func disk() throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: base.path).sorted() }
        let before = try disk()
        let files = FilesStore(defaults: defaults)
        files.root = path("files")
        files.add(URL(fileURLWithPath: path("single")))
        await files.reload().value
        #expect(try disk() == before)
        files.remove(path("single"))
        await files.reload().value
        #expect(files.extras.isEmpty)
        #expect(files.selected == nil)
        #expect(try disk() == before)
    }

    @Test func writesOnlyOwnKeys() async {
        defer { cleanUp() }
        let files = FilesStore(defaults: defaults)
        files.root = path("files")
        files.add(URL(fileURLWithPath: path("single")))
        await files.reload().value
        #expect(Set((defaults.persistentDomain(forName: suite) ?? [:]).keys)
                == ["filesRoot", "filesFolders", "filesSelected", "filesSubfolders"])
    }

    @Test func rootChangeDropsItsSelection() async {
        defer { cleanUp() }
        let files = FilesStore(defaults: defaults)
        files.root = path("files")
        await files.reload().value
        // Already in the list: selected, not added to the separate folders.
        files.add(URL(fileURLWithPath: path("files/a")))
        #expect(files.extras.isEmpty)
        #expect(files.selected == path("files/a"))
        files.root = path("code")
        #expect(files.selected == nil)
        #expect(defaults.string(forKey: "filesSelected") == nil)
        files.selected = path("code/cat")
        files.root = nil
        #expect(files.selected == nil)

        files.add(URL(fileURLWithPath: path("single")))
        files.root = path("files")
        #expect(files.selected == path("single"))
    }

    @Test func search() async {
        defer { cleanUp() }
        let files = FilesStore(defaults: defaults)
        files.root = path("files")
        files.add(URL(fileURLWithPath: path("single")))
        await files.reload().value
        files.search = " SING "
        #expect(files.filtered.map(\.name) == ["single"])
        files.search = " "
        #expect(files.filtered.count == 3)
    }

    @Test func savedModes() {
        defer { cleanUp() }
        #expect(AppMode.saved(in: defaults) == .work)
        for (raw, mode) in [("work", AppMode.work), ("personal", .personal), ("files", .files), ("?", .work)] {
            defaults.set(raw, forKey: "appMode")
            #expect(AppMode.saved(in: defaults) == mode)
        }
    }

    /// Waits for the store to see what FSEvents brought.
    private func until(_ ok: () -> Bool) async {
        for _ in 0..<100 where !ok() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func tasksCreateEditTrashAndOutsideEdits() async throws {
        defer { cleanUp() }
        let files = FilesStore(defaults: defaults)
        files.add(URL(fileURLWithPath: path("single")))
        await files.reload().value
        #expect(files.tasks.isEmpty)
        let made = try #require(await files.createTask(title: "Сведи таблицы за квартал", files: ["Таблицы/"]))
        #expect(files.tasks.map(\.title) == ["Сведи таблицы за квартал"])
        #expect(files.tasks[0].files == ["Таблицы/"] && files.tasks[0].problems.isEmpty)

        var mine = files.tasks[0]
        mine.status = .doing
        guard case .saved = await files.saveTask(mine, base: files.tasks[0]) else { Issue.record("not saved"); return }
        #expect(files.tasks[0].status == .doing)

        // Claude or an editor changes the file: the store rereads it without a restart.
        let text = try String(contentsOf: made.url, encoding: .utf8)
        let outside = text.replacingOccurrences(of: #"(?m)^title: .*$"#, with: "title: Извне", options: .regularExpression)
        #expect(outside != text)
        try outside.write(to: made.url, atomically: true, encoding: .utf8)
        await until { files.tasks.first?.title == "Извне" }
        #expect(files.tasks.first?.title == "Извне")

        #expect(await files.trashTask(files.tasks[0]))
        #expect(files.tasks.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: made.url.path))
        // The folder doesn't become a project.
        #expect(try FileManager.default.contentsOfDirectory(atPath: path("single")) == ["tasks"])
    }

    @Test func otherFolderHasItsOwnTasks() async throws {
        defer { cleanUp() }
        let files = FilesStore(defaults: defaults)
        files.root = path("files")
        files.selected = path("files/a")
        await files.reload().value
        _ = try #require(await files.createTask(title: "В папке a"))
        files.selected = path("files/b")
        await files.reload().value
        #expect(files.tasks.isEmpty && files.tasksFolder == path("files/b"))
        files.selected = path("files/a")
        await files.reload().value
        #expect(files.tasks.map(\.title) == ["В папке a"])
    }

    /// The same folder in «Код» (scan of `Store`) and in «Файлы»: one set of tasks, no `about.md` and no git.
    @Test func sameTasksInCodeAndFiles() async throws {
        defer { cleanUp() }
        let files = FilesStore(defaults: defaults)
        files.add(URL(fileURLWithPath: path("code/cat/proj")))
        await files.reload().value
        _ = try #require(await files.createTask(title: "Отчёт по договорам"))
        _ = try #require(await files.createTask(title: "Сверка"))
        let code = try #require(Store.scan(root: URL(fileURLWithPath: path("code")), extras: []).first { $0.folderName == "proj" })
        #expect(Set(code.tasks.map(\.fileName)) == Set(files.tasks.map(\.fileName)))
        #expect(code.tasks.map(\.title).sorted() == files.tasks.map(\.title).sorted())
        let proj = path("code/cat/proj")
        #expect(!FileManager.default.fileExists(atPath: proj + "/about.md"))
        #expect(!FileManager.default.fileExists(atPath: proj + "/.git"))
    }
}
