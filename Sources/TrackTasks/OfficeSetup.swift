import Foundation
import TrackTasksCore

/// Steps of the install. Synchronous: the caller runs it off the main thread.
struct OfficeInstaller: Sendable {
    /// ~/Library/Application Support/TrackTasks/office
    var base: URL
    var lock: URL
    var python: OfficeEnv.Found
    var pipTimeout: TimeInterval = 900
    /// Test hook: called after the checks, before current.json is written.
    var beforeCommit: (@Sendable () throws -> Void)? = nil

    final class Cancel: @unchecked Sendable {
        private let l = NSLock()
        private var flag = false
        private var process: Process?
        var isSet: Bool { l.withLock { flag } }
        func cancel() {
            let p = l.withLock { flag = true; return process }
            if let p, p.isRunning { ProcessTree.killTree(p.processIdentifier); p.terminate() }
        }
        func attach(_ p: Process) {
            l.withLock { process = p }
            if isSet { ProcessTree.killTree(p.processIdentifier); p.terminate() }
        }
    }

    enum Failure: LocalizedError {
        case cancelled, busy, step(String, String)
        var errorDescription: String? {
            switch self {
            case .cancelled: "Установка отменена, среда не создана."
            case .busy: "Установку уже ведёт другое окно или копия приложения."
            case .step(let what, let why): "\(what) не удалось.\n\(why)"
            }
        }
    }

    static func environment() -> [String: String] {
        var env = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"]
        for (k, v) in OfficeEnv.pipEnvironment { env[k] = v }
        return env
    }

    private func run(_ exe: String, _ args: [String], timeout: TimeInterval, cancel: Cancel, progress: @escaping @Sendable (String) -> Void) -> Worktrees.Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = Self.environment()
        return TimedProcess.run(p, timeout: timeout, killTree: true, outputLimit: 20000, onStart: { cancel.attach($0) }, onOutput: progress)
    }

    /// Creates the environment next to the current one; the current one is replaced only after every check passed.
    func install(cancel: Cancel, progress: @escaping @Sendable (String) -> Void) throws -> OfficeEnv.Manifest {
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let fd = open(base.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { if fd >= 0 { close(fd) }; throw Failure.busy }
        defer { flock(fd, LOCK_UN); close(fd) }
        OfficeEnv.removeLeftovers(base: base)
        let name = OfficeEnv.attemptName(), dir = base.appendingPathComponent(name)
        var committed = false
        defer { if !committed { OfficeEnv.removeAttempt(dir) } }
        let packages = OfficeEnv.packages(lock: (try? String(contentsOf: lock, encoding: .utf8)) ?? "")
        guard !packages.isEmpty else { throw Failure.step("Чтение списка пакетов", "Нет файла requirements.lock в приложении.") }

        func check(_ what: String, _ r: Worktrees.Result) throws {
            if cancel.isSet { throw Failure.cancelled }
            if !r.ok { throw Failure.step(what, [r.err, r.out].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines).suffix(3000).description) }
        }
        progress("Создаю окружение Python \(python.version.text)…\n")
        try check("Создание окружения", run(python.path, ["-m", "venv", dir.path], timeout: 180, cancel: cancel, progress: progress))
        let py = dir.appendingPathComponent("bin/python").path
        progress("Загружаю пакеты с pypi.org (проверка по хешам)…\n")
        try check("Установка пакетов", run(py, OfficeEnv.pipArguments(lock: lock), timeout: pipTimeout, cancel: cancel, progress: progress))
        progress("Проверяю импорт и версии…\n")
        let v = run(py, ["-I", "-c", OfficeEnv.verifyScript] + packages.map(\.name), timeout: 120, cancel: cancel, progress: { _ in })
        try check("Проверка импорта", v)
        guard let d = v.out.split(separator: "\n").last.flatMap({ $0.data(using: .utf8) }),
              let got = try? JSONDecoder().decode([String: String].self, from: d) else {
            throw Failure.step("Проверка версий", "Ответ проверки не разобран: \(v.out)")
        }
        let want = Dictionary(uniqueKeysWithValues: packages.map { ($0.name, $0.version) })
        let wrong = want.filter { got[$0.key] != $0.value }.keys.sorted()
        if !wrong.isEmpty { throw Failure.step("Проверка версий", "Версии не совпали с закреплёнными: \(wrong.joined(separator: ", "))") }
        if cancel.isSet { throw Failure.cancelled }
        try beforeCommit?()
        let previous = OfficeEnv.manifest(base)?.env
        let m = OfficeEnv.Manifest(env: name, python: python.path, pythonVersion: python.version.text, packages: want)
        try OfficeEnv.writeManifest(m, to: base)
        committed = true
        if let previous, previous != name { OfficeEnv.removeAttempt(base.appendingPathComponent(previous)) }
        return m
    }

    /// Imports and versions of the current environment.
    static func verify(base: URL, lock: URL) -> String? {
        guard let m = OfficeEnv.manifest(base) else { return "Среда не установлена." }
        let packages = OfficeEnv.packages(lock: (try? String(contentsOf: lock, encoding: .utf8)) ?? "")
        let p = Process()
        p.executableURL = OfficeEnv.python(in: base, m)
        p.arguments = ["-I", "-c", OfficeEnv.verifyScript] + m.packages.keys.sorted()
        p.environment = environment()
        let r = TimedProcess.run(p, timeout: 120, outputLimit: 8000)
        if !r.ok { return "Среда повреждена: \(r.err.suffix(600))" }
        let known = Dictionary(uniqueKeysWithValues: packages.map { ($0.name, $0.version) })
        if known != m.packages { return "Список пакетов в приложении изменился: переустанови среду." }
        return nil
    }
}

/// What the «Файлы» chat gets for this folder: the reader and the text for the prompt.
struct OfficeAccess: Equatable {
    var mcpConfig: String?
    var tools: [String]
    var prompt: String
    /// Shown in the chat once: why there is no reader.
    var blocked: String?
    /// `mcpConfig` is this file (it has secrets): removed when the run ends.
    var configFile: URL? = nil

    static func make(state: OfficeEnv.State, folder: String, reader: String, protected: [String], python: String? = nil) -> OfficeAccess {
        guard case .ready(let py, _) = state else { return .init(tools: [], prompt: missing(state)) }
        if let why = OfficeEnv.conflict(folder: folder, protected: protected) {
            return .init(tools: [], prompt: missing(.broken(why)), blocked: "Документы Word, Excel и PowerPoint в этой папке не читаются. " + why)
        }
        return .init(mcpConfig: OfficeEnv.mcpConfig(python: py, reader: reader, root: folder), tools: [OfficeEnv.allowedTool], prompt: ready(python: py))
    }

    static func ready(python: String) -> String {
        """
        Документы Word, Excel, PowerPoint и PDF:
        - Читай их только инструментом \(OfficeEnv.allowedTool) (path — относительно папки; для длинных файлов range и row_from): он отдаёт текст с номерами страниц PDF, листов, слайдов. У Word номеров страниц нет — называй номер блока и ближайший заголовок, страницы не выдумывай. Формулы Excel приходят вместе со значениями, заметки слайдов — тоже.
        - Свои документы создавай скриптами Python из среды: \(python) (python-pptx, openpyxl, python-docx, pypdf, matplotlib). Запускай их только через Bash — пользователь увидит и разрешит каждый запуск. Сохраняй в «Результаты/», а созданный файл проверяй чтением этим же инструментом.
        - Макросы не запускай. Пакеты не ставь (pip install запрещён), с системным Python не работай, файлы вне папки не трогай.
        """
    }

    static func missing(_ state: OfficeEnv.State) -> String {
        let why: String
        switch state {
        case .noPython: why = "в системе нет Python 3"
        case .unsuitablePython(let f): why = "найден только Python \(f), нужен 3.12–3.14"
        case .installing: why = "среда ещё устанавливается"
        case .broken(let t): why = t
        default: why = "среда чтения документов не установлена"
        }
        return """
        Документы Word, Excel и PowerPoint (docx, xlsx, pptx) в этом чате прочитать нельзя: \(why). Доступны PDF, текст, CSV и картинки через обычное чтение (большой PDF может не открыться). Если просят прочитать или создать docx, xlsx, pptx — скажи прямо, чего не хватает, и что включить: Настройки → «Файлы» → «Документы Office» → «Установить среду». Обходных путей не ищи: не распаковывай документы вручную, не ставь пакеты, не запускай свои скрипты вместо среды.
        """
    }
}

/// State of the environment for the settings and the chat. Read when the screen opens, no timers.
@Observable @MainActor
final class OfficeStore {
    static let shared = OfficeStore()

    let base: URL
    let lock: URL
    let reader: URL
    private(set) var state: OfficeEnv.State = .notInstalled
    private(set) var pick: OfficeEnv.Pick = .none
    /// Python has been looked for at least once.
    private(set) var probed = false
    private(set) var packages: [OfficeEnv.Package] = []
    private(set) var output = ""
    private(set) var failure: String?
    private(set) var checkResult: String?
    var chatBusy: () -> Bool = { false }
    @ObservationIgnored private var cancel: OfficeInstaller.Cancel?
    @ObservationIgnored private var finder: @Sendable () -> OfficeEnv.Pick

    init(base: URL = OfficeStore.defaultBase, lock: URL = OfficeStore.resource("requirements.lock"), reader: URL = OfficeStore.resource("office_reader.py"),
         finder: @escaping @Sendable () -> OfficeEnv.Pick = { OfficeStore.findPython() }) {
        self.base = base; self.lock = lock; self.reader = reader; self.finder = finder
        packages = OfficeEnv.packages(lock: (try? String(contentsOf: lock, encoding: .utf8)) ?? "")
        if case let s = OfficeEnv.state(base: base, installing: false, pick: .none), s.isReady { state = s }
    }

    nonisolated static var defaultBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("TrackTasks/office")
    }

    /// Contents/Resources/office in the app, the source tree for swift run and tests.
    nonisolated static func resource(_ name: String) -> URL {
        if let r = Bundle.main.resourceURL?.appendingPathComponent("office/" + name), FileManager.default.fileExists(atPath: r.path) { return r }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/office/" + name)
    }

    var isInstalling: Bool { if case .installing = state { return true }; return false }
    var totalBytes: Int { packages.reduce(0) { $0 + $1.bytes } }
    /// Why install, reinstall and delete are off now.
    var lockedReason: String? { chatBusy() ? "Идёт ответ в чате «Файлов»: дождись конца." : nil }

    nonisolated static func findPython() -> OfficeEnv.Pick {
        let tools = FileManager.default.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin") || FileManager.default.fileExists(atPath: "/Applications/Xcode.app")
        var seen = Set<String>(), found: [OfficeEnv.Found] = []
        for path in OfficeEnv.pythonCandidates(home: NSHomeDirectory(), developerTools: tools) where FileManager.default.isExecutableFile(atPath: path) {
            let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard seen.insert(real).inserted else { continue }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["-I", "--version"]
            let r = TimedProcess.run(p, timeout: 10)
            if r.ok, let v = OfficeEnv.Version(parsing: r.out.isEmpty ? r.err : r.out) { found.append(.init(path: path, version: v)) }
        }
        return OfficeEnv.pick(found)
    }

    /// When the screen opens: leftovers of a crash are removed, Python is looked for.
    func refresh() {
        guard !isInstalling else { return }
        let base = base, finder = finder
        Task {
            let r = await Task.detached { () -> OfficeEnv.Pick in
                OfficeEnv.removeLeftovers(base: base)
                return finder()
            }.value
            guard !isInstalling else { return }
            pick = r
            probed = true
            state = OfficeEnv.state(base: base, installing: false, pick: r)
        }
    }

    func install() {
        guard !isInstalling, lockedReason == nil, case .use(let py) = pick else { return }
        let installer = OfficeInstaller(base: base, lock: lock, python: py)
        runInstall(installer)
    }

    func runInstall(_ installer: OfficeInstaller) {
        let c = OfficeInstaller.Cancel()
        cancel = c
        state = .installing
        output = ""
        failure = nil
        checkResult = nil
        let base = base, pick = pick
        Task {
            let me = self
            let r = await Task.detached { () -> Result<OfficeEnv.Manifest, Error> in
                Result { try installer.install(cancel: c) { t in Task { @MainActor in me.append(t) } } }
            }.value
            cancel = nil
            if case .failure(let e) = r { failure = e.localizedDescription }
            state = OfficeEnv.state(base: base, installing: false, pick: pick)
        }
    }

    private func append(_ t: String) { output = String((output + t).suffix(6000)) }

    func cancelInstall() { cancel?.cancel() }

    func check() {
        guard !isInstalling else { return }
        let base = base, lock = lock
        Task {
            let r = await Task.detached { OfficeInstaller.verify(base: base, lock: lock) }.value
            checkResult = r ?? "Среда работает: все пакеты импортируются, версии совпадают."
        }
    }

    func remove() {
        guard !isInstalling, lockedReason == nil else { return }
        OfficeEnv.removeAll(base: base)
        failure = nil
        checkResult = nil
        state = OfficeEnv.state(base: base, installing: false, pick: pick)
    }

    /// What the chat of this folder gets at the next run.
    func access(for folder: String) -> OfficeAccess {
        var protected = [base.path, Bundle.main.bundlePath, reader.deletingLastPathComponent().path]
        if let m = OfficeEnv.manifest(base) { protected.append(URL(fileURLWithPath: m.python).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().path) }
        return OfficeAccess.make(state: OfficeEnv.state(base: base, installing: isInstalling, pick: pick), folder: folder, reader: reader.path, protected: protected)
    }
}
