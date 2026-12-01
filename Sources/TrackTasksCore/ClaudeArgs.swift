import Foundation

/// Pure pieces of the `claude` command line, kept here so they are covered by tests.
public enum ClaudeArgs {
    /// Isolated run: no user MCP servers, plugins, hooks, user-level settings or slash commands
    /// (checked against claude 2.1.x `--help`).
    public static let isolation = isolation(mcp: #"{"mcpServers":{}}"#, sources: "project,local")

    /// `mcp`: JSON of the only MCP servers. Empty `sources`: no settings, hooks or CLAUDE.md of cwd either (checked on 2.1.325).
    static func isolation(mcp: String, sources: String) -> [String] {
        ["--strict-mcp-config", "--mcp-config", mcp, "--setting-sources", sources, "--disable-slash-commands"]
    }

    /// «Главный»: nothing but the tools of the app's channel, whatever the other options say.
    public static func chief(_ channel: ChiefChannel, systemPrompt: String, model: String, resume: String? = nil,
                             partial: Bool = false) -> [String] {
        var args = run(systemPrompt: systemPrompt, model: model, allowedTools: channel.allowedTools, resume: resume,
                       tools: [], partial: partial)
        args += isolation(mcp: ChiefChannel.config, sources: "")
        return args
    }

    /// Prefix of an interactive `claude` in a shell: Code Mode on. Only the interactive terminal has it (`-p` ignores
    /// the variable, checked on 2.1.325), and a session started in it is resumed only with it. Sessions started
    /// without it resume as before; a `0` in the user's settings still turns it off.
    public static let codeMode = "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1"

    /// `-p --resume` (a fork too) of a Code Mode session is refused with this text in stderr.
    public static func refusedCodeMode(_ error: String) -> Bool {
        error.contains("session was started in Code Mode")
    }

    /// In `auto` claude decides by itself; what it still asks about comes over stdio, like in `ask`.
    public static func permissions(_ mode: AgentPermissionMode) -> [String] {
        switch mode {
        case .ask: ["--permission-mode", "acceptEdits", "--permission-prompt-tool", "stdio"]
        case .auto: ["--permission-mode", "auto", "--permission-prompt-tool", "stdio"]
        case .bypass: ["--dangerously-skip-permissions"]
        }
    }

    /// Full command line of one headless run. The order matters: `--allowedTools` is variadic, so the prompt
    /// goes via stdin, never as a trailing argument. stream-json input keeps stdin open as a control channel:
    /// claude asks for permissions there (`can_use_tool`) and we answer — like the Agent SDK does.
    public static func run(systemPrompt: String, model: String, allowedTools: [String], permissionMode: AgentPermissionMode = .ask,
                           resume: String? = nil, fork: Bool = false, resumeAt: String? = nil, addDirs: [String] = [],
                           isolated: Bool = false, tools: [String]? = nil, partial: Bool = false,
                           readOnly: [String] = [], restricted: Bool = false, mcpConfig: String? = nil) -> [String] {
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
        if partial { args.append("--include-partial-messages") }
        args += permissions(permissionMode)
        args += ["--allowedTools", allowedTools.joined(separator: ","), "--append-system-prompt", systemPrompt]
        if !model.isEmpty { args += ["--model", model] }
        if let resume { args += ClaudeArgs.resume(resume, fork: fork, at: resumeAt) }
        for d in addDirs { args += ["--add-dir", d] }
        if isolated { args += isolation }
        if let tools { args += ClaudeArgs.tools(tools) }
        if !readOnly.isEmpty { args += ["--disallowedTools"] + readOnly.map(noEdits) }
        if restricted { args += restriction(mcp: mcpConfig) }
        return args
    }

    /// «Файлы»: the CLI itself refuses file tools outside cwd, no user MCP servers or settings, and every Bash call asks
    /// (`ask` beats `--allowedTools`). Checked on 2.1.325, also with `--resume --fork-session --resume-session-at`.
    public static let restriction = restriction(mcp: nil)

    /// `mcp`: JSON of the only MCP servers (the document reader of the «Файлы» mode); nil = none. `--strict-mcp-config`
    /// keeps the user's own servers out in both cases.
    public static func restriction(mcp: String?) -> [String] {
        ["--restricted", "--strict-mcp-config", "--mcp-config", mcp ?? #"{"mcpServers":{}}"#,
         "--settings", #"{"permissions":{"ask":["Bash"]}}"#]
    }

    /// Rule that forbids Write, Edit and the like in a folder; it beats the allowed tools (checked on 2.1.325).
    static func noEdits(_ dir: String) -> String { "Edit(/\(dir)/**)" }

    /// `--tools` value: built-in tools available at all. `[]` → `--tools ""` (no tools, checked on 2.1.325).
    public static func tools(_ names: [String]) -> [String] {
        ["--tools", names.joined(separator: ",")]
    }
}

/// Fork of a Claude session: `claude --resume <id> --fork-session` continues the history under a new id,
/// the original session file is not touched (checked on claude 2.1.x, also from another folder).
extension ClaudeArgs {
    /// `at`: uuid of the last message to keep; later ones are left out of the new session. The flag is hidden
    /// in `--help`; checked on 2.1.325: the source jsonl stays byte-identical, an unknown uuid is an error.
    public static func resume(_ id: String, fork: Bool, at point: String? = nil) -> [String] {
        ["--resume", id] + (fork ? ["--fork-session"] : []) + (point.map { ["--resume-session-at", $0] } ?? [])
    }
}

/// Links between a session and its forks. Claude's own files don't record the parent, so the app keeps it.
public enum SessionFork {
    /// A fork started in the terminal: its new id is unknown until the CLI writes the file.
    public struct Pending: Codable, Hashable, Sendable {
        public var parent: String
        public var cwd: String
        public var firstPrompt: String
        public var at: Date
        public init(parent: String, cwd: String, firstPrompt: String, at: Date) {
            self.parent = parent; self.cwd = cwd; self.firstPrompt = firstPrompt; self.at = at
        }
    }

    /// The session that appeared after `p.at` in the same folder with the history copied from the parent
    /// (same first prompt). `taken` are ids already linked or the parent itself. Earliest start wins.
    public static func match(_ p: Pending, in sessions: [ClaudeSessionInfo], taken: Set<String>) -> ClaudeSessionInfo? {
        sessions
            .filter { $0.id != p.parent && !taken.contains($0.id) && $0.cwd == p.cwd
                && $0.firstPrompt == p.firstPrompt && $0.updated >= p.at }
            .min { $0.started < $1.started }
    }
}
