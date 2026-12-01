import Foundation
import TrackTasksCore

/// Secrets of the «Файлы» servers in the Keychain. Blocking: called off the main thread.
struct KeychainSecrets: FilesMCP.SecretStore {
    func secret(_ account: String) -> String? {
        let v = Keychain.get(service: FilesMCP.keychainService, account: account)
        return v.isEmpty ? nil : v
    }
    func store(_ value: String, account: String) -> Bool {
        Keychain.set(service: FilesMCP.keychainService, account: account, value)
    }
}

/// What a «Файлы» chat of one folder takes from the list of servers.
struct FilesMCPHooks {
    /// Checks the servers of the folder (off the main thread, within the limit) and gives their config.
    var prepare: @MainActor () async -> FilesMCP.Prepared
    /// Allowed «always» earlier: answered without a card.
    var isAlways: @MainActor (String) -> Bool
    /// «Всегда» may be offered: a read-only tool or a trusted server.
    var canAlways: @MainActor (String) -> Bool
    var remember: @MainActor (String) -> Void
    /// A tool of the list in plain words, for the permission card.
    var describe: @MainActor (PermissionRequest) -> FilesMCP.Call? = { _ in nil }
}

/// The list of servers of the «Файлы» mode (`files-mcp.json`), the cache of their checks and «всегда».
@Observable @MainActor
final class FilesMCPStore {
    static let shared: FilesMCPStore = {
        // Configs with secrets left by a crash or kill: no run of this app uses them yet.
        try? FileManager.default.removeItem(at: OfficeAccess.mcpTempDir)
        return FilesMCPStore()
    }()

    struct Stopped: LocalizedError {
        var errorDescription: String? { "Список серверов MCP не прочитан: изменения не сохраняются до перезапуска" }
    }

    private(set) var list: FilesMCP.List
    /// The file is broken or unreadable: no server is connected and nothing is written.
    let problem: String?
    @ObservationIgnored private let url: URL
    @ObservationIgnored let secrets: FilesMCP.SecretStore
    @ObservationIgnored private let limit: TimeInterval
    /// Tools of the servers that answered, by fingerprint: until the record changes.
    private(set) var checked: [String: [MCPProbe.Tool]] = [:]
    /// Why the last check of a record failed, by fingerprint, without secrets.
    private(set) var failed: [String: String] = [:]
    /// Ids being checked by «Проверить».
    private(set) var checking: Set<UUID> = []

    init(url: URL = FilesMCP.defaultURL, secrets: FilesMCP.SecretStore = KeychainSecrets(), limit: TimeInterval = FilesMCP.probeLimit) {
        self.url = url
        self.secrets = secrets
        self.limit = limit
        let r = FilesMCP.load(url)
        list = r.list
        problem = r.problem
        if let p = r.problem { StorageIssues.shared.report(p) }
    }

    /// Written first, then kept.
    func change(_ body: (inout FilesMCP.List) throws -> Void) throws {
        if problem != nil { throw Stopped() }
        var next = list
        try body(&next)
        guard next != list else { return }
        if let warning = try FilesMCP.save(next, to: url) { StorageIssues.shared.report(warning) }
        list = next
    }

    func put(_ s: FilesMCP.Server) throws {
        if let why = FilesMCP.nameProblem(s.name, among: list.servers, id: s.id) { throw FilesMCP.Note(text: why) }
        try change { $0.put(s) }
    }

    // MARK: Import

    /// Servers of Claude Code of the person (`~/.claude.json`) and of `folder/.mcp.json`; only read.
    nonisolated static func candidates(home: URL = FileManager.default.homeDirectoryForCurrentUser, folder: String? = nil) -> [FilesMCP.Server] {
        FilesMCP.candidates(claudeJSON: try? Data(contentsOf: home.appendingPathComponent(".claude.json")),
                            projectMCP: folder.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0).appendingPathComponent(".mcp.json")) })
    }

    /// Copies of the picked ones: values go to the Keychain, names already taken are skipped. Returns the added ones.
    func add(imported picked: [FilesMCP.Server]) async throws -> [FilesMCP.Server] {
        let secrets = secrets, taken = list.servers
        let adopted = await Task.detached {
            picked.filter { FilesMCP.nameProblem($0.name, among: taken) == nil }.compactMap { FilesMCP.adopt($0, secrets: secrets) }
        }.value
        try change { l in adopted.forEach { l.put($0) } }
        return adopted
    }

    // MARK: A run

    func hooks(for folder: String) -> FilesMCPHooks {
        FilesMCPHooks(prepare: { [weak self] in await self?.prepare(folder: folder) ?? .init() },
                      isAlways: { [weak self] in self?.isAlways($0) ?? false },
                      canAlways: { [weak self] in self?.canAlways($0) ?? false },
                      remember: { [weak self] in self?.remember($0) },
                      describe: { [weak self] r in self.flatMap { FilesMCP.call(r.tool, title: r.title, in: $0.list) } })
    }

    func prepare(folder: String) async -> FilesMCP.Prepared {
        guard problem == nil else { return .init() }
        let servers = FilesMCP.servers(list, for: folder)
        guard !servers.isEmpty else { return .init() }
        let secrets = secrets, cache = checked, limit = limit
        let p = await Task.detached(priority: .userInitiated) {
            FilesMCP.prepare(servers, secrets: secrets, cache: cache, limit: limit, cwd: folder)
        }.value
        keep(p)
        return p
    }

    private func keep(_ p: FilesMCP.Prepared) {
        checked.merge(p.checked) { $1 }
        for f in p.checked.keys { failed[f] = nil }
        failed.merge(p.failed) { $1 }
        for f in p.failed.keys { checked[f] = nil }
    }

    func state(of s: FilesMCP.Server) -> FilesMCP.State {
        problem.map { .failed($0) } ?? FilesMCP.state(s, checked: checked, failed: failed)
    }

    /// Enabled connections of the folder with their state: shown before a request is sent.
    func active(for folder: String) -> [(server: FilesMCP.Server, state: FilesMCP.State)] {
        guard problem == nil else { return [] }
        return FilesMCP.servers(list, for: folder).map { ($0, state(of: $0)) }
    }

    // MARK: Settings

    /// «Проверить»: the server is started again, the cache of its record is not used.
    func check(_ id: UUID) async {
        guard problem == nil, let s = list.servers.first(where: { $0.id == id }), checking.insert(id).inserted else { return }
        defer { checking.remove(id) }
        var probe = s
        probe.enabled = true
        let secrets = secrets, limit = limit
        // A relative command of a project's `.mcp.json` is found from the folder of the connection.
        var cwd = FileManager.default.homeDirectoryForCurrentUser.path
        if case .only(let f) = s.folders, let first = f.first { cwd = first }
        let p = await Task.detached(priority: .userInitiated) {
            FilesMCP.prepare([probe], secrets: secrets, cache: [:], limit: limit, cwd: cwd)
        }.value
        keep(p)
    }

    /// Saves the form: new secrets go to the Keychain, the ones no longer used are removed.
    func save(_ draft: FilesMCP.Draft) async throws {
        if problem != nil { throw Stopped() }
        let secrets = secrets, others = list.servers
        let (s, replaced) = try await Task.detached { try draft.server(among: others, secrets: secrets) }.value
        let old = list.servers.first { $0.id == s.id }
        try put(s)
        if replaced { forget(s) }
        if let old { await drop(FilesMCP.dropped(old, s)) }
    }

    func setEnabled(_ id: UUID, _ on: Bool) throws { try edit(id) { $0.enabled = on } }
    func setTrusted(_ id: UUID, _ on: Bool) throws { try edit(id) { $0.trusted = on } }
    func setFolders(_ id: UUID, _ f: FilesMCP.Folders) throws { try edit(id) { $0.folders = f } }

    private func edit(_ id: UUID, _ body: (inout FilesMCP.Server) -> Void) throws {
        guard var s = list.servers.first(where: { $0.id == id }) else { return }
        body(&s)
        try change { $0.put(s) }
    }

    /// The next call of the tool asks again.
    func revoke(_ id: UUID, tool: String) throws { try change { $0.revoke(id, tool: tool) } }

    /// The record, its «всегда» and its secrets in the Keychain.
    func delete(_ id: UUID) async throws {
        guard let s = list.servers.first(where: { $0.id == id }) else { return }
        try change { $0.remove(id) }
        forget(s)
        await drop(FilesMCP.dropped(s, nil))
    }

    private func forget(_ s: FilesMCP.Server) {
        checked[s.fingerprint] = nil
        failed[s.fingerprint] = nil
    }

    private func drop(_ accounts: [String]) async {
        guard !accounts.isEmpty else { return }
        let secrets = secrets
        await Task.detached { for a in accounts { _ = secrets.store("", account: a) } }.value
    }

    func canAlways(_ tool: String) -> Bool {
        guard problem == nil, let (s, bare) = list.server(of: tool), s.enabled else { return false }
        return s.trusted || checked[s.fingerprint]?.contains { $0.name == bare && $0.readOnly } == true
    }

    func isAlways(_ tool: String) -> Bool { canAlways(tool) && list.isAlways(tool) }

    /// Kept by the app; nothing goes to the folder. Not saved — still allowed in this run of the app.
    func remember(_ tool: String) {
        guard canAlways(tool) else { return }
        do { try change { $0.allowAlways(tool) } } catch {
            StorageIssues.shared.report("Не удалось запомнить разрешение: \(error.localizedDescription)")
        }
    }
}

extension OfficeAccess {
    static var mcpTempDir: URL { FileManager.default.temporaryDirectory.appendingPathComponent("tracktasks-mcp", isDirectory: true) }

    /// One place for the config of a «Файлы» run: the document reader and the servers of the folder that answered.
    /// With servers the JSON (it has secrets) goes to a file readable only by the user, not into the command line.
    static func files(_ office: OfficeAccess?, _ mcp: FilesMCP.Prepared?) throws -> OfficeAccess? {
        guard let mcp, !mcp.servers.isEmpty else { return office }
        var a = office ?? OfficeAccess(tools: [], prompt: "")
        let json = FilesMCP.config(office: a.mcpConfig, servers: mcp.servers)
        let dir = mcpTempDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent(UUID().uuidString + ".json")
        guard FileManager.default.createFile(atPath: file.path, contents: Data(json.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw FilesMCP.Note(text: "Не удалось подготовить серверы MCP: временный файл не создан")
        }
        a.mcpConfig = file.path
        a.configFile = file
        a.prompt = [a.prompt, FilesMCP.prompt].filter { !$0.isEmpty }.joined(separator: "\n\n")
        return a
    }
}
