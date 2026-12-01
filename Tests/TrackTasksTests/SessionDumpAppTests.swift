import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

@MainActor @Suite struct SessionDumpAppTests {
    private let dir = URL(fileURLWithPath: "/private" + FileManager.default.temporaryDirectory.path)
        .appendingPathComponent("tt-dumpapp-\(UUID().uuidString)")

    private func write(_ rel: String, _ data: Data = Data("x".utf8)) throws {
        let u = dir.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: u)
    }

    @Test func gitInitAndActivitySkipOurDumpsOnly() throws {
        try write("main.py")
        let big = Data(count: GitInit.maxFileSize + 1)
        try write("sessions/big.bin", big)
        #expect(GitInit.riskyFiles(dir) == ["sessions/big.bin"])
        try FileManager.default.removeItem(at: dir.appendingPathComponent("sessions"))

        _ = try SessionDump.run(project: dir, name: "p", sessions: [])
        try write("sessions/chats/big.jsonl", big)
        let code = try #require(Activity.lastModified(dir))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)],
                                              ofItemAtPath: dir.appendingPathComponent("sessions/chats/big.jsonl").path)
        #expect(Activity.lastModified(dir) == code)
        #expect(GitInit.riskyFiles(dir).isEmpty)
        _ = GitInit.ensure(dir)
        #expect(Git.run(["ls-files", "sessions"], in: dir)?.isEmpty != false)
        let ignore = try String(contentsOf: dir.appendingPathComponent(".gitignore"), encoding: .utf8)
        #expect(ignore.contains("\n/sessions/\n") && !ignore.contains("big.jsonl"))
    }

    @Test func jobWithoutSessionFileIsPartial() throws {
        let j = Job(kind: .runTask, title: "Т", projectID: nil, projectName: "p", cwd: dir, prompt: "сделай", systemPrompt: "sys",
                    taskPath: "/p/tasks/t.md")
        j.log = ["готово"]
        var src = j.dumpSource(agent: "Codex", kind: "Выполнение")
        let p = try #require(src.make())
        #expect(p.id == j.id.uuidString && p.task == "t.md" && p.snapshot.partial)

        try write("claude/x/s1.jsonl", Data((#"{"type":"user","message":{"content":[{"type":"text","text":"раз"}]}}"# + "\n").utf8))
        src.snapshot.session = "s1"
        src.snapshot.root = dir.appendingPathComponent("claude")
        #expect(src.make() == nil)
    }
}
