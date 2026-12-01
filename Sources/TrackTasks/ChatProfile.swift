import Foundation

/// What the chat is for: projects with code (tasks, git), a folder of documents, or «Главный» over all projects.
enum ChatProfile: String, Sendable {
    case code, files, chief

    /// «Расходы»: kind of the entries.
    var spendKind: String {
        switch self {
        case .code: "Чат"
        case .files: "Файлы"
        case .chief: "Главный"
        }
    }
    var allowedTools: [String] {
        switch self {
        case .code: ClaudeTools.planning
        case .files: ClaudeTools.files
        case .chief: []
        }
    }
    /// nil: the CLI default set.
    var tools: [String]? {
        switch self {
        case .code: nil
        case .files: ClaudeTools.filesAvailable
        case .chief: []
        }
    }
    var restricted: Bool { self == .files }
    /// «Auto» and `/mode`; «files» and «Главный» always go by the app's rules.
    var offersAuto: Bool { self == .code }
    /// «Завести задачу или сделать в чате?», `/tasks`; «files» keeps them in `tasks/` of the folder.
    var usesTasks: Bool { self != .chief }
    /// `beforeSend` (git) and git in the `@` list: «files» never touches git.
    var usesGit: Bool { self == .code }
    /// Copies in the history folder aren't readable for a restricted Claude; «Главный» reads nothing.
    var allowsAttachments: Bool { self == .code }
    /// Files of the folder named in a request (a path, not a copy).
    var namesFiles: Bool { self == .files }
    /// A rule «always» would be written into the user's folder.
    var offersAlways: Bool { self == .code }
    /// A copy of the folder before each run.
    var backsUp: Bool { self == .files }
    /// Its tools are the app's channel (`ClaudeOptions.chief`).
    var usesChannel: Bool { self == .chief }
    var title: String {
        switch self {
        case .code: "Claude Code"
        case .files: "Claude · Файлы"
        case .chief: "Главный"
        }
    }

    /// Local `/` commands of the field. «Главный» has one dialogue: no `/new`.
    var commands: [String] {
        switch self {
        case .code: ["new", "mode", "model", "stop", "tasks", "help"]
        case .files: ["new", "model", "stop", "tasks", "help"]
        case .chief: ["model", "stop", "help"]
        }
    }

    var emptyNote: String {
        switch self {
        case .code: "Claude читает проекты и пишет в tasks/, about.md и spectrack.md. "
        case .files: "Claude видит только эту папку. Новое он кладёт в «Результаты/», исходные файлы меняет только по прямой просьбе; перед каждым ответом приложение делает копию папки. Команды — только с твоего разрешения. "
        case .chief: "«Главный» сам код не трогает: заводит задачи, ставит их в очередь и ведёт до конца. Что можно без тебя, решает приложение. "
        }
    }
}
