import CryptoKit
import Foundation

/// `deploy:` in about.md — how to deploy the project. One command: `deploy: ./deploy.sh` (target `default`).
/// Several, named: `deploy: {"prod": "make deploy", "staging": "./deploy.sh staging"}`. Runs only from the main folder.
public struct DeployTarget: Equatable, Sendable, Identifiable {
    public let name: String
    public let command: String
    public var id: String { name }
    public init(name: String, command: String) { self.name = name; self.command = command }
}

public enum DeployCommands {
    public static let defaultName = "default"
    /// A deploy that hangs is stopped.
    public static let timeout: TimeInterval = 30 * 60

    /// Targets by name.
    public static func parse(_ fields: [String: String]) -> [DeployTarget] {
        let raw = (fields["deploy"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }
        if raw.hasPrefix("{"), let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj.keys.sorted().compactMap { k in
                guard let c = (obj[k] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty else { return nil }
                return DeployTarget(name: k, command: c)
            }
        }
        let one = WorktreeScripts.clean(raw)
        return one.isEmpty ? [] : [DeployTarget(name: defaultName, command: one)]
    }

    public static func load(projectAt url: URL) -> [DeployTarget] {
        guard let text = try? String(contentsOf: url.appendingPathComponent("about.md"), encoding: .utf8) else { return [] }
        return parse(Frontmatter.parse(text).fields)
    }

    // MARK: Files of the command

    /// Files inside the project the command names (`./deploy.sh`, `scripts/x.sh`, `Makefile` for `make …`), relative and sorted.
    /// A guess: what those files call in turn isn't seen.
    public static func namedFiles(_ command: String, in folder: URL) -> [String] {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL.path
        var out = Set<String>()
        func add(_ word: String) {
            var w = word
            if let eq = w.firstIndex(of: "=") { w = String(w[w.index(after: eq)...]) }
            guard !w.isEmpty, !w.hasPrefix("-"), !w.hasPrefix("/"), !w.hasPrefix("~"), !w.contains("$"),
                  !w.split(separator: "/").contains("..") else { return }
            let full = folder.appendingPathComponent(w).resolvingSymlinksInPath().standardizedFileURL.path
            guard full.hasPrefix(root + "/") else { return }
            var dir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: full, isDirectory: &dir), !dir.boolValue else { return }
            out.insert(String(full.dropFirst(root.count + 1)))
        }
        let segments = command.split(whereSeparator: { ";|&()\n".contains($0) })
        for s in segments {
            let words = s.split(whereSeparator: { $0 == " " || $0 == "\t" })
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }.filter { !$0.isEmpty }
            guard let first = words.first else { continue }
            words.forEach(add)
            switch (first as NSString).lastPathComponent {
            case "make", "gmake": ["GNUmakefile", "makefile", "Makefile"].forEach(add)
            case "npm", "pnpm", "yarn", "bun": add("package.json")
            case "just": ["justfile", "Justfile"].forEach(add)
            default: break
            }
        }
        return out.sorted()
    }

    /// SHA-256 of each file; "" = can't be read.
    public static func fingerprint(_ files: [String], in folder: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: files.map { f in
            let d = try? Data(contentsOf: folder.appendingPathComponent(f))
            return (f, d.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? "")
        })
    }
}

/// What the person confirmed: per project and target, the exact command and the files it names as they were.
public struct DeployApprovals: Codable, Equatable, Sendable {
    public struct Record: Codable, Equatable, Sendable {
        public var command: String
        public var files: [String: String]
    }

    public enum Status: Equatable, Sendable {
        case new, confirmed, commandChanged
        /// Files named in the command changed since the confirmation.
        case filesChanged([String])
        public var isConfirmed: Bool { self == .confirmed }
        public var text: String {
            switch self {
            case .new: "команда не подтверждена"
            case .confirmed: "подтверждена"
            case .commandChanged: "команда изменилась после подтверждения"
            case .filesChanged(let f): "изменились файлы команды: " + f.joined(separator: ", ")
            }
        }
    }

    public var byProject: [String: [String: Record]] = [:]
    public init() {}

    static func key(_ project: URL) -> String { project.standardizedFileURL.path }

    /// `files`: `DeployCommands.fingerprint` of the files the command names now.
    public func status(_ t: DeployTarget, project: URL, files: [String: String]) -> Status {
        guard let r = byProject[Self.key(project)]?[t.name] else { return .new }
        guard r.command == t.command else { return .commandChanged }
        let changed = Set(r.files.keys).union(files.keys).filter { r.files[$0] != files[$0] }.sorted()
        return changed.isEmpty ? .confirmed : .filesChanged(changed)
    }

    public mutating func approve(_ t: DeployTarget, project: URL, files: [String: String]) {
        byProject[Self.key(project), default: [:]][t.name] = Record(command: t.command, files: files)
    }
}

/// May the deploy start now. Pure: the facts are collected by the app.
public enum DeployGate {
    public struct Facts: Sendable {
        public var status: DeployApprovals.Status
        /// The main folder is a container's: its code never runs on the host.
        public var container: Bool
        /// `DirtyFiles.significant` of the main folder.
        public var dirty: [String]
        /// `GitBranches.operation`: merge, rebase…
        public var operation: String?
        /// HEAD of the main folder; "" = no git.
        public var commit: String
        /// `verify:` of about.md.
        public var verify: String
        /// nil = not checked for this commit yet.
        public var verifyPassed: Bool?
        /// Another deploy of the project goes on.
        public var running: Bool
        /// A deploy of this target was cut off by a restart: the person decides what came of it.
        public var unknown: Bool

        public init(status: DeployApprovals.Status, container: Bool, dirty: [String], operation: String?, commit: String, verify: String,
                    verifyPassed: Bool?, running: Bool, unknown: Bool) {
            self.status = status; self.container = container; self.dirty = dirty; self.operation = operation; self.commit = commit
            self.verify = verify; self.verifyPassed = verifyPassed; self.running = running; self.unknown = unknown
        }
    }

    public enum Verdict: Equatable, Sendable {
        case allow
        /// The check of this commit is still to be run.
        case needsVerify
        case refuse(String)
    }

    public static func check(_ f: Facts) -> Verdict {
        if f.running { return .refuse("деплой проекта уже идёт") }
        if f.unknown { return .refuse("исход прошлого деплоя неизвестен: отметь, выполнен ли он") }
        if !f.status.isConfirmed { return .refuse(f.status.text) }
        if f.container { return .refuse("основная папка — контейнер: на хосте её код не запускается") }
        if f.commit.isEmpty { return .refuse("в папке проекта нет git") }
        if let op = f.operation { return .refuse("в основной папке идёт \(op)") }
        if !f.dirty.isEmpty { return .refuse("в основной папке незакоммичено: " + DirtyFiles.summary(f.dirty)) }
        if f.verify.isEmpty { return .refuse("в about.md нет verify") }
        switch f.verifyPassed {
        case nil: return .needsVerify
        case false?: return .refuse("verify для этого коммита не прошла")
        case true?: return .allow
        }
    }
}

/// Deploys on disk: written before each one starts. `started` left over after a restart is `unknown`.
public struct DeployLedger: Codable, Equatable, Sendable {
    public struct Record: Codable, Equatable, Identifiable, Sendable {
        public enum Outcome: String, Codable, Sendable { case started, succeeded, failed, unknown }
        public var id = UUID()
        public var project: String
        public var target: String
        public var command: String
        public var commit: String
        public var started: Date
        public var finished: Date?
        public var outcome = Outcome.started
        /// End of the output, cleaned.
        public var log = ""
        public init(project: String, target: String, command: String, commit: String, started: Date) {
            self.project = project; self.target = target; self.command = command; self.commit = commit; self.started = started
        }
    }

    static let limit = 100

    public var records: [Record] = []
    /// Project → "commit\nverify command" that passed.
    public var verified: [String: String] = [:]
    public init() {}

    public static func key(_ project: URL) -> String { DangerMode.key(project.path) }
    static func verifyKey(_ commit: String, _ command: String) -> String { commit + "\n" + command }

    public func last(_ project: URL, _ target: String) -> Record? {
        records.last { $0.project == Self.key(project) && $0.target == target }
    }

    public func isUnknown(_ project: URL, _ target: String) -> Bool {
        records.contains { $0.project == Self.key(project) && $0.target == target && $0.outcome == .unknown }
    }

    public func verifyPassed(_ project: URL, commit: String, command: String) -> Bool? {
        verified[Self.key(project)] == Self.verifyKey(commit, command) ? true : nil
    }

    public mutating func passed(_ project: URL, commit: String, command: String) {
        verified[Self.key(project)] = Self.verifyKey(commit, command)
    }

    public mutating func begin(_ r: Record) {
        records.append(r)
        // Only settled ones go.
        var extra = records.count - Self.limit
        records.removeAll { r in
            guard extra > 0, r.outcome != .started, r.outcome != .unknown else { return false }
            extra -= 1
            return true
        }
    }

    public mutating func finish(_ id: UUID, ok: Bool, log: String, now: Date) {
        guard let i = records.firstIndex(where: { $0.id == id && $0.outcome == .started }) else { return }
        records[i].outcome = ok ? .succeeded : .failed
        records[i].finished = now
        records[i].log = log
    }

    /// The person found out what came of a deploy cut off by a restart.
    public mutating func resolve(_ id: UUID, happened: Bool, now: Date) {
        guard let i = records.firstIndex(where: { $0.id == id && $0.outcome == .unknown }) else { return }
        records[i].outcome = happened ? .succeeded : .failed
        records[i].finished = now
        records[i].log += "\n[исход отметил человек: \(happened ? "выполнен" : "не выполнен")]"
    }

    /// After a restart: whoever ran it is gone.
    public mutating func recover() {
        for i in records.indices where records[i].outcome == .started { records[i].outcome = .unknown }
    }

    public static func load(_ url: URL) -> (ledger: DeployLedger, problem: String?) {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        switch SafeJSON.load(DeployLedger.self, from: url, decoder: dec) {
        case .missing: return (DeployLedger(), nil)
        case .value(var v):
            v.recover()
            return (v, nil)
        case .corrupt, .unreadable:
            return (DeployLedger(), "Файл \(url.lastPathComponent) не прочитан: деплой отключён до перезапуска, проверь, чем кончились прошлые деплои.")
        }
    }

    @discardableResult
    public func save(_ url: URL) throws -> String? {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        enc.outputFormatting = [.sortedKeys]
        return try SafeJSON.save(try enc.encode(self), to: url)
    }
}
