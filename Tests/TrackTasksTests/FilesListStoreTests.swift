import Foundation
import Testing
@testable import TrackTasksCore
@testable import TrackTasks

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var flags: [Bool] = []
    func add(_ onMain: Bool) { lock.lock(); flags.append(onMain); lock.unlock() }
    var all: [Bool] { lock.lock(); defer { lock.unlock() }; return flags }
}

@MainActor @Suite(.serialized) struct FilesListStoreTests {
    @Test func readsTheDiskOffTheMainThread() async {
        let seen = Seen()
        let store = FilesListStore(path: "/p") { path in
            seen.add(Thread.isMainThread)
            var l = FilesListing()
            l.items = [FilesItem(path: path + "/a.txt", rel: "a.txt", isFolder: false, isPackage: false, size: 1,
                                 modified: Date(), kind: "Текст", inCloud: false)]
            return l
        }
        #expect(!store.loaded)
        await store.reload().value
        #expect(seen.all == [false])
        #expect(store.loaded && store.visible.map(\.rel) == ["a.txt"])
    }

    @Test func staleResultIsDroppedAndSelectionFollowsTheDisk() async {
        let store = FilesListStore(path: "/p") { _ in FilesListing() }
        store.selected = "gone.txt"
        store.folder = "gone"
        await store.reload().value
        #expect(store.selected == nil && store.folder == "")
        let old = store.reload()
        store.stop()
        await old.value
        #expect(!store.loaded || store.listing.items.isEmpty)
    }

    @Test func realFolderListedAndFolderNavigation() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("fls-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: base) }
        try FileManager.default.createDirectory(atPath: base + "/d", withIntermediateDirectories: true)
        try "x".write(toFile: base + "/d/f.txt", atomically: true, encoding: .utf8)
        let store = FilesListStore(path: base)
        await store.reload().value
        #expect(store.visible.map(\.rel) == ["d"])
        store.open(store.visible[0])
        #expect(store.folder == "d" && store.visible.map(\.rel) == ["d/f.txt"])
        store.up()
        #expect(store.folder == "" && store.selected == "d")
    }
}
