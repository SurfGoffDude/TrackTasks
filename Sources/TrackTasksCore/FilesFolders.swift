import Foundation

/// Why a folder of the «Файлы» mode can't be read.
public enum FilesProblem: Equatable, Sendable {
    case missing, diskOffline, notFolder, noMacOSAccess, noPermission
    case other(String)

    public var text: String {
        switch self {
        case .missing: "Папка не найдена: удалена или перемещена"
        case .diskOffline: "Диск не подключён"
        case .notFolder: "Это не папка"
        case .noMacOSAccess: "Нет доступа: разреши его в Системных настройках → Конфиденциальность и безопасность → Файлы и папки"
        case .noPermission: "Нет прав на чтение папки"
        case .other(let s): s
        }
    }
}

/// A project of the «Файлы» mode.
public struct FilesFolder: Identifiable, Equatable, Sendable {
    public let path: String
    /// Added on its own, not found in the main folder.
    public let isExtra: Bool
    public var problem: FilesProblem?

    public init(path: String, isExtra: Bool, problem: FilesProblem? = nil) {
        self.path = path
        self.isExtra = isExtra
        self.problem = problem
    }

    public var id: String { path }
    public var name: String { (path as NSString).lastPathComponent }
}

public struct FilesScan: Equatable, Sendable {
    public var rootProblem: FilesProblem?
    /// Subfolders of the main folder; the last known ones while it is unavailable.
    public var subfolders: [String]
    public var folders: [FilesFolder]
}

/// Folders of the «Файлы» mode. Only reads, never creates anything in them.
public enum FilesFolders {
    /// The same folder, one inside the other.
    public static func overlap(_ a: String, _ b: String) -> Bool {
        func inside(_ p: String, _ f: String) -> Bool { p == f || p.hasPrefix(f == "/" ? "/" : f + "/") }
        return inside(a, b) || inside(b, a)
    }

    /// The list without touching the disk.
    public static func known(subfolders: [String], extras: [String]) -> [FilesFolder] {
        var seen = Set<String>()
        return (subfolders.map { FilesFolder(path: $0, isExtra: false) } + extras.map { FilesFolder(path: $0, isExtra: true) })
            .filter { seen.insert($0.path).inserted }
    }

    /// `known` — subfolders seen last time, kept while the main folder is unavailable.
    /// Only folders the user picked are opened: opening every subfolder of e.g. `~` would raise a macOS prompt for each.
    public static func scan(root: String?, extras: [String], known: [String], selected: String?) -> FilesScan {
        let rootProblem = root.flatMap(problem)
        var subfolders: [String] = []
        if let root { subfolders = rootProblem == nil ? self.subfolders(root) : known }
        var folders = subfolders.map { path in
            FilesFolder(path: path, isExtra: false,
                        problem: rootProblem ?? (path == selected ? problem(path) : access(path, R_OK | X_OK) == 0 ? nil : .noPermission))
        }
        // The selected subfolder was deleted: shown with the reason.
        if let root, let selected, !subfolders.contains(selected), !extras.contains(selected),
           (selected as NSString).deletingLastPathComponent == root {
            folders.append(FilesFolder(path: selected, isExtra: false, problem: rootProblem ?? problem(selected)))
        }
        folders += extras.map { FilesFolder(path: $0, isExtra: true, problem: problem($0)) }
        var seen = Set<String>()
        folders = folders.filter { seen.insert(URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path).inserted }
        return FilesScan(rootProblem: rootProblem, subfolders: subfolders, folders: folders)
    }

    public static func problem(_ path: String) -> FilesProblem? {
        if let d = opendir(path) {
            closedir(d)
            return nil
        }
        return problem(path, code: errno)
    }

    static func problem(_ path: String, code: Int32) -> FilesProblem {
        switch code {
        case ENOENT:
            let parts = path.split(separator: "/")
            if parts.count > 1, parts[0] == "Volumes", !FileManager.default.fileExists(atPath: "/Volumes/\(parts[1])") {
                return .diskOffline
            }
            return .missing
        case ENOTDIR: return .notFolder
        case EPERM: return .noMacOSAccess
        case EACCES: return .noPermission
        case let e: return .other(String(cString: strerror(e)))
        }
    }

    /// Visible folders of the first level; packages and symbolic links are not projects.
    private static func subfolders(_ root: String) -> [String] {
        let base = URL(fileURLWithPath: root, isDirectory: true)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isHiddenKey, .isPackageKey]
        return ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [])
            .filter { name in
                guard !name.hasPrefix("."),
                      let v = try? base.appendingPathComponent(name).resourceValues(forKeys: keys) else { return false }
                return v.isDirectory == true && v.isHidden != true && v.isPackage != true
            }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { (root as NSString).appendingPathComponent($0) }
    }
}
