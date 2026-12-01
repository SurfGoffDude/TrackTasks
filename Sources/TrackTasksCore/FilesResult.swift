import Foundation

/// The card under an answer of the «Файлы» chat: what the run changed, as the comparison with the copy saw it.
/// Saved in the chat, so it only holds what is needed to show it and to find the copy.
public struct FilesResult: Codable, Equatable, Sendable {
    /// Id of the copy; nil — the run went without one.
    public var backup: String?
    public var changes: FilesChanges
    /// Not kept in the chat: a huge list would swell the file. «Вернуть всё» still takes them all from the copy.
    public var omitted: Int?

    public static let kept = 300

    public init(backup: String?, changes: FilesChanges) {
        self.backup = backup
        var c = changes
        // The folder's tasks are not results of the run; «Вернуть всё» still takes them from the copy.
        c.all.removeAll { FilesTasks.isTasks($0.path) }
        c.unverified.removeAll(where: FilesTasks.isTasks)
        if c.all.count > Self.kept {
            omitted = c.all.count - Self.kept
            c.all = Array(c.all.prefix(Self.kept))
        }
        self.changes = c
    }

    public enum Group: Int, CaseIterable, Sendable {
        /// An original file that was there before the run.
        case source, newResult, newOther, changedResult, deleted

        public var title: String {
            switch self {
            case .source: "Изменены исходные файлы"
            case .newResult: "Новые в «\(FilesAction.resultsFolder)/»"
            case .newOther: "Новые вне «\(FilesAction.resultsFolder)/»"
            case .changedResult: "Изменены в «\(FilesAction.resultsFolder)/»"
            case .deleted: "Удалены"
            }
        }
        /// Said in words next to the file, not only by colour.
        public var badge: String {
            switch self {
            case .source: "исходный изменён"
            case .newResult, .newOther: "новый"
            case .changedResult: "изменён"
            case .deleted: "удалён"
            }
        }
    }

    public static func inResults(_ path: String) -> Bool {
        path == FilesAction.resultsFolder || path.hasPrefix(FilesAction.resultsFolder + "/")
    }

    public static func group(_ c: FilesChange) -> Group {
        switch c.kind {
        case .deleted: .deleted
        case .new: inResults(c.path) ? .newResult : .newOther
        case .changed: inResults(c.path) ? .changedResult : .source
        }
    }

    public var groups: [(group: Group, items: [FilesChange])] {
        Group.allCases.compactMap { g in
            let items = changes.all.filter { Self.group($0) == g }
            return items.isEmpty ? nil : (g, items)
        }
    }

    public var summary: String {
        let c = changes, total = c.all.count + (omitted ?? 0)
        var parts: [String] = []
        let source = c.all.filter { Self.group($0) == .source }.count
        if source > 0 { parts.append("изменено исходных: \(source)") }
        let rest = c.changed.count - source
        if rest > 0 { parts.append("изменено: \(rest)") }
        if !c.new.isEmpty { parts.append("новых: \(c.new.count)") }
        if !c.deleted.isEmpty { parts.append("удалено: \(c.deleted.count)") }
        if let omitted { parts.append("ещё \(omitted) не показано") }
        return "Файлы: " + (total == 0 ? "без изменений" : parts.joined(separator: ", "))
    }

    /// nil: restoring is possible. `copyExists`: the copy is still in the storage.
    public func restoreBlock(copyExists: Bool) -> String? {
        guard backup != nil else { return "Запуск был без копии: вернуть нечем" }
        guard copyExists else { return "Копия уже убрана: вернуть нечем" }
        return nil
    }

    /// Opening it would run it: a program or a script Claude wrote is only shown in Finder.
    public static func runs(_ url: URL) -> Bool {
        let programs: Set<String> = ["app", "command", "tool", "sh", "zsh", "bash", "csh", "terminal", "scpt", "scptd", "applescript", "workflow",
                                     "action", "pkg", "mpkg", "jar", "jnlp", "py", "pl", "rb", "prefpane", "webloc", "inetloc", "fileloc", "mobileconfig"]
        if programs.contains(url.pathExtension.lowercased()) { return true }
        let a = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard a?[.type] as? FileAttributeType == .typeRegular else { return false }
        return ((a?[.posixPermissions] as? Int) ?? 0) & 0o111 != 0
    }

    /// Where an item lies, if it may be shown or opened: inside the folder, no links on the way and not a link itself.
    public static func openable(folder: URL, path: String) -> URL? {
        guard FilesTree.isSafe(path), !path.isEmpty else { return nil }
        let fm = FileManager.default
        var url = folder.resolvingSymlinksInPath()
        for part in path.split(separator: "/") {
            url = url.appendingPathComponent(String(part))
            guard let t = try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType,
                  t != .typeSymbolicLink else { return nil }
        }
        return url
    }
}
