import Foundation

/// Tasks of a folder of the «Файлы» mode: `tasks/*.md` inside the folder, the same format and code as in «Код».
/// The folder doesn't become a project: no `about.md`, no `spectrack.md`, no git.
public enum FilesTasks {
    /// Service folder: not a document in the list, not a change in the result card, but kept in the copy.
    public static let folder = "tasks"

    /// Fields bound to code: not used in «Файлы» and not offered there. `files:` means the documents a task
    /// reads and changes, paths from the folder.
    public static let codeFields = ["repos", "verify", "milestone", "agent"]

    public static func url(in folder: URL) -> URL { folder.appendingPathComponent(Self.folder, isDirectory: true) }

    /// A path from the folder lies in `tasks/` (or is it).
    public static func isTasks(_ rel: String) -> Bool { rel == folder || rel.hasPrefix(folder + "/") }

    /// Task files a run wrote: `tasks/*.md` (not the archive or drafts), new or changed, from the folder.
    public static func written(_ c: FilesChanges) -> [String] {
        c.all.filter { ch in
            guard ch.kind != .deleted, !ch.isFolder, isTasks(ch.path), ch.path.hasSuffix(".md") else { return false }
            return ch.path.split(separator: "/").count == 2
        }.map(\.path).sorted()
    }

    /// Active tasks, checked against archive and drafts, as `Codec.project` reads them. Blocking.
    public static func read(_ folder: URL) -> [TaskItem] { Codec.tasks(in: url(in: folder)) }

    /// A new task of the folder; `files` — documents from the folder, bad paths are dropped.
    public static func new(title: String, body: String = "", files: [String] = [], in folder: URL,
                           today: String = Codec.today()) -> TaskItem {
        var t = TaskItem(url: url(in: folder), title: title.trimmingCharacters(in: .whitespacesAndNewlines), status: .todo,
                         priority: .medium, created: today, completed: "", body: body)
        t.files = files.filter(TaskFiles.isWritable)
        return t
    }

    /// FSEvents paths of `folder` that may change its tasks; a rescan or the folder itself counts too.
    public static func touches(_ paths: [String], folder: String, rescan: Bool = false) -> Bool {
        if rescan { return true }
        // FSEvents gives real paths (`/private/var/…`); `resolvingSymlinksInPath` would strip `/private` again.
        var roots: Set<String> = [folder]
        if let real = realpath(folder, nil) { roots.insert(String(cString: real)); free(real) }
        return paths.contains { p in
            roots.contains { r in p == r || p == r + "/" || p.hasPrefix(r + "/") && isTasks(String(p.dropFirst(r.count + 1))) }
        }
    }
}
