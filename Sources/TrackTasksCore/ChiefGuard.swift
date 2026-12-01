import Foundation

/// The journal of «Главный»: one JSON line before an action that changes something and one after it.
/// Not written before = not done.
public struct ChiefJournal: Sendable {
    public enum Phase: String, Codable, Sendable { case before, after }

    public struct Entry: Codable, Equatable, Identifiable, Sendable {
        /// The same for the lines before and after one call.
        public var id: UUID
        public var at: Date
        public var phase: Phase
        public var errand: String?
        /// What the errand is for.
        public var goal: String
        public var tool: String
        /// Arguments of the call.
        public var action: String
        /// Why it may: the person's words, the trust or a button.
        public var basis: String
        /// Only after.
        public var result: String?
        public var undo: String

        public init(id: UUID = UUID(), at: Date, phase: Phase = .before, errand: String?, goal: String, tool: String,
                    action: String, basis: String, result: String? = nil, undo: String) {
            self.id = id; self.at = at; self.phase = phase; self.errand = errand; self.goal = goal; self.tool = tool
            self.action = action; self.basis = basis; self.result = result; self.undo = undo
        }

        public func after(_ result: String, at: Date) -> Entry {
            var e = self
            e.phase = .after; e.result = result; e.at = at
            return e
        }
    }

    public let url: URL
    public init(url: URL) { self.url = url }

    /// Secrets and home paths out of every text.
    public func append(_ entry: Entry) throws {
        let r = Redactor()
        var e = entry
        for k in [\Entry.goal, \.action, \.basis, \.undo] { e[keyPath: k] = r.clean(e[keyPath: k]).text }
        e.result = e.result.map { r.clean($0).text }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        var line = try enc.encode(e)
        line.append(0x0A)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try line.write(to: url, options: .withoutOverwriting)
            return
        }
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: line)
    }

    /// The last `limit` entries, oldest first; broken lines are skipped.
    public static func load(_ url: URL, limit: Int = 500) -> [Entry] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").suffix(limit).compactMap { try? dec.decode(Entry.self, from: Data($0.utf8)) }
    }

    /// How the person takes the action back.
    public static func undo(_ tool: ChiefTools.Name) -> String {
        switch tool {
        case .createTask: "удалить созданный файл задачи"
        case .updateTask, .completeTask: "вернуть файл задачи из git (git checkout) или поправить руками"
        case .editDoc: "вернуть about.md или spectrack.md из git (git checkout) или поправить руками"
        case .errandStart, .errandAdd, .errandFinish, .askHuman: "поручение в панели: «Остановить» или «Продолжить»"
        case .leadTask: "поручение в панели: «Остановить» — отменит его запуски; ветки и правки остаются"
        case .queueAdd, .queueRetry, .review, .fix, .resolveConflict: "отменить запуск в очереди; ветка и правки остаются"
        case .queueCancel: "поставить запуск снова («Перезапустить»)"
        case .replyAgent, .answerQuestions, .answerPermission, .approvePlan, .reworkPlan: "ответ не отозвать: поправить агента новым сообщением"
        case .merge: "git revert коммита слияния в основной ветке"
        case .push: "git revert и новый push; force-push — только человек"
        case .deploy: "выкатить предыдущую версию по правилам проекта, вручную"
        case .serverStart: "остановить сервер"
        case .serverStop: "запустить сервер снова"
        case .listProjects, .listTasks, .showTask, .readAbout, .readSpec, .queueList, .queueLog, .gitStatus, .diffStat, .gitLog,
             .deployStatus, .serverStatus: "ничего не меняет"
        }
    }

    /// The person's words behind the errand.
    public static func basis(_ e: ChiefErrand?) -> String {
        guard let m = e?.messages.last else { return "нет поручения" }
        // Cleaned before it is cut: a secret cut in half isn't recognised.
        let quote = String(Redactor().clean(m.text).text.prefix(200))
        return m.typed ? "слова человека: «\(quote)»" : "не набрано человеком: «\(quote)»"
    }
}

/// «Стоп всё»: kept on disk, so a restart doesn't lift it; only the person does.
public struct ChiefStop: Codable, Equatable, Sendable {
    public var stopped = false
    public var at: Date?
    /// The dev servers of the errands were stopped too.
    public var servers = false

    public init(stopped: Bool = false, at: Date? = nil, servers: Bool = false) {
        self.stopped = stopped; self.at = at; self.servers = servers
    }

    /// No file — not stopped. A file that can't be read counts as stopped: better nothing than the wrong thing.
    public static func load(_ url: URL) -> ChiefStop {
        guard FileManager.default.fileExists(atPath: url.path) else { return ChiefStop() }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url), let s = try? dec.decode(ChiefStop.self, from: data) else { return ChiefStop(stopped: true) }
        return s
    }

    public func save(_ url: URL) throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try enc.encode(self).write(to: url, options: .atomic)
    }
}

/// What every tool call of «Главный» goes through: the stop, the limit and the journal, in that order.
public enum ChiefGuard {
    public static let stoppedText = "«Стоп всё»: действия «Главного» запрещены, снимает человек"

    /// Tools that make the queue start an agent.
    public static func startsRun(_ tool: ChiefTools.Name) -> Bool {
        switch tool {
        case .queueAdd, .queueRetry, .review, .fix, .resolveConflict, .leadTask: true
        default: false
        }
    }

    /// Why new runs of the errand may not start; nil = they may. An unknown cost isn't zero: the limit can't be checked.
    public static func limitProblem(_ e: ChiefErrand) -> String? {
        guard let limit = e.limit else { return nil }
        let spent = e.cost.text() ?? "$0.00"
        if e.cost.usd >= limit { return "исчерпан лимит поручения: \(spent) из \(String(format: "$%.2f", limit)); новые запуски — только после решения человека" }
        if e.cost.unknown { return "стоимость части запусков неизвестна (\(spent) из \(String(format: "$%.2f", limit))): лимит не проверить, решает человек" }
        return nil
    }

    /// Runs `body` only when it may: not stopped, the limit allows it, and the line «before» is written.
    /// Read-only tools are neither stopped nor written down. `lost`: the line «after» wasn't written.
    public static func run<T>(_ tool: ChiefTools.Name, stop: ChiefStop, errand: ChiefErrand?, action: String,
                              now: () -> Date, write: (ChiefJournal.Entry) throws -> Void,
                              lost: (String) -> Void = { _ in },
                              _ body: () async throws -> T) async throws -> T {
        if tool.readOnly { return try await body() }
        if stop.stopped { throw ChiefRefusal.human(stoppedText) }
        if startsRun(tool), let e = errand, let why = limitProblem(e) { throw ChiefRefusal.human(why) }
        let goal = errand.map { $0.criterion.isEmpty ? String($0.messages.first?.text.prefix(200) ?? "") : $0.criterion } ?? ""
        let before = ChiefJournal.Entry(at: now(), errand: errand?.id.uuidString, goal: goal, tool: tool.rawValue,
                                        action: action, basis: ChiefJournal.basis(errand), undo: ChiefJournal.undo(tool))
        do { try write(before) } catch {
            throw ChiefRefusal.failed("журнал «Главного» не записан (\(error.localizedDescription)): действие не выполнено")
        }
        func after(_ result: String) {
            do { try write(before.after(result, at: now())) } catch {
                lost("журнал «Главного»: нет строки «после» для \(tool.rawValue) (\(error.localizedDescription)); итог: \(result)")
            }
        }
        do {
            let r = try await body()
            after("выполнено")
            return r
        } catch {
            after("не выполнено: \(error.localizedDescription)")
            throw error
        }
    }
}

extension ChiefCall {
    /// Arguments as text for the journal; cleaned before they are cut, so a secret isn't cut in half.
    public var summary: String {
        let r = Redactor()
        var parts = strings.sorted { $0.key < $1.key }.map { "\($0.key)=\(r.clean($0.value).text.prefix(300))" }
        parts += lists.sorted { $0.key < $1.key }.map { "\($0.key)=[\(r.clean($0.value.joined(separator: ", ")).text.prefix(300))]" }
        parts += bools.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        parts += ints.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        if !pairs.isEmpty { parts.append("answers=\(pairs.count)") }
        return parts.joined(separator: "; ")
    }
}
