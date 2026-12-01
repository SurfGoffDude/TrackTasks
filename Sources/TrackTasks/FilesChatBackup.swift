import Foundation
import TrackTasksCore

/// A copy of the folder before each run of the «Файлы» chat. Both calls block: never on the main thread.
/// Tests replace them.
struct FilesChatBackup: Sendable {
    var create: @Sendable (_ folder: URL, _ cancelled: @escaping () -> Bool) throws -> FilesBackup.Backup
    var finish: @Sendable (_ backup: FilesBackup.Backup) throws -> FilesChanges
    var restore: @Sendable (_ id: String, _ paths: [String]?, _ confirmed: [String: String]) throws -> FilesRestored = { _, _, _ in throw FilesBackup.Refusal.missing }
    var exists: @Sendable (_ id: String) -> Bool = { _ in false }

    static func live(_ backup: FilesBackup = FilesBackup()) -> FilesChatBackup {
        FilesChatBackup(create: { try backup.create(folder: $0, cancelled: $1) }, finish: { try backup.finish($0) },
                        restore: { try backup.restore($0, paths: $1, confirmed: $2) }, exists: { backup.exists($0) })
    }

    /// What didn't get into the copy, for the chat.
    static func skippedNote(_ skipped: [FilesSkipped]) -> String {
        let shown = skipped.prefix(5).map { "\($0.path) (\($0.reason == .cloud ? "не скачан из iCloud" : "не обычный файл"))" }
        return "В копию не попали: " + shown.joined(separator: ", ") + (skipped.count > 5 ? " и ещё \(skipped.count - 5)" : "")
    }
}

/// Stop of a copy that is being made on another thread.
final class BackupFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false
    var isSet: Bool { lock.withLock { set } }
    func cancel() { lock.withLock { set = true } }
}
