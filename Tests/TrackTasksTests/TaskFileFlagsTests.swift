import Foundation
import Testing
@testable import TrackTasks

/// The cached `source:`/`automation:` of a task file follow edits of the file.
@MainActor @Suite struct TaskFileFlagsTests {
    @Test func followsFileChanges() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tt-flags-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        try "---\ntitle: \"A\"\nstatus: todo\n---\n\nText\n".write(to: url, atomically: true, encoding: .utf8)
        #expect(TaskFileFlags.of(url.path) == .init(foreign: false, scheduled: false))
        #expect(TaskFileFlags.of(url.path) == .init(foreign: false, scheduled: false))
        try "---\ntitle: \"A\"\nstatus: todo\nsource: github#1\nautomation: nightly.md\n---\n\nText\n".write(to: url, atomically: true, encoding: .utf8)
        #expect(TaskFileFlags.of(url.path) == .init(foreign: true, scheduled: true))
        try FileManager.default.removeItem(at: url)
        #expect(TaskFileFlags.of(url.path) == nil)
    }


    /// Same size, rewritten in place right away: the nanosecond stamp still tells them apart.
    @Test func sameSizeEditRightAway() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tt-flags-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: url) }
        try "---\ntitle: \"A\"\nsource: \n---\n".write(to: url, atomically: false, encoding: .utf8)
        #expect(TaskFileFlags.of(url.path)?.foreign == false)
        try "---\ntitle: \"A\"\nsource:x\n---\n".write(to: url, atomically: false, encoding: .utf8)
        #expect(TaskFileFlags.of(url.path)?.foreign == true)
    }
}
