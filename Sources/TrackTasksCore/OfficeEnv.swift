import Foundation

/// Python environment of the «Файлы» mode: where it lives, which Python fits, what the reader may do. The logic of the
/// state is here so it can be tested; processes are started by the app (OfficeSetup).
public enum OfficeEnv {
    public static let serverName = "tracktasks_office"
    public static let toolName = "read_document"
    /// The only thing the chat is allowed to run without a card.
    public static var allowedTool: String { "mcp__\(serverName)__\(toolName)" }
    /// Modules that must import after the install.
    public static let modules = ["pptx", "openpyxl", "docx", "pypdf", "matplotlib"]
    /// Python versions with wheels for every package of the lock.
    public static let supportedMinor = 12...14
    public static let currentFile = "current.json"

    public struct Version: Hashable, Comparable, Sendable {
        public var major: Int, minor: Int, patch: Int
        public init(_ major: Int, _ minor: Int, _ patch: Int = 0) { self.major = major; self.minor = minor; self.patch = patch }
        public static func < (a: Version, b: Version) -> Bool { (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch) }
        public var text: String { "\(major).\(minor).\(patch)" }
        /// "Python 3.14.4" or "3.13.1".
        public init?(parsing s: String) {
            let nums = s.replacingOccurrences(of: "Python", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: ".").prefix(3).map { Int($0.prefix { $0.isNumber }) }
            guard nums.count >= 2, let a = nums[0], let b = nums[1] else { return nil }
            self.init(a, b, nums.count > 2 ? nums[2] ?? 0 : 0)
        }
        public var supported: Bool { major == 3 && OfficeEnv.supportedMinor.contains(minor) }
    }

    public struct Package: Hashable, Sendable {
        public var name: String, version: String, bytes: Int
    }

    /// Lines "#pkg name version bytes" of the lock file.
    public static func packages(lock: String) -> [Package] {
        lock.split(separator: "\n").compactMap { line in
            let p = line.split(separator: " ")
            guard p.count == 4, p[0] == "#pkg", let n = Int(p[3]) else { return nil }
            return Package(name: String(p[1]), version: String(p[2]), bytes: n)
        }
    }

    // MARK: Python

    public struct Found: Hashable, Sendable {
        public var path: String
        public var version: Version
        public init(path: String, version: Version) { self.path = path; self.version = version }
    }

    /// Known places, newest first. The system python3 of the developer tools only when they are installed
    /// (otherwise macOS offers to install them).
    public static func pythonCandidates(home: String, developerTools: Bool) -> [String] {
        var list: [String] = []
        for minor in supportedMinor.reversed() {
            for dir in ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", "/Library/Frameworks/Python.framework/Versions/3.\(minor)/bin"] {
                list.append("\(dir)/python3.\(minor)")
            }
        }
        list += ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", home + "/.local/bin/python3"]
        if developerTools { list.append("/usr/bin/python3") }
        return list
    }

    public enum Pick: Equatable, Sendable {
        case use(Found)
        /// Python 3 exists but no version fits: the newest found one.
        case unsuitable(Found)
        case none
    }

    public static func pick(_ found: [Found]) -> Pick {
        if let best = found.filter({ $0.version.supported }).max(by: { $0.version < $1.version }) { return .use(best) }
        if let any = found.filter({ $0.version.major == 3 }).max(by: { $0.version < $1.version }) { return .unsuitable(any) }
        return .none
    }

    // MARK: Disk

    public struct Manifest: Codable, Equatable, Sendable {
        public var env: String
        public var python: String
        public var pythonVersion: String
        public var packages: [String: String]
        public var installed: Date
        public init(env: String, python: String, pythonVersion: String, packages: [String: String], installed: Date = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))) {
            self.env = env; self.python = python; self.pythonVersion = pythonVersion; self.packages = packages; self.installed = installed
        }
    }

    public static func manifestURL(_ base: URL) -> URL { base.appendingPathComponent(currentFile) }
    public static func attemptName() -> String { "env-" + UUID().uuidString.lowercased() }
    public static func isAttempt(_ name: String) -> Bool { name.hasPrefix("env-") && UUID(uuidString: String(name.dropFirst(4))) != nil }

    public static func manifest(_ base: URL) -> Manifest? {
        guard let d = try? Data(contentsOf: manifestURL(base)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let m = try? dec.decode(Manifest.self, from: d), isAttempt(m.env) else { return nil }
        return m
    }

    public static func writeManifest(_ m: Manifest, to base: URL) throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(m).write(to: manifestURL(base), options: .atomic)
    }

    public static func python(in base: URL, _ m: Manifest) -> URL {
        base.appendingPathComponent(m.env).appendingPathComponent("bin/python")
    }

    public enum State: Equatable, Sendable {
        case noPython
        case unsuitablePython(found: String)
        case notInstalled
        case installing
        case ready(python: String, packages: Int)
        case broken(String)

        public var isReady: Bool { if case .ready = self { return true }; return false }
    }

    /// The environment exists only when current.json does and what it names is there.
    public static func state(base: URL, installing: Bool, pick: Pick) -> State {
        if installing { return .installing }
        if let m = manifest(base) {
            let py = python(in: base, m)
            if !FileManager.default.isExecutableFile(atPath: py.path) { return .broken("Нет Python среды (\(m.env)). Python могли обновить или удалить: переустанови среду.") }
            return .ready(python: py.path, packages: m.packages.count)
        }
        if FileManager.default.fileExists(atPath: manifestURL(base).path) { return .broken("current.json не читается: переустанови среду.") }
        switch pick {
        case .none: return .noPython
        case .unsuitable(let f): return .unsuitablePython(found: "\(f.version.text) (\(f.path))")
        case .use: return .notInstalled
        }
    }

    /// Removes attempts that are not current (a crash, a cancelled run). Only «env-<uuid>» folders, links are not followed.
    @discardableResult
    public static func removeLeftovers(base: URL) -> Int {
        let keep = manifest(base)?.env
        var n = 0
        for name in (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? [] where isAttempt(name) && name != keep {
            if removeAttempt(base.appendingPathComponent(name)) { n += 1 }
        }
        return n
    }

    /// Only a folder named «env-<uuid>»; a link is removed as a link, never followed.
    @discardableResult
    public static func removeAttempt(_ url: URL) -> Bool {
        guard isAttempt(url.lastPathComponent) else { return false }
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// Deletes the environment: current.json first (the mode falls back at once), then the folders.
    public static func removeAll(base: URL) {
        try? FileManager.default.removeItem(at: manifestURL(base))
        removeLeftovers(base: base)
    }

    // MARK: Pip

    public static func pipArguments(lock: URL) -> [String] {
        ["-m", "pip", "install", "--require-hashes", "--only-binary", ":all:", "--no-deps", "--no-cache-dir", "--isolated",
         "--disable-pip-version-check", "--index-url", "https://pypi.org/simple", "-r", lock.path]
    }
    public static let pipEnvironment = ["PIP_CONFIG_FILE": "/dev/null", "PIP_REQUIRE_VIRTUALENV": "1"]

    /// Imports every module, then prints {"name": "version"} for the packages given as arguments.
    public static let verifyScript = "import importlib, importlib.metadata as m, json, sys\nfor n in [" + modules.map { "\"\($0)\"" }.joined(separator: ", ")
        + "]: importlib.import_module(n)\nprint(json.dumps({n: m.version(n) for n in sys.argv[1:]}))"

    // MARK: MCP for claude

    /// The --mcp-config JSON: the reader as an stdio server. The root is set here, never by Claude.
    public static func mcpConfig(python: String, reader: String, root: String) -> String {
        let cfg: [String: Any] = ["mcpServers": [serverName: ["command": python, "args": ["-I", "-B", reader, "serve", "--root", root]]]]
        let d = try! JSONSerialization.data(withJSONObject: cfg, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: d, as: UTF8.self)
    }

    /// Why the reader must not be attached to this folder: Claude could rewrite the code that is allowed without a card
    /// (acceptEdits writes inside the folder). protected: the environment, the app, the reader, the base of Python.
    public static func conflict(folder: String, protected: [String]) -> String? {
        func inside(_ p: String, _ f: String) -> Bool { p == f || p.hasPrefix(f == "/" ? "/" : f + "/") }
        let f = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
        for p in protected where !p.isEmpty {
            let r = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
            if inside(r, f) { return "Папка содержит среду чтения документов или само приложение (\(r)): Claude мог бы переписать код, разрешённый без вопросов. Выбери папку поуже." }
            if inside(f, r) { return "Папка лежит внутри среды чтения документов или приложения." }
        }
        return nil
    }
}
