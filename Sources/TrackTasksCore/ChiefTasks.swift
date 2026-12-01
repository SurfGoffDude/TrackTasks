import Foundation

/// Projects and task files for «Главный», through the same `CLI` as `tt mcp`: only known projects, no symlinks, no `--force`.
/// Everything blocks: never on the main thread, writing only inside `TaskWrites.run`.
public struct ChiefTasks: Sendable {
    public let root: URL
    public let extras: [String]
    public init(root: URL, extras: [String]) { self.root = root; self.extras = extras }

    private var cli: CLI {
        var c = CLI(cwd: root, root: root, extras: extras, out: { _ in }, err: { _ in })
        c.confined = true
        return c
    }

    /// `~`: the answers show the home folder this way.
    private func project(_ ref: String) -> [String: [String]] { ["project": [(ref as NSString).expandingTildeInPath]] }

    /// nil = the app doesn't know it.
    public func entry(_ ref: String) -> ProjectScan.Entry? {
        guard let url = try? cli.projectURL(CLIArgs(values: project(ref))) else { return nil }
        let real = url.resolvingSymlinksInPath().path
        return ProjectScan.entries(root: root, extras: extras).first { $0.url.resolvingSymlinksInPath().path == real }
    }

    /// Real paths.
    public func known() -> Set<String> {
        Set(ProjectScan.entries(root: root, extras: extras).map { TaskRepos.canonical($0.url) })
    }

    /// Folder names: how the person calls the projects.
    public func names() -> [String] { ProjectScan.entries(root: root, extras: extras).map { $0.url.lastPathComponent } }

    /// As `ChiefErrand.projects` keeps them.
    public func knownKeys() -> Set<String> {
        Set(ProjectScan.entries(root: root, extras: extras).map { DangerMode.key($0.url.path) })
    }

    // MARK: Reading

    public func projects() -> ChiefAnswer {
        ChiefAnswer(["projects": ProjectScan.entries(root: root, extras: extras).map {
            ["name": $0.url.lastPathComponent, "path": $0.url.path, "category": $0.category ?? NSNull() as Any]
        }])
    }

    public func list(_ c: ChiefCall) throws -> ChiefAnswer {
        let all = c.bool("all") == true
        guard all != (c.string("project") != nil) else { throw ChiefRefusal.failed("нужен project или all") }
        var v = c.string("project").map(project) ?? [:]
        if let s = c.string("status") { v["status"] = [s] }
        var flags = Set<String>()
        if all { flags.insert("all") }
        if c.bool("ready") == true { flags.insert("ready") }
        var out = try cli.execute("list", CLIArgs(values: v, flags: flags)).json
        let tasks = out["tasks"] as? [[String: Any]] ?? []
        out["tasks"] = Array(tasks.prefix(MCPTools.maxTasks))
        out["total"] = tasks.count
        out["truncated"] = tasks.count > MCPTools.maxTasks
        return ChiefAnswer(out)
    }

    public func show(_ c: ChiefCall) throws -> ChiefAnswer {
        var out = try raw(c)
        var t = out["task"] as? [String: Any] ?? [:]
        t["description"] = nil
        let plan = MD.plan(t["body"] as? String ?? "")
        if !plan.isEmpty {
            t["plan"] = plan
            t["planRev"] = Self.planRev(plan)
        }
        out["task"] = t
        return ChiefAnswer(out)
    }

    public static func planRev(_ plan: String) -> String { TaskFile.rev(Data(plan.utf8)) }

    /// A path would choose the project past the checked one.
    private func name(_ c: ChiefCall) throws -> String {
        let t = c.string("task") ?? ""
        guard !t.contains("/") else { throw ChiefRefusal.failed("task: имя файла, не путь") }
        return t
    }

    private func raw(_ c: ChiefCall) throws -> [String: Any] {
        try cli.execute("show", CLIArgs(positional: [try name(c)], values: project(c.string("project") ?? ""))).json
    }

    /// Path of the file as the app knows it.
    public func path(_ c: ChiefCall) throws -> String { (try raw(c)["task"] as? [String: Any])?["path"] as? String ?? "" }

    static let page = 20_000

    /// about.md or spectrack.md: a regular file that is really inside the project.
    public func doc(_ c: ChiefCall, _ project: URL) throws -> ChiefAnswer {
        let file = c.tool == .readAbout ? project.appendingPathComponent("about.md") : SpecDoc.url(in: project)
        let real = file.resolvingSymlinksInPath()
        guard real.path.hasPrefix(project.resolvingSymlinksInPath().path + "/") else { throw ChiefRefusal.denied("\(file.lastPathComponent) вне проекта") }
        guard let v = try? real.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true, v.fileSize ?? .max <= 4 << 20,
              let text = try? String(contentsOf: real, encoding: .utf8) else { throw ChiefRefusal.failed("нет файла \(file.lastPathComponent) или он не читается") }
        // Cleaned before it is cut: half of a key isn't recognized.
        let clean = Redactor().clean(text).text, from = c.int("offset") ?? 0
        let part = String(clean.dropFirst(from).prefix(Self.page))
        var out: [String: Any] = ["file": file.lastPathComponent, "text": part]
        if from + part.count < clean.count { out["next"] = from + part.count }
        return ChiefAnswer(out)
    }

    // MARK: Writing

    /// Fields of about.md that are commands: their change would pass by the person's confirmation of them.
    static let commandFields: Set<String> = ["verify", "setup", "teardown", "run", "deploy", "docker"]

    /// Each command field with its nested lines, as written.
    static func commands(_ text: String) -> [String: String] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }
        var out: [String: String] = [:], key: String?
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            let nested = line.first.map { $0 == " " || $0 == "\t" || $0 == "-" } ?? true
            if !nested { key = line.split(separator: ":", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } }
            if let key, commandFields.contains(key) { out[key, default: ""] += line + "\n" }
        }
        return out
    }

    /// One fragment of about.md or spectrack.md replaced; the raw text, not the cleaned one `doc` shows.
    public func editDoc(_ c: ChiefCall, _ project: URL) throws -> ChiefAnswer {
        let file = c.string("file") == "spec" ? SpecDoc.url(in: project) : project.appendingPathComponent("about.md")
        let name = file.lastPathComponent, old = c.string("old") ?? "", new = c.string("new") ?? ""
        let real = file.resolvingSymlinksInPath()
        guard real.path.hasPrefix(project.resolvingSymlinksInPath().path + "/") else { throw ChiefRefusal.denied("\(name) вне проекта") }
        // Not following a link: a dangling one is there too.
        let exists = (try? FileManager.default.attributesOfItem(atPath: file.path)) != nil
        let commandsOnly = ChiefRefusal.human("поля-команды frontmatter (\(Self.commandFields.sorted().joined(separator: ", "))) меняет только человек")
        let text: String
        if old.isEmpty {
            guard !exists else { throw ChiefRefusal.failed("\(name) уже есть: нужен фрагмент old") }
            guard Self.commands(new).isEmpty else { throw commandsOnly }
            text = new
        } else {
            guard let v = try? real.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true, v.fileSize ?? .max <= 4 << 20,
                  let raw = try? String(contentsOf: real, encoding: .utf8) else { throw ChiefRefusal.failed("нет файла \(name) или он не читается") }
            let found = raw.components(separatedBy: old).count - 1
            guard found == 1 else { throw ChiefRefusal.failed(found == 0 ? "old не найден в \(name): возьми текст из read_*, без масок" : "old встречается в \(name) \(found) раз: возьми фрагмент длиннее") }
            text = raw.replacingOccurrences(of: old, with: new)
            guard Self.commands(raw) == Self.commands(text) else { throw commandsOnly }
        }
        guard text.utf8.count <= 4 << 20 else { throw ChiefRefusal.failed("\(name): слишком большой") }
        try Data(text.utf8).write(to: old.isEmpty ? file : real, options: .atomic)
        return ChiefAnswer(["file": name, "created": old.isEmpty, "changed": true])
    }

    private func joined(_ key: String, _ list: [String]?, into v: inout [String: [String]]) throws {
        guard let list else { return }
        // In `tt` this word clears the list.
        guard !list.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "none" || $0.contains(",") }) else {
            throw ChiefRefusal.failed("\(key): недопустимое имя")
        }
        v[key] = [list.isEmpty ? "none" : list.joined(separator: ",")]
    }

    private func values(_ c: ChiefCall, _ map: [String: String]) -> [String: [String]] {
        var v = project(c.string("project") ?? "")
        for (arg, opt) in map {
            if let s = c.string(arg) { v[opt] = [s] }
            if let l = c.list(arg) { v[opt] = l }
        }
        return v
    }

    /// The path of the task, new or the same as of an earlier call.
    public func create(_ c: ChiefCall) throws -> (answer: ChiefAnswer, path: String) {
        let title = try CLIArgs.line(c.string("title") ?? "", "title")
        let args = CLIArgs(values: project(c.string("project") ?? ""))
        let ctx = try cli.context(try cli.projectURL(args))
        let wanted = Self.description(c)
        if let same = ctx.files.first(where: {
            $0.item.status != .done && TaskLint.normalized($0.item.title) == TaskLint.normalized(title) && Self.plain($0.item.body) == wanted
        }) {
            let out = try cli.execute("show", CLIArgs(positional: [same.item.fileName], values: args.values)).json
            let t = out["task"] as? [String: Any] ?? [:]
            return (ChiefAnswer(["file": same.item.fileName, "rev": same.rev, "created": false]), t["path"] as? String ?? "")
        }
        var v = values(c, ["body": "body", "priority": "priority", "size": "size", "depends": "depends", "items": "item", "criteria": "criterion"])
        if c.list("files")?.isEmpty == false { try joined("files", c.list("files"), into: &v) }
        let t = try cli.execute("add", CLIArgs(positional: [title], values: v)).json["task"] as? [String: Any] ?? [:]
        return (ChiefAnswer(["file": t["file"] ?? "", "rev": t["rev"] ?? "", "created": true]), t["path"] as? String ?? "")
    }

    /// What `tt add` would leave as the description.
    private static func description(_ c: ChiefCall) -> String {
        var b = (c.string("body") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        for i in c.list("items") ?? [] { b = MD.appendTask(b, i) }
        for i in c.list("criteria") ?? [] { b = MD.appendTask(b, i, in: .criteria) }
        return plain(b)
    }

    private static func plain(_ body: String) -> String { MD.withoutTasks(body).trimmingCharacters(in: .whitespacesAndNewlines) }

    public func update(_ c: ChiefCall) throws -> ChiefAnswer {
        var v = values(c, ["title": "title", "status": "status", "priority": "priority", "size": "size", "check": "check", "uncheck": "uncheck",
                           "items": "item", "criteria": "criterion", "note": "note"])
        try joined("depends", c.list("depends"), into: &v)
        try joined("files", c.list("files"), into: &v)
        let t = try raw(c)["task"] as? [String: Any] ?? [:], rev = t["rev"] as? String ?? ""
        if let want = c.string("rev"), want != rev { throw ChiefRefusal.failed("задача изменилась: rev \(rev)") }
        // Numbers mean what they meant when the criteria were looked at.
        v["if-rev"] = [rev]
        let criteria = Set((t["criteriaItems"] as? [[String: Any]] ?? []).compactMap { $0["n"] as? Int }.map(String.init))
        guard criteria.isDisjoint(with: (c.list("check") ?? []) + (c.list("uncheck") ?? [])) else {
            throw ChiefRefusal.denied("критерии готовности отмечает агент задачи или человек")
        }
        return written(try cli.execute("edit", CLIArgs(positional: [try name(c)], values: v)).json)
    }

    public func complete(_ c: ChiefCall) throws -> ChiefAnswer {
        written(try cli.execute("done", CLIArgs(positional: [try name(c)], values: values(c, ["note": "note"]))).json)
    }

    private func written(_ out: [String: Any]) -> ChiefAnswer {
        let t = out["task"] as? [String: Any] ?? [:]
        return ChiefAnswer(["file": t["file"] ?? "", "rev": t["rev"] ?? "", "status": t["status"] ?? "", "changed": out["changed"] ?? false])
    }
}
