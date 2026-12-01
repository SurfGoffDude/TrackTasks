import Foundation
import AppKit
import TrackTasksCore

/// The files of one open project folder. The disk is read in the background; changes come from `FileWatcher`.
@Observable @MainActor
final class FilesListStore {
    let path: String
    private(set) var listing = FilesListing()
    private(set) var loaded = false
    /// Folder shown, from the project folder; empty: the top.
    var folder = ""
    var search = ""
    var sort = FilesSort.name
    var ascending = true
    /// Files and folders chosen in the list (paths from the project folder).
    var selection: Set<String> = []
    /// The one chosen item, for the preview; several chosen items have no preview.
    var selected: String? {
        get { selection.count == 1 ? selection.first : nil }
        set { selection = newValue.map { [$0] } ?? [] }
    }
    @ObservationIgnored private let list: @Sendable (String) -> FilesListing
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var generation = 0

    init(path: String, list: @escaping @Sendable (String) -> FilesListing = { FilesListings.walk($0) }) {
        self.path = path
        self.list = list
    }

    var visible: [FilesItem] { FilesListings.visible(listing.items, in: folder, query: search, sort: sort, ascending: ascending) }
    var selectedItem: FilesItem? { selected.flatMap { id in listing.items.first { $0.id == id } } }
    /// What the quick actions work on: the chosen paths in a stable order; empty means the whole folder.
    var scope: [String] { selection.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
    /// PowerPoint files of the project folder that can serve as a template.
    var templates: [String] {
        listing.items.filter { !$0.isFolder && !$0.isPackage && !$0.inCloud && ($0.rel as NSString).pathExtension.lowercased() == "pptx" }
            .map(\.rel).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    var isSearching: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Reads and starts watching; the watcher lives only while the folder is open.
    func start() {
        guard watcher == nil else { return }
        watcher = FileWatcher(paths: [path], latency: 0.5) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        reload()
    }

    func stop() {
        watcher = nil
        generation &+= 1
    }

    @discardableResult
    func reload() -> Task<Void, Never> {
        generation &+= 1
        let gen = generation, path = path, list = list
        return Task.detached(priority: .userInitiated) {
            let result = list(path)
            await MainActor.run {
                guard self.generation == gen else { return }
                self.listing = result
                self.loaded = true
                let known = Set(result.items.map(\.id))
                if !self.selection.isSubset(of: known) { self.selection.formIntersection(known) }
                if !self.folder.isEmpty, !result.items.contains(where: { $0.id == self.folder && $0.isFolder }) { self.folder = "" }
            }
        }
    }

    func open(_ item: FilesItem) {
        if item.isFolder && !item.isPackage && !item.inCloud {
            folder = item.rel
            search = ""
            selection = []
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: item.path))
        }
    }

    func up() {
        let parent = (folder as NSString).deletingLastPathComponent
        selection = [folder]
        folder = parent
    }

    func reveal(_ item: FilesItem) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
    }

    func copyPath(_ item: FilesItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.path, forType: .string)
    }
}
