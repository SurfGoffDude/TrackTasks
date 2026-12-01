import Darwin
import Foundation
import UniformTypeIdentifiers

/// One file or folder of a project of the «Файлы» mode.
public struct FilesItem: Identifiable, Equatable, Sendable {
    public var path: String
    /// Path from the project folder.
    public var rel: String
    public var isFolder: Bool
    public var isPackage: Bool
    public var size: Int64
    public var modified: Date
    public var kind: String
    /// Not downloaded from iCloud: never read without the user's action.
    public var inCloud: Bool

    public var id: String { rel }
    public var name: String { (rel as NSString).lastPathComponent }
    /// Folder it lies in, from the project folder; empty on the first level.
    public var parent: String { (rel as NSString).deletingLastPathComponent }
}

public enum FilesSort: String, CaseIterable, Sendable {
    case name, kind, size, date

    public var title: String {
        switch self {
        case .name: "Имя"
        case .kind: "Вид"
        case .size: "Размер"
        case .date: "Дата"
        }
    }
}

/// What was found in a project folder.
public struct FilesListing: Equatable, Sendable {
    public var items: [FilesItem] = []
    /// Not everything is shown: the limit or the depth was reached.
    public var truncated = false
    /// Subfolders that couldn't be read.
    public var unreadable: [String] = []
    public var problem: FilesProblem?

    public init() {}

    public var notice: String? {
        var parts: [String] = []
        if truncated { parts.append("Показано не всё: \(items.count) элементов, остальные не прочитаны") }
        if !unreadable.isEmpty { parts.append("Не удалось прочитать: \(unreadable.prefix(3).joined(separator: ", "))\(unreadable.count > 3 ? " и ещё \(unreadable.count - 3)" : "")") }
        return parts.isEmpty ? nil : parts.joined(separator: ". ")
    }
}

/// Reading and ordering of a folder. Only reads. Blocking: never call it on the main thread.
public enum FilesListings {
    public static let limit = 5000
    public static let maxDepth = 8

    /// Level by level, so that with a limit every folder still gets something.
    /// Hidden items and the folder's `tasks/` are skipped, packages are one item, links are neither shown nor followed.
    public static func walk(_ root: String, limit: Int = limit, depth: Int = maxDepth, cancelled: () -> Bool = { false }) -> FilesListing {
        var out = FilesListing()
        if let problem = FilesFolders.problem(root) {
            out.problem = problem
            return out
        }
        let base = URL(fileURLWithPath: root, isDirectory: true)
        var level = [""]
        for _ in 0..<depth where !level.isEmpty {
            var next: [String] = []
            for dir in level {
                if cancelled() { return out }
                let path = dir.isEmpty ? root : (root as NSString).appendingPathComponent(dir)
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else {
                    out.unreadable.append(dir.isEmpty ? (root as NSString).lastPathComponent : dir)
                    continue
                }
                // `tasks/` of the folder is the tracker's, not a document.
                for name in names.sorted() where !(dir.isEmpty && name == FilesTasks.folder) {
                    guard let item = item(base, dir, name) else { continue }
                    if out.items.count >= limit {
                        out.truncated = true
                        return out
                    }
                    out.items.append(item)
                    if item.isFolder, !item.isPackage, !item.inCloud { next.append(item.rel) }
                }
            }
            level = next
        }
        if !level.isEmpty { out.truncated = true }
        return out
    }

    private static func item(_ base: URL, _ dir: String, _ name: String) -> FilesItem? {
        let path = (base.path as NSString).appendingPathComponent(dir.isEmpty ? name : dir + "/" + name)
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        var shown = name
        var placeholder = false
        // Old iCloud placeholder: «.name.icloud».
        if name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > 8 {
            shown = String(name.dropFirst().dropLast(7))
            placeholder = true
        } else if name.hasPrefix(".") || st.st_flags & UInt32(UF_HIDDEN) != 0 {
            return nil
        }
        let isDir = st.st_mode & S_IFMT == S_IFDIR
        guard isDir || st.st_mode & S_IFMT == S_IFREG else { return nil }
        let package = isDir && (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]))?.isPackage == true
        let cloud = placeholder || st.st_flags & UInt32(SF_DATALESS) != 0
        return FilesItem(
            path: path, rel: dir.isEmpty ? shown : dir + "/" + shown, isFolder: isDir, isPackage: package,
            size: isDir ? 0 : Int64(st.st_size), modified: Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)),
            kind: kind(shown, folder: isDir, package: package), inCloud: cloud)
    }

    static func kind(_ name: String, folder: Bool, package: Bool) -> String {
        let ext = (name as NSString).pathExtension
        if package { return ext.isEmpty ? "Пакет" : "Пакет (\(ext))" }
        if folder { return "Папка" }
        if ext.isEmpty { return "Файл" }
        return UTType(filenameExtension: ext)?.localizedDescription ?? ext.uppercased()
    }

    /// Folders first, whatever the order; equal values go by name.
    public static func sorted(_ items: [FilesItem], by sort: FilesSort, ascending: Bool = true) -> [FilesItem] {
        func byName(_ a: FilesItem, _ b: FilesItem) -> Bool { a.name.localizedStandardCompare(b.name) == .orderedAscending }
        return items.sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            let r: ComparisonResult
            switch sort {
            case .name: r = a.name.localizedStandardCompare(b.name)
            case .kind: r = a.kind.localizedStandardCompare(b.kind)
            case .size: r = a.size < b.size ? .orderedAscending : a.size > b.size ? .orderedDescending : .orderedSame
            case .date: r = a.modified < b.modified ? .orderedAscending : a.modified > b.modified ? .orderedDescending : .orderedSame
            }
            if r == .orderedSame { return byName(a, b) }
            return (r == .orderedAscending) == ascending
        }
    }

    /// Without a query: the contents of `folder`. With a query: every found item whose name matches.
    public static func visible(_ items: [FilesItem], in folder: String, query: String, sort: FilesSort, ascending: Bool = true) -> [FilesItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = q.isEmpty
            ? items.filter { $0.parent == folder }
            : items.filter { $0.name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        return sorted(shown, by: sort, ascending: ascending)
    }
}
