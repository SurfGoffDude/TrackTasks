import Foundation

/// «Доверие Главному»: every project trusts «Главный» and the autopilot's merge, except those the person turned it off for.
/// Not `DangerMode`: it gives agents no rights. Lives in Application Support; nothing in a project's files can change it.
public struct ChiefTrust: Codable, Equatable, Sendable {
    public struct Grant: Codable, Equatable, Sendable {
        public var startedAt: Date
        /// `verify:` remembered at the first sight or confirmed by the person: a check changed later needs the person again.
        public var verify: String
        public init(startedAt: Date, verify: String) { self.startedAt = startedAt; self.verify = verify }
    }

    /// 1: only the projects in `grants` were trusted. 2: all but `disabled`.
    static let currentVersion = 2

    public var version = ChiefTrust.currentVersion
    /// The check of each trusted project, by normalized project path.
    public var grants: [String: Grant] = [:]
    /// Projects the person turned the trust off for, by normalized path.
    public var disabled: Set<String> = []
    public init() {}

    /// A file that can't be read: nobody is trusted, nothing can be turned on.
    public static let nobody: ChiefTrust = { var t = ChiefTrust(); t.version = 0; return t }()

    enum CodingKeys: String, CodingKey { case version, grants, disabled }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        grants = try c.decodeIfPresent([String: Grant].self, forKey: .grants) ?? [:]
        disabled = try c.decodeIfPresent(Set<String>.self, forKey: .disabled) ?? []
        // The old file: its projects keep their trust and their check, the rest are trusted by default now.
        if version == 1 { version = Self.currentVersion }
    }

    /// The file is understood: an unknown version means «not trusted».
    public var isValid: Bool { version == Self.currentVersion }

    public func isTrusted(_ project: String, now: Date) -> Bool { isValid && !disabled.contains(DangerMode.key(project)) }

    /// The remembered check; a clock moved back means none.
    public func grant(_ project: String, now: Date) -> Grant? {
        guard isTrusted(project, now: now), let g = grants[DangerMode.key(project)], g.startedAt <= now else { return nil }
        return g
    }

    /// `verify` — the project's check now.
    public func mayMerge(_ project: String, verify: String, now: Date) -> Bool {
        !verify.isEmpty && grant(project, now: now)?.verify == verify
    }

    /// The first sight of a trusted project: its check is remembered. False when nothing changed.
    public mutating func remember(_ project: String, verify: String, now: Date) -> Bool {
        let key = DangerMode.key(project)
        guard isTrusted(project, now: now), grants[key] == nil, !verify.isEmpty else { return false }
        grants[key] = Grant(startedAt: now, verify: verify)
        return true
    }

    /// Turning on again or confirming a changed check. `typed` must be the project's name: the person confirms which project it is.
    public mutating func enable(_ project: String, name: String, typed: String, verify: String, now: Date) -> Bool {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValid, !wanted.isEmpty, typed.trimmingCharacters(in: .whitespacesAndNewlines) == wanted, !verify.isEmpty else { return false }
        let key = DangerMode.key(project)
        disabled.remove(key)
        grants[key] = Grant(startedAt: now, verify: verify)
        return true
    }

    public mutating func disable(_ project: String) {
        let key = DangerMode.key(project)
        grants[key] = nil
        if isValid { disabled.insert(key) }
    }

    /// Missing file = everyone is trusted; corrupt, unreadable or of an unknown version = nobody.
    public static func load(_ url: URL) -> (trust: ChiefTrust, problem: String?) {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        let problem = "Файл \(url.lastPathComponent) не прочитан: доверие «Главному» выключено во всех проектах. Вернуть доверие по умолчанию — удалить файл."
        switch SafeJSON.load(ChiefTrust.self, from: url, decoder: dec) {
        case .missing: return (ChiefTrust(), nil)
        case .value(let v): return (v, v.isValid ? nil : problem)
        case .corrupt:
            // The broken file was moved aside; its place must not read as «missing = everyone» after a restart.
            try? nobody.save(url)
            return (.nobody, problem)
        case .unreadable: return (.nobody, problem)
        }
    }

    public func save(_ url: URL) throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        try SafeJSON.save(try enc.encode(self), to: url)
    }
}
