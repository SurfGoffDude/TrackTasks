import Foundation
import Testing
@testable import TrackTasksCore

@Suite struct FilesFoldersTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("ff-\(UUID().uuidString)").path

    private func dir(_ name: String) throws -> String {
        let path = (base as NSString).appendingPathComponent(name)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
    private func cleanUp() { try? FileManager.default.removeItem(atPath: base) }

    @Test func listsRootAndExtrasWithoutRepeatsAndHidden() throws {
        defer { cleanUp() }
        let root = try dir("root")
        let a = try dir("root/a"), b = try dir("root/b"), extra = try dir("other/c")
        _ = try dir("root/.hidden")
        _ = try dir("root/Some.app/Contents")
        var flagged = URL(fileURLWithPath: try dir("root/flagged"))
        var v = URLResourceValues()
        v.isHidden = true
        try flagged.setResourceValues(v)
        FileManager.default.createFile(atPath: root + "/file.txt", contents: nil)
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: extra)
        try FileManager.default.createSymbolicLink(atPath: base + "/to-a", withDestinationPath: a)
        let s = FilesFolders.scan(root: root, extras: [extra, b, extra, base + "/to-a"], known: [], selected: nil)
        #expect(s.folders == [FilesFolder(path: a, isExtra: false), FilesFolder(path: b, isExtra: false),
                              FilesFolder(path: extra, isExtra: true)])
        #expect(s.subfolders == [a, b])
        #expect(s.rootProblem == nil)
    }

    @Test func unavailableFoldersStayWithReason() throws {
        defer { cleanUp() }
        let root = try dir("root"), closed = try dir("root/closed"), file = base + "/file"
        FileManager.default.createFile(atPath: file, contents: nil)
        chmod(closed, 0)
        defer { chmod(closed, 0o755) }
        let gone = base + "/gone", disk = "/Volumes/\(UUID().uuidString)/x", deleted = root + "/deleted"
        let s = FilesFolders.scan(root: root, extras: [gone, disk, file], known: [], selected: deleted)
        #expect(s.folders.map(\.problem) == [.noPermission, .missing, .missing, .diskOffline, .notFolder])
        #expect(s.folders.map(\.path) == [closed, deleted, gone, disk, file])
        #expect(FilesFolders.problem(closed) == .noPermission)
    }

    @Test func errorCodes() {
        #expect(FilesFolders.problem("/x", code: EPERM) == .noMacOSAccess)
        #expect(FilesFolders.problem("/x", code: EACCES) == .noPermission)
        #expect(FilesFolders.problem("/x", code: EIO) == .other(String(cString: strerror(EIO))))
    }

    @Test func unavailableRootKeepsKnownSubfolders() {
        let root = base + "/gone"
        let s = FilesFolders.scan(root: root, extras: [], known: [root + "/a"], selected: nil)
        #expect(s.rootProblem == .missing)
        #expect(s.folders == [FilesFolder(path: root + "/a", isExtra: false, problem: .missing)])
        #expect(s.subfolders == [root + "/a"])
    }
}
