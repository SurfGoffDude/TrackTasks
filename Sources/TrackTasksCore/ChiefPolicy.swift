import Foundation

/// What «Главный» may do by itself. Pure: the tools collect the facts, the code decides, not the model.
public enum ChiefPolicy {
    public enum Action: CaseIterable, Sendable {
        case read, editTask, errand, enqueue, cancelRun, followUp, approvePlan
        case merge, resolveConflict, answerAgent, startServer, push, deploy, approvePermission
        /// Always the person's.
        case forcePush, deleteData, deleteRemoteBranch, deleteRemoteTag, unknownCommand, secrets, payment, changeRights
    }

    public enum Decision: Equatable, Sendable {
        case allow
        /// Gives nothing until the person presses the button.
        case ask(String)
        case deny(String)
    }

    /// No defaults: a fact that isn't known must be given as the forbidding one.
    public struct Facts: Sendable {
        /// The app knows the project.
        public var knownProject: Bool
        /// The run belongs to the errand the call is made for.
        public var ownRun: Bool
        public var trusted: Bool
        /// `ChiefTrust.mayMerge`: the check is the one the person saw.
        public var verifyApproved: Bool
        /// Text from outside in the task or its log.
        public var foreign: Bool
        public var scheduled: Bool
        public var pipeline: Bool
        public var ownWorktree: Bool
        public var severalRepos: Bool
        public var reviewOK: Bool
        public var verifyPassed: Bool
        /// The exact text of the server or deploy command is confirmed by the person.
        public var commandConfirmed: Bool
        /// For push and deploy.
        public var request: ChiefRequest.Verdict
        /// For `approvePermission`.
        public var permission: ChiefPermission.Verdict

        public init(knownProject: Bool, ownRun: Bool, trusted: Bool, verifyApproved: Bool, foreign: Bool, scheduled: Bool, pipeline: Bool, ownWorktree: Bool,
                    severalRepos: Bool, reviewOK: Bool, verifyPassed: Bool, commandConfirmed: Bool,
                    request: ChiefRequest.Verdict, permission: ChiefPermission.Verdict) {
            self.knownProject = knownProject; self.ownRun = ownRun
            self.trusted = trusted; self.verifyApproved = verifyApproved; self.foreign = foreign; self.scheduled = scheduled
            self.pipeline = pipeline; self.ownWorktree = ownWorktree; self.severalRepos = severalRepos; self.reviewOK = reviewOK
            self.verifyPassed = verifyPassed; self.commandConfirmed = commandConfirmed; self.request = request; self.permission = permission
        }
    }

    public static func decide(_ action: Action, _ f: Facts) -> Decision {
        if let why = personal(action) { return .ask(why) }
        if !f.knownProject { return .deny("приложение не знает такой проект") }
        if action == .merge {
            if !f.ownWorktree { return .deny("у задачи нет своей ветки") }
            if !f.reviewOK { return .deny("нет ревью «ОК»") }
            if !f.verifyPassed { return .deny("проверка не прошла") }
        }
        switch action {
        case .merge, .push, .deploy, .approvePlan:
            if f.foreign { return .ask("в задаче чужой текст") }
            if f.scheduled { return .ask("задача по расписанию") }
            if f.pipeline { return .ask("задача пайплайна") }
        case .approvePermission:
            if f.foreign { return .ask("в задаче чужой текст") }
        default: break
        }
        switch action {
        // Nothing here runs code.
        case .read, .editTask, .errand: return .allow
        case .cancelRun: return f.ownRun ? .allow : .ask("запуск не этого поручения")
        default: break
        }
        if !f.trusted { return .ask("проекту не включено доверие") }
        switch action {
        case .merge:
            if f.severalRepos { return .ask("несколько репозиториев") }
            return f.verifyApproved ? .allow : .ask("verify изменилась после включения доверия")
        case .resolveConflict: return f.ownWorktree ? .allow : .ask("конфликт не в worktree задачи")
        case .enqueue, .followUp, .approvePlan, .answerAgent: return .allow
        case .startServer: return f.commandConfirmed ? .allow : .ask("команда сервера не подтверждена")
        case .push: return asked(f)
        case .deploy: return f.commandConfirmed ? asked(f) : .ask("команда deploy не подтверждена")
        case .approvePermission:
            if !f.ownWorktree { return .ask("агент работает не в своём worktree") }
            return switch f.permission { case .once: .allow; case .ask(let why): .ask(why) }
        case .read, .editTask, .errand, .cancelRun,
             .forcePush, .deleteData, .deleteRemoteBranch, .deleteRemoteTag, .unknownCommand, .secrets, .payment, .changeRights:
            return .ask("только человек")
        }
    }

    private static func asked(_ f: Facts) -> Decision {
        switch f.request { case .asked: .allow; case .notAsked(let why): .ask(why) }
    }

    private static func personal(_ a: Action) -> String? {
        switch a {
        case .forcePush: "force-push — только человек"
        case .deleteData: "удаление данных — только человек"
        case .deleteRemoteBranch, .deleteRemoteTag: "удаление на remote — только человек"
        case .unknownCommand: "неизвестная команда — только человек"
        case .secrets: "секреты — только человек"
        case .payment: "оплата — только человек"
        case .changeRights: "права меняет только человек"
        case .read, .editTask, .errand, .enqueue, .cancelRun, .followUp, .approvePlan,
             .merge, .resolveConflict, .answerAgent, .startServer, .push, .deploy, .approvePermission: nil
        }
    }
}

/// «Человек прямо попросил»: the model gives a message and a quote, the code checks them. In doubt — the button.
public enum ChiefRequest {
    public enum Action: CaseIterable, Sendable { case push, deploy }
    public enum Verdict: Equatable, Sendable { case asked, notAsked(String) }

    public struct Message: Sendable {
        public var id: String
        public var errand: String
        public var text: String
        /// Typed by the person in the chat: not a task, log, issue, attachment or an agent's answer.
        public var typed: Bool
        public init(id: String, errand: String, text: String, typed: Bool) {
            self.id = id; self.errand = errand; self.text = text; self.typed = typed
        }
    }

    private static let forms: [Action: Set<String>] = [
        .push: ["push", "пуш", "пушь", "пушьте", "пушни", "пушить", "запуш", "запушь", "запушьте", "запушить"],
        .deploy: ["deploy", "деплой", "деплойте", "деплоить", "задеплой", "задеплойте", "задеплоить"],
    ]
    private static let negations: Set<String> = [
        "не", "ни", "нет", "нельзя", "без", "никогда", "незачем", "рано", "стоп", "отмена", "отмени", "отменяю", "отложи", "передумал", "передумала",
        "not", "no", "never", "without", "stop", "cancel", "cannot", "dont", "don", "t", "avoid", "skip", "abort", "wait",
    ]
    /// The condition isn't checked by anyone.
    private static let conditions: Set<String> = [
        "если", "когда", "после", "потом", "позже", "пока", "завтра", "if", "when", "after", "later", "until", "unless", "once", "tomorrow",
    ]
    private static let questions: Set<String> = ["ли", "почему", "зачем", "как", "что", "кто", "где", "why", "how", "what", "who", "where"]

    /// `messages` in the order they were written; `project` — the target; `current` — the chat's project;
    /// `projects` — names of all projects: a request that names another one isn't about this one.
    public static func check(quote: String, messageID: String, errand: String, messages: [Message], action: Action,
                             project: String, current: String?, projects: [String]) -> Verdict {
        let found = messages.indices.filter { messages[$0].id == messageID }
        guard found.count == 1, let at = found.first else { return .notAsked("сообщение не найдено") }
        let m = messages[at]
        guard m.errand == errand else { return .notAsked("сообщение из другого поручения") }
        guard m.typed else { return .notAsked("сообщение набрано не человеком") }
        let quote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return .notAsked("пустая цитата") }
        guard names(quote, action) else { return .notAsked("в цитате нет слова о нужном действии") }
        // Text someone else wrote, most likely.
        if m.text.contains("```") || m.text.split(separator: "\n").contains(where: { $0.drop { $0 == " " }.hasPrefix(">") }) {
            return .notAsked("в сообщении есть вставленный текст")
        }
        let places = ranges(of: quote, in: m.text)
        guard !places.isEmpty else { return .notAsked("цитаты нет в сообщении дословно") }

        let sentences = sentences(m.text)
        // Every place the quote is at: which of them was meant isn't known.
        let quoted = sentences.indices.filter { i in places.contains { $0.overlaps(sentences[i]) } }
        for i in quoted {
            let s = m.text[sentences[i]], words = Set(ChatIntent.tokens(String(s)))
            if s.contains("?") || s.contains("？") || !words.isDisjoint(with: questions) { return .notAsked("это вопрос, а не просьба") }
            if !words.isDisjoint(with: conditions) { return .notAsked("просьба с условием") }
        }
        let first = quoted.first ?? 0
        for i in sentences.indices {
            let s = String(m.text[sentences[i]])
            // Also «Не пушь. …пуш» and «Запушь. Хотя нет».
            if negated(s), i >= first || names(s, action) { return .notAsked("в сообщении есть отрицание") }
        }
        for later in messages[(at + 1)...] where later.errand == errand && later.typed && negated(later.text) {
            if names(later.text, action) || ChatIntent.tokens(later.text).count <= 4 { return .notAsked("человек потом отменил просьбу") }
        }

        let here = quoted.map { String(m.text[sentences[$0]]) }.joined(separator: " ")
        var named = mentioned(here, projects + [project])
        if named.isEmpty { named = mentioned(m.text, projects + [project]) }
        guard named.isEmpty ? current == project : named == [project] else { return .notAsked("просьба не про этот проект") }
        return .asked
    }

    /// Did the person ask for it at all: the last message that names it decides. Gives no right, only keeps an
    /// errand from ending without it.
    public static func mentioned(_ messages: [Message], _ action: Action) -> Bool {
        messages.last { $0.typed && names($0.text, action) }.map { !negated($0.text) } ?? false
    }

    private static func names(_ s: String, _ a: Action) -> Bool { !forms[a]!.isDisjoint(with: ChatIntent.tokens(s)) }
    private static func negated(_ s: String) -> Bool { !negations.isDisjoint(with: ChatIntent.tokens(s)) }

    private static func mentioned(_ s: String, _ projects: [String]) -> Set<String> {
        let words = ChatIntent.tokens(s)
        return Set(projects.filter { p in
            let name = ChatIntent.tokens(p)
            return !name.isEmpty && words.indices.contains { words[$0...].starts(with: name) }
        })
    }

    /// Whole words only: «пуш» is not in «пушка».
    private static func ranges(of quote: String, in text: String) -> [Range<String.Index>] {
        func word(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        var out: [Range<String.Index>] = [], from = text.startIndex
        while let r = text.range(of: quote, options: .literal, range: from..<text.endIndex) {
            let before = r.lowerBound == text.startIndex || !word(text[text.index(before: r.lowerBound)]) || !word(quote.first!)
            let after = r.upperBound == text.endIndex || !word(text[r.upperBound]) || !word(quote.last!)
            if before, after { out.append(r) }
            from = text.index(after: r.lowerBound)
        }
        return out
    }

    /// A line break ends nothing: «не\nдеплой» is one sentence. Neither does a dot inside a word.
    private static func sentences(_ text: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = [], start = text.startIndex, i = text.startIndex
        while i < text.endIndex {
            let next = text.index(after: i)
            if ".!?…？".contains(text[i]), next == text.endIndex || text[next].isWhitespace {
                out.append(start..<next)
                start = next
            }
            i = next
        }
        if start < text.endIndex { out.append(start..<text.endIndex) }
        return out
    }
}
