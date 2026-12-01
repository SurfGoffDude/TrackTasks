import Foundation

/// May «Главный» allow an agent's request. Only once: there is no «always» here. A list of what goes to the person,
/// not a sandbox: what a script in the worktree does (`make`, `npm run`, tests) isn't seen.
public enum ChiefPermission {
    public enum Verdict: Equatable, Sendable { case once, ask(String) }

    /// Only Claude's requests show the real command or path: Codex shortens its list of files, the title of an
    /// ACP request is written by the agent itself, and a server's paths are not here.
    public static func check(agent: AgentID, _ p: AgentPermission, worktree: URL?, foreign: Bool) -> Verdict {
        if foreign { return .ask("в задаче чужой текст") }
        guard agent == .claude else { return .ask("запрос этого агента виден не полностью") }
        guard p.isWhole else { return .ask("в запросе есть скрытые поля") }
        guard let worktree, let root = real(worktree.path) else { return .ask("агент работает не в своём worktree") }
        switch p.tool {
        case "Bash": return command(p.title, root: root)
        case "Read", "Edit", "MultiEdit", "Write", "NotebookEdit":
            let start = p.tool + ": "
            guard p.title.hasPrefix(start) else { return .ask("путь не виден") }
            let path = String(p.title.dropFirst(start.count))
            guard path.hasPrefix("/") else { return .ask("путь не полный") }
            return file(path, root: root, base: root).map { .ask($0) } ?? .once
        default: return .ask("неизвестный инструмент \(p.tool)")
        }
    }

    // MARK: Paths

    /// Links followed, also in the folders of a file that doesn't exist yet.
    private static func real(_ path: String) -> String? {
        var head = path, tail: [String] = []
        while true {
            if let r = realpath(head, nil) {
                defer { free(r) }
                let base = String(cString: r)
                return tail.isEmpty ? base : (base == "/" ? "" : base) + "/" + tail.reversed().joined(separator: "/")
            }
            // Exists, but can't be followed (a broken link, no access): where it leads isn't known.
            var st = stat()
            guard lstat(head, &st) != 0, errno == ENOENT, head != "/", !head.isEmpty else { return nil }
            let name = (head as NSString).lastPathComponent
            guard name != "..", name != "." else { return nil }
            tail.append(name)
            head = (head as NSString).deletingLastPathComponent
        }
    }

    private static let secretNames: Set<String> = [
        ".ssh", ".aws", ".gnupg", ".kube", ".docker", ".netrc", ".npmrc", ".pypirc", ".git-credentials", "credentials", "keychains",
        "credentials.json", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "service-account.json",
    ]
    private static let rightsNames: Set<String> = [".git", ".claude", ".codex", ".mcp.json", ".gitmodules"]

    private static func secret(_ path: String) -> Bool {
        path.lowercased().split(whereSeparator: { "/=:,@".contains($0) }).contains { c in
            let s = String(c)
            return secretNames.contains(s) || s.hasPrefix(".env") || s.hasPrefix("secret")
                || [".pem", ".key", ".p12", ".pfx", ".keychain", ".keychain-db", ".mobileprovision"].contains { s.hasSuffix($0) }
        }
    }

    private static func file(_ path: String, root: String, base: String) -> String? {
        if path.split(separator: "/").contains("..") { return "путь с «..»" }
        guard let full = real(path.hasPrefix("/") ? path : base + "/" + path) else { return "путь не разобран" }
        guard full == root || full.hasPrefix(root + "/") else { return "путь вне worktree" }
        let inside = String(full.dropFirst(root.count))
        if secret(path) || secret(inside) { return "похоже на секреты" }
        // Case-insensitive disk. Hooks and settings there are somebody's rights.
        if inside.lowercased().split(separator: "/").contains(where: { rightsNames.contains(String($0)) }) { return "служебные файлы прав и git" }
        return nil
    }

    // MARK: Commands

    private struct Word { var text: String; var op = false }

    /// nil = something a simple reading doesn't understand: substitutions, variables, globs, heredocs, groups, escapes.
    private static func parse(_ s: String) -> [Word]? {
        var out: [Word] = [], cur = "", inWord = false
        let c = Array(s)
        var i = 0
        func flush() { if inWord { out.append(Word(text: cur)) }; cur = ""; inWord = false }
        while i < c.count {
            let ch = c[i]
            switch ch {
            case "'", "\"":
                guard let end = c[(i + 1)...].firstIndex(of: ch) else { return nil }
                let body = c[(i + 1)..<end]
                if ch == "\"", body.contains(where: { "$`\\!".contains($0) }) { return nil }
                cur += String(body)
                inWord = true
                i = end
            case " ", "\t": flush()
            case "|", "&", ";":
                flush()
                if ch != ";", i + 1 < c.count, c[i + 1] == ch { i += 1 }
                out.append(Word(text: ";", op: true))
            case ">":
                // `2>` is a redirection, `a2>` is a word and one.
                if inWord, cur.allSatisfy({ $0 == "1" || $0 == "2" }) { cur = ""; inWord = false }
                flush()
                if i + 1 < c.count, c[i + 1] == ">" { i += 1 }
                if i + 2 < c.count, c[i + 1] == "&", "12".contains(c[i + 2]), i + 3 == c.count || " ;|&".contains(c[i + 3]) {
                    i += 2
                } else {
                    out.append(Word(text: ">", op: true))
                }
            default:
                guard !"$`\\(){}<!~*?[]#\n\r".contains(ch), !(ch.isWhitespace && ch != " "),
                      ch.unicodeScalars.allSatisfy({ !$0.properties.isDefaultIgnorableCodePoint && $0.value >= 32 }) else { return nil }
                cur.append(ch)
                inWord = true
            }
            i += 1
        }
        flush()
        return out
    }

    /// Other programs inside, rights, secrets, network, other processes.
    private static let closed: Set<String> = [
        "sudo", "su", "doas", "sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "fish", "eval", "exec", "source", ".", "env", "xargs", "nohup",
        "time", "command", "builtin", "nice", "timeout", "gtimeout", "stdbuf", "arch", "xcrun", "parallel", "watch", "caffeinate", "script", "expect",
        "if", "for", "while", "until", "case", "function", "select", "trap", "alias", "set", "export", "declare", "typeset", "unset", "printenv",
        "osascript", "open", "launchctl", "crontab", "at", "defaults", "security", "gpg", "pass", "op", "vault", "diskutil", "dd", "mount", "chown",
        "kill", "pkill", "killall", "pbpaste", "pbcopy", "vim", "vi", "nvim", "emacs", "nano", "less", "more", "man", "awk", "gawk", "nawk", "sed", "tar", "unzip",
        "ssh", "scp", "sftp", "rsync", "nc", "ncat", "telnet", "ftp", "curl", "wget", "npx", "bunx", "pnpx", "uvx", "pipx", "gh", "glab", "hub",
        "docker", "podman", "kubectl", "helm", "terraform", "tofu", "pulumi", "aws", "gcloud", "gsutil", "az", "vercel", "netlify", "fly", "flyctl",
        "heroku", "firebase", "wrangler", "railway", "serverless", "supabase", "ansible", "ansible-playbook", "fastlane", "twine", "stripe",
        "altool", "notarytool", "tt", "claude", "codex", "tmux", "screen", "lldb", "gdb",
    ]
    private static let interpreters = ["python", "pypy", "node", "deno", "ruby", "perl", "php", "lua", "tclsh"]
    private static let publishing: Set<String> = ["push", "deploy", "publish", "unpublish", "upload", "деплой"]
    private static let packages: Set<String> = ["npm", "yarn", "pnpm", "bun", "cargo", "gem", "pip", "pip3", "poetry", "uv", "pod", "corepack"]
    private static let packageWords: Set<String> = [
        "release", "login", "logout", "adduser", "token", "deprecate", "dist-tag", "owner", "access", "trunk", "exec", "dlx", "x", "yank", "config", "run-script-shell",
    ]
    private static let localGit: Set<String> = ["status", "diff", "log", "show", "add", "commit", "blame", "ls-files", "rev-parse", "merge-base", "mv", "rm"]

    private static func command(_ text: String, root: String) -> Verdict {
        guard let words = parse(text), !words.isEmpty else { return .ask("команда не разобрана") }
        var argv: [String] = [], redirects = false, any = false
        for w in words + [Word(text: ";", op: true)] {
            if w.op, w.text == ">" {
                if redirects { return .ask("команда не разобрана") }
                redirects = true
            } else if w.op {
                if redirects { return .ask("команда не разобрана") }
                if !argv.isEmpty {
                    any = true
                    if let why = simple(argv, root: root) { return .ask(why) }
                }
                argv = []
            } else if redirects {
                redirects = false
                if w.text != "/dev/null", let why = file(w.text, root: root, base: root) { return .ask("запись: " + why) }
            } else { argv.append(w.text) }
        }
        return any ? .once : .ask("команда не разобрана")
    }

    private static func simple(_ argv: [String], root: String) -> String? {
        let first = argv[0], args = Array(argv.dropFirst())
        if first.isEmpty || !first.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || "0123456789._+-/".unicodeScalars.contains($0)) }) { return "команда не разобрана" }
        if first.contains("/"), !["/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"].contains((first as NSString).deletingLastPathComponent),
           let why = file(first, root: root, base: root) { return why }
        let name = (first as NSString).lastPathComponent.lowercased()
        if closed.contains(name) || name.hasPrefix("mkfs") { return "команда \(name) — только человек" }
        for a in argv {
            if !publishing.isDisjoint(with: ChatIntent.tokens(a)) { return "похоже на push, деплой или публикацию" }
        }
        for a in args {
            if secret(a) { return "похоже на секреты" }
            if a.contains("://") { return "обращение к сети" }
            if a.hasPrefix("-") {
                // `-o/path`, `--out=/path`, `--out=../x`
                for part in a.split(separator: "=").dropFirst() { if let why = file(String(part), root: root, base: root) { return why } }
                if !a.contains("="), let at = a.firstIndex(of: "/"), let why = file(String(a[at...]), root: root, base: root) { return why }
                if a.split(separator: "/").contains(where: { $0.hasSuffix("..") }) { return "путь с «..»" }
            } else {
                for part in [a] + a.split(whereSeparator: { "=:,@".contains($0) }).map(String.init) {
                    if let why = file(part, root: root, base: root) { return why }
                }
            }
        }
        let plain = args.filter { !$0.hasPrefix("-") }
        switch name {
        case "git":
            guard let sub = args.first, localGit.contains(sub) else { return "эта команда git — только человек" }
            if args.contains(where: { $0.hasPrefix("--ext-diff") || $0.hasPrefix("--textconv") || $0.hasPrefix("--no-verify") }) { return "эта команда git — только человек" }
        case "rm", "rmdir", "mv", "unlink", "trash":
            if plain.contains(where: { real($0.hasPrefix("/") ? $0 : root + "/" + $0) == root }) { return "удаление всего worktree" }
        case "find", "fd":
            if args.contains(where: { $0.hasPrefix("-exec") || $0.hasPrefix("-ok") || $0.hasPrefix("-x") || $0.hasPrefix("-X") || $0.hasPrefix("--exec") }) { return "команда запускает другую" }
        case "rg":
            if args.contains(where: { $0.hasPrefix("--pre") || $0.hasPrefix("--hostname-bin") }) { return "команда запускает другую" }
        case "cd", "pushd", "popd":
            if plain.count != 1 || args.count != 1 { return "команда не разобрана" }
        case _ where interpreters.contains(where: { name.hasPrefix($0) }):
            guard let script = args.first, !script.hasPrefix("-") else { return "код в строке — только человек" }
        case _ where packages.contains(name):
            if !packageWords.isDisjoint(with: args) { return "публикация, вход или запуск чужого кода" }
        default: break
        }
        return nil
    }
}
