import Foundation

/// «Поручение»: what the person asked «Главный» to bring to the end. Lives in Application Support, outlives a restart.
public struct ChiefErrand: Codable, Equatable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
        case active, waitingHuman, done, failed, stopped
        public var isOpen: Bool { self == .active || self == .waitingHuman }
    }

    public struct Message: Codable, Equatable, Sendable {
        public var id: String
        public var text: String
        /// Typed by the person (`ChiefRequest.Message.typed`).
        public var typed: Bool
        public init(id: String, text: String, typed: Bool) { self.id = id; self.text = text; self.typed = typed }
    }

    public struct Task: Codable, Equatable, Sendable {
        public var path: String
        /// Repositories it changes (`DangerMode.key`).
        public var folders: [String]
        /// Runs of this errand, the newest last. Others of the same task aren't its own.
        public var jobs: [UUID] = []
        /// `seq` at the moment its work was seen merged: the queue forgets finished jobs.
        public var landed: Int?
        public init(path: String, folders: [String]) { self.path = path; self.folders = folders.map(DangerMode.key) }
    }

    /// Push or deploy of one place.
    public struct Target: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Sendable { case push, deploy }
        public var kind: Kind
        public var project: String
        /// Name of the deploy target, "" for push.
        public var name: String
        public init(_ kind: Kind, project: String, name: String = "") {
            self.kind = kind; self.project = DangerMode.key(project); self.name = name
        }
        public var title: String {
            (kind == .push ? "push" : "деплой") + (name.isEmpty ? "" : " «\(name)»") + " \((project as NSString).lastPathComponent)"
        }
    }

    /// A dev server of the errand.
    public struct ServerWatch: Codable, Equatable, Sendable {
        public var project: String
        public var name: String
        /// What «Главный» was last woken about: "up" or "down".
        public var told: String?
        public init(project: String, name: String) { self.project = project; self.name = name }
        public var key: String { project + "|" + name }
    }

    public struct Action: Codable, Equatable, Identifiable, Sendable {
        /// `started` left in the file: the app was closed or crashed meanwhile, nobody knows what came of it.
        public enum Outcome: String, Codable, Sendable { case started, succeeded, failed, unknown }
        public var id = UUID()
        public var target: Target
        public var outcome = Outcome.started
        public var seq: Int
        public var at: Date
        public var isUnsettled: Bool { outcome == .started || outcome == .unknown }
    }

    public struct Entry: Codable, Equatable, Sendable {
        public var at: Date
        public var text: String
    }

    public static let journalLimit = 200

    public var id = UUID()
    public var created: Date
    public var state = State.active
    public var messages: [Message]
    /// Project folders.
    public var projects: [String]
    public var tasks: [Task] = []
    /// Requested by the person: the errand isn't done without them.
    public var wants: [Target] = []
    /// By `Target.Kind`: how many messages there were when the person took such a target back. They no longer ask for it.
    public var withdrawn: [String: Int]?
    public var actions: [Action] = []
    /// Dev servers the errand started: their rise and fall wake «Главный». Nil in files of older versions.
    public var servers: [ServerWatch]?
    /// USD, nil = no limit.
    public var limit: Double?
    /// What the result must be, in words.
    public var criterion: String
    public var session: String?
    /// Turns of «Главный» itself.
    public var ownCost = AgentCost()
    /// By job, also those the queue has already forgotten.
    public var jobCosts: [UUID: AgentCost] = [:]
    /// The model says everything is done. Never enough by itself.
    public var claimed = false
    /// The model's own question to the person.
    public var question: String?
    /// Wake-ups by `ChiefEngine.Reason.key`.
    public var wakes: [String: Int] = [:]
    /// Order of events: clocks may move back.
    public var seq = 0
    public var journal: [Entry] = []
    /// «Вести задачу»: the person asked to bring its tasks to the merge. The facts finish it, the model's words aren't
    /// needed; the autopilot does the routine. Nil in files of older versions = an ordinary errand.
    public var led: Bool?
    public var isLed: Bool { led == true }

    public init(message: Message, projects: [String], criterion: String, limit: Double?, session: String?, now: Date) {
        created = now
        messages = [message]
        self.projects = projects.map(DangerMode.key)
        self.criterion = criterion
        self.limit = limit
        self.session = session
        note("Начато", now)
    }

    public var cost: AgentCost { jobCosts.values.reduce(ownCost, +) }
    public var requests: [ChiefRequest.Message] {
        messages.map { .init(id: $0.id, errand: id.uuidString, text: $0.text, typed: $0.typed) }
    }

    public mutating func note(_ text: String, _ now: Date) {
        journal = Array((journal + [Entry(at: now, text: String(Redactor().clean(text).text.prefix(500)))]).suffix(Self.journalLimit))
    }

    /// The person said something new: the old counts and the old «готово» mean nothing.
    public mutating func add(_ m: Message, _ now: Date) {
        guard !messages.contains(where: { $0.id == m.id }) else { return }
        messages.append(m)
        if m.typed { renew() }
        note("Сообщение", now)
    }

    public mutating func renew() {
        wakes = [:]
        claimed = false
        question = nil
        state = .active
    }

    public mutating func track(_ task: Task, job: UUID?) {
        let i = tasks.firstIndex { $0.path == task.path } ?? tasks.endIndex
        if i == tasks.endIndex { tasks.append(task) }
        for f in task.folders where !tasks[i].folders.contains(f) { tasks[i].folders.append(f) }
        if let job, !tasks[i].jobs.contains(job) {
            tasks[i].jobs.append(job)
            tasks[i].landed = nil
        }
        claimed = false
    }

    public mutating func want(_ t: Target) {
        guard !wants.contains(t) else { return }
        wants.append(t)
        claimed = false
    }

    /// The person doesn't want it any more. A target that isn't there changes nothing: a wrong one must not hide a request.
    public mutating func withdraw(_ t: Target, _ now: Date) {
        guard wants.contains(t) else { return }
        wants.removeAll { $0 == t }
        withdrawn = (withdrawn ?? [:]).merging([t.kind.rawValue: messages.count]) { $1 }
        note("\(t.title): больше не нужен", now)
    }

    /// The person's words ask for it and aren't taken back (`ChiefRequest.mentioned`).
    public func mentions(_ kind: Target.Kind) -> Bool {
        ChiefRequest.mentioned(Array(requests.dropFirst(withdrawn?[kind.rawValue] ?? 0)), kind == .push ? .push : .deploy)
    }

    /// After the last merge of its project: an earlier one didn't carry that code.
    public func isDone(_ t: Target) -> Bool {
        guard let last = actions.last(where: { $0.target == t }), last.outcome == .succeeded else { return false }
        return tasks.allSatisfy { !$0.folders.contains(t.project) || ($0.landed ?? .max) < last.seq }
    }

    public mutating func watch(_ w: ServerWatch) {
        var list = servers ?? []
        if let i = list.firstIndex(where: { $0.key == w.key }) { list[i].told = nil } else { list.append(w) }
        servers = list
    }

    public mutating func unwatch(project: String, name: String?) {
        servers?.removeAll { $0.project == project && (name == nil || $0.name == name) }
    }

    /// «Главный» is woken about the state: not again until it changes.
    public mutating func told(_ r: ChiefEngine.Reason) {
        guard r.kind == .serverUp || r.kind == .serverDown, let i = servers?.firstIndex(where: { $0.key == r.subject }) else { return }
        servers?[i].told = r.kind == .serverUp ? "up" : "down"
    }

    public func owns(_ job: UUID) -> Bool { tasks.contains { $0.jobs.contains(job) } }

    public mutating func apply(_ step: ChiefEngine.Step, _ now: Date) {
        guard state.isOpen else { return }
        switch step {
        case .finished:
            state = .done
            note("Готово", now)
        case .askHuman(let r):
            let last = journal.last
            note("Нужен человек: \(r.text)", now)
            // The same once more.
            if state == .waitingHuman, let last, journal.last?.text == last.text { journal.removeLast() }
            state = .waitingHuman
        case .idle, .wake: state = .active
        }
    }
}

/// All errands; `chief-errands.json`.
public struct ChiefErrands: Codable, Equatable, Sendable {
    public enum Refusal: LocalizedError, Equatable {
        case noErrand, notAPersonsMessage, busy(String), unknown(String)
        public var errorDescription: String? {
            switch self {
            case .noErrand: "Открытого поручения нет"
            case .notAPersonsMessage: "Сообщения человека нет в поручении"
            case .busy(let t): "\(t): уже выполняется"
            case .unknown(let t): "\(t): исход прошлого запуска неизвестен, решает человек"
            }
        }
    }

    public static let currentVersion = 1
    static let closedLimit = 100

    public var version = ChiefErrands.currentVersion
    /// Newest last.
    public var list: [ChiefErrand] = []
    public init() {}

    public subscript(id: UUID) -> ChiefErrand? { list.first { $0.id == id } }

    public mutating func edit(_ id: UUID, _ body: (inout ChiefErrand) throws -> Void) throws {
        guard let i = list.firstIndex(where: { $0.id == id }) else { throw Refusal.noErrand }
        try body(&list[i])
    }

    public mutating func editOpen(_ id: UUID, _ body: (inout ChiefErrand) throws -> Void) throws {
        try edit(id) { e in
            guard e.state.isOpen else { throw Refusal.noErrand }
            try body(&e)
        }
    }

    /// Before the push or deploy itself. Never next to one that goes on or whose outcome isn't known, whoever's it is.
    /// Doesn't check the person's permission: the caller must have passed `ChiefPolicy` (with `ChiefRequest.check`) already.
    public mutating func begin(_ id: UUID, _ t: ChiefErrand.Target, now: Date) throws -> UUID {
        for a in list.flatMap(\.actions) where a.target == t && a.isUnsettled {
            throw a.outcome == .unknown ? Refusal.unknown(t.title) : Refusal.busy(t.title)
        }
        var made = UUID()
        try editOpen(id) { e in
            e.seq += 1
            let a = ChiefErrand.Action(target: t, seq: e.seq, at: now)
            made = a.id
            e.actions.append(a)
            e.want(t)
            e.note("Начат \(t.title)", now)
        }
        return made
    }

    /// Also for a stopped errand: what has begun ends somehow. Only an action still going.
    public mutating func finish(_ action: UUID, ok: Bool, note: String = "", now: Date) {
        settle(action, .started, ok, (ok ? "успех" : "неуспех") + (note.isEmpty ? "" : ": " + note), now)
    }

    /// The person found out what came of an action cut off by a restart.
    public mutating func resolve(_ action: UUID, happened: Bool, now: Date) {
        settle(action, .unknown, happened, "человек: " + (happened ? "выполнен" : "не выполнен"), now)
    }

    private mutating func settle(_ action: UUID, _ from: ChiefErrand.Action.Outcome, _ ok: Bool, _ text: String, _ now: Date) {
        for i in list.indices {
            guard let k = list[i].actions.firstIndex(where: { $0.id == action && $0.outcome == from }) else { continue }
            list[i].actions[k].outcome = ok ? .succeeded : .failed
            list[i].note("\(list[i].actions[k].target.title): \(text)", now)
        }
    }

    /// After a restart: whoever was doing it is gone.
    public mutating func recover(now: Date) {
        for i in list.indices {
            for k in list[i].actions.indices where list[i].actions[k].outcome == .started {
                list[i].actions[k].outcome = .unknown
                list[i].note("\(list[i].actions[k].target.title): приложение закрылось, исход неизвестен", now)
            }
        }
    }

    /// «Повторить»: the queue put another job in place of this one.
    public mutating func replaced(_ old: UUID, by new: UUID) {
        for i in list.indices {
            for k in list[i].tasks.indices where list[i].tasks[k].jobs.contains(old) && !list[i].tasks[k].jobs.contains(new) {
                list[i].tasks[k].jobs.append(new)
                list[i].tasks[k].landed = nil
            }
        }
    }

    private mutating func prune() {
        var left = list.filter { !$0.state.isOpen }.count - Self.closedLimit
        list.removeAll { e in
            guard left > 0, !e.state.isOpen, !e.actions.contains(where: \.isUnsettled) else { return false }
            left -= 1
            return true
        }
    }

    // MARK: File

    private struct Versioned: Decodable { var version: Int }

    /// `problem`: nothing may be written or begun, what was going on isn't known.
    public static func load(_ url: URL, now: Date) -> (errands: ChiefErrands, problem: String?) {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        // A newer file is not a broken one: it is left in place.
        if let data = try? Data(contentsOf: url), let v = try? dec.decode(Versioned.self, from: data), v.version != currentVersion {
            return (ChiefErrands(), "Файл \(url.lastPathComponent) создан другой версией приложения: поручения «Главного» остановлены.")
        }
        let stopped = "Поручения «Главного» остановлены до перезапуска приложения; чем кончились начатые push и деплой, неизвестно — проверь их."
        switch SafeJSON.load(ChiefErrands.self, from: url, decoder: dec) {
        case .missing: return (ChiefErrands(), nil)
        case .value(var v):
            v.recover(now: now)
            return (v, nil)
        case .corrupt(let backup, _):
            let copy = backup.map { "Копия: \($0.lastPathComponent)." } ?? "Копию сделать не удалось, запись в файл отключена."
            return (ChiefErrands(), "Файл \(url.lastPathComponent) повреждён. \(copy) \(stopped)")
        case .unreadable: return (ChiefErrands(), "Файл \(url.lastPathComponent) не прочитан и не тронут. \(stopped)")
        }
    }

    @discardableResult
    public mutating func save(_ url: URL) throws -> String? {
        prune()
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .secondsSince1970
        enc.outputFormatting = [.sortedKeys]
        return try SafeJSON.save(try enc.encode(self), to: url)
    }
}
