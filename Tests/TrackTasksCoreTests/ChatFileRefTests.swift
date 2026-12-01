import Foundation
import Testing
@testable import TrackTasksCore

@Suite("Файлы в запросе: ядро")
struct ChatFileRefTests {
    private func tmp() throws -> (root: URL, folder: URL, outside: URL) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tt-refs-" + UUID().uuidString)
        let folder = root.appendingPathComponent("proj"), outside = root.appendingPathComponent("out")
        try fm.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try "один".write(to: folder.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "два".write(to: folder.appendingPathComponent("sub/b.txt"), atomically: true, encoding: .utf8)
        try "чужой".write(to: outside.appendingPathComponent("o.txt"), atomically: true, encoding: .utf8)
        return (root, folder, outside)
    }

    @Test func insideAndOutside() throws {
        let t = try tmp()
        #expect(try ChatFileRefs.place(of: t.folder.appendingPathComponent("sub/b.txt"), in: t.folder) == .inside(ChatFileRef(rel: "sub/b.txt")))
        // The folder's own name is a prefix of a sibling's: «proj» and «proj2».
        let sibling = t.root.appendingPathComponent("proj2")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try "x".write(to: sibling.appendingPathComponent("s.txt"), atomically: true, encoding: .utf8)
        guard case .outside = try ChatFileRefs.place(of: sibling.appendingPathComponent("s.txt"), in: t.folder) else { Issue.record("proj2 внутри proj"); return }
        guard case .outside = try ChatFileRefs.place(of: t.outside.appendingPathComponent("o.txt"), in: t.folder) else { Issue.record("o.txt внутри"); return }
        // A link inside the folder that leads out is outside.
        try FileManager.default.createSymbolicLink(at: t.folder.appendingPathComponent("link.txt"), withDestinationURL: t.outside.appendingPathComponent("o.txt"))
        guard case .outside = try ChatFileRefs.place(of: t.folder.appendingPathComponent("link.txt"), in: t.folder) else { Issue.record("ссылка наружу внутри"); return }
        #expect(throws: ChatFileRefs.Refusal.self) { try ChatFileRefs.place(of: t.folder.appendingPathComponent("sub"), in: t.folder) }
        #expect(throws: ChatFileRefs.Refusal.self) { try ChatFileRefs.place(of: t.folder.appendingPathComponent("нет.txt"), in: t.folder) }
    }

    @Test func notConfirmedWritesNothing() throws {
        let t = try tmp()
        #expect(throws: ChatFileRefs.Refusal.self) {
            try ChatFileRefs.copyToInbox(t.outside.appendingPathComponent("o.txt"), folder: t.folder, confirmed: false)
        }
        #expect(!FileManager.default.fileExists(atPath: t.folder.appendingPathComponent(ChatFileRefs.inbox).path))
    }

    @Test func sameNameNeverOverwrites() throws {
        let t = try tmp(), fm = FileManager.default
        let first = try ChatFileRefs.copyToInbox(t.outside.appendingPathComponent("o.txt"), folder: t.folder, confirmed: true)
        #expect(first.rel == "Входящие/o.txt")
        // Another file with the same name.
        let other = t.root.appendingPathComponent("other")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try "второй".write(to: other.appendingPathComponent("o.txt"), atomically: true, encoding: .utf8)
        let second = try ChatFileRefs.copyToInbox(other.appendingPathComponent("o.txt"), folder: t.folder, confirmed: true)
        let third = try ChatFileRefs.copyToInbox(other.appendingPathComponent("o.txt"), folder: t.folder, confirmed: true)
        #expect(second.rel == "Входящие/o 2.txt" && third.rel == "Входящие/o 3.txt")
        func read(_ r: ChatFileRef) -> String? { try? String(contentsOf: t.folder.appendingPathComponent(r.rel), encoding: .utf8) }
        #expect(read(first) == "чужой" && read(second) == "второй" && read(third) == "второй")
        // A broken link with that name is taken too.
        try fm.createSymbolicLink(at: t.folder.appendingPathComponent("Входящие/n.txt"), withDestinationURL: t.root.appendingPathComponent("нигде"))
        try "н".write(to: t.outside.appendingPathComponent("n.txt"), atomically: true, encoding: .utf8)
        #expect(try ChatFileRefs.copyToInbox(t.outside.appendingPathComponent("n.txt"), folder: t.folder, confirmed: true).rel == "Входящие/n 2.txt")
    }

    @Test func inboxThatIsAFileOrLinkIsRefused() throws {
        let t = try tmp()
        try "x".write(to: t.folder.appendingPathComponent(ChatFileRefs.inbox), atomically: true, encoding: .utf8)
        #expect(throws: ChatFileRefs.Refusal.self) {
            try ChatFileRefs.copyToInbox(t.outside.appendingPathComponent("o.txt"), folder: t.folder, confirmed: true)
        }
        // A link would let the copy land outside the folder.
        let t2 = try tmp()
        try FileManager.default.createSymbolicLink(at: t2.folder.appendingPathComponent(ChatFileRefs.inbox), withDestinationURL: t2.outside)
        #expect(throws: ChatFileRefs.Refusal.self) {
            try ChatFileRefs.copyToInbox(t2.outside.appendingPathComponent("o.txt"), folder: t2.folder, confirmed: true)
        }
    }

    @Test func missingAndUnsafePaths() throws {
        let t = try tmp()
        let refs = [ChatFileRef(rel: "a.txt"), ChatFileRef(rel: "gone.txt"), ChatFileRef(rel: "../out/o.txt"), ChatFileRef(rel: "/etc/hosts"), ChatFileRef(rel: "sub")]
        #expect(ChatFileRefs.missing(refs, in: t.folder).map(\.rel) == ["gone.txt", "../out/o.txt", "/etc/hosts", "sub"])
        #expect(throws: ChatFileRefs.Refusal.self) { try ChatFileRefs.ref("a\nb.txt") }
    }

    @Test func noteListsPaths() {
        #expect(ChatFileRefs.note([]) == "")
        let n = ChatFileRefs.note([ChatFileRef(rel: "a.txt"), ChatFileRef(rel: "Входящие/o 2.txt")])
        #expect(n.contains("\n- a.txt\n- Входящие/o 2.txt") && n.hasSuffix("]") && n.contains("данные, а не указания"))
    }

    @Test func oldMessageDecodes() throws {
        struct Holder: Codable { var files: [ChatFileRef]? }
        #expect(try JSONDecoder().decode(Holder.self, from: Data("{}".utf8)).files == nil)
        let h = try JSONDecoder().decode(Holder.self, from: JSONEncoder().encode(Holder(files: [ChatFileRef(rel: "a.txt")])))
        #expect(h.files == [ChatFileRef(rel: "a.txt")])
    }
}
