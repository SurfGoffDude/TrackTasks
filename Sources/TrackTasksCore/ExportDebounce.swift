import Foundation

/// Joins the changes of a project into one export: it is due `quiet` seconds after the last change, but not later than
/// `maxWait` after the first one, so a session written all the time still gets exported. Pure: time comes as an argument.
public struct ExportDebounce: Equatable, Sendable {
    public var quiet: TimeInterval
    public var maxWait: TimeInterval
    private var first: [String: Date] = [:]
    private var last: [String: Date] = [:]

    public init(quiet: TimeInterval = 30, maxWait: TimeInterval = 300) { self.quiet = quiet; self.maxWait = maxWait }

    public var isEmpty: Bool { first.isEmpty }
    public var keys: Set<String> { Set(first.keys) }

    public mutating func note(_ key: String, at now: Date) {
        if first[key] == nil { first[key] = now }
        last[key] = now
    }

    public mutating func drop(_ key: String) {
        first[key] = nil
        last[key] = nil
    }

    private func deadline(_ key: String) -> Date? {
        guard let f = first[key], let l = last[key] else { return nil }
        return min(l.addingTimeInterval(quiet), f.addingTimeInterval(maxWait))
    }

    /// The moment the nearest key becomes due; nil = nothing waits, so no timer is needed.
    public func nextDeadline() -> Date? { first.keys.compactMap(deadline).min() }

    /// Keys that are due now; they are forgotten.
    public mutating func due(at now: Date) -> [String] {
        let out = first.keys.filter { deadline($0).map { $0 <= now } ?? false }.sorted()
        for k in out { drop(k) }
        return out
    }
}

extension SessionLog {
    /// Id of the session a changed file under `~/.claude/projects` belongs to: `<dir>/<id>.jsonl`, or anything
    /// deeper in `<dir>/<id>/…` (subagents, tool results). nil for everything else.
    public static func sessionID(ofChanged path: String, root: String) -> String? {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/").map(String.init)
        if parts.count == 2, parts[1].hasSuffix(".jsonl") { return String(parts[1].dropLast(6)) }
        if parts.count >= 3 { return parts[1] }
        return nil
    }
}
