import Testing
@testable import TrackTasksCore

@Suite("ClaudeArgs")
struct ClaudeArgsTests {
    @Test func codeModeRefusal() {
        var r = AgentRunResult(sessionID: nil)
        r.isError = true
        r.stderr = "Failed to resume session: This session was started in Code Mode (experimental), which isn't available because for now it only works in the interactive terminal, so it can't be resumed here."
        #expect(r.failed && r.errorText == "Сессия Code Mode: продолжить её можно только в терминале")
        r.stderr = "boom"
        #expect(r.errorText == "boom")
    }

    @Test func headlessRunHasNoCodeMode() {
        #expect(!ClaudeArgs.run(systemPrompt: "", model: "", allowedTools: []).contains { $0.contains("CODE_MODE") })
    }

    @Test func permissions() {
        #expect(ClaudeArgs.permissions(.bypass) == ["--dangerously-skip-permissions"])
        #expect(ClaudeArgs.permissions(.ask) == ["--permission-mode", "acceptEdits", "--permission-prompt-tool", "stdio"])
        #expect(ClaudeArgs.permissions(.auto) == ["--permission-mode", "auto", "--permission-prompt-tool", "stdio"])
        #expect(ClaudeArgs.run(systemPrompt: "", model: "", allowedTools: [], permissionMode: .auto).joined(separator: " ")
            .contains("--permission-mode auto --permission-prompt-tool stdio"))
    }

    @Test func restrictedAddsOnlyItsFlags() {
        let base = ClaudeArgs.run(systemPrompt: "s", model: "", allowedTools: ["Read"], tools: ["Read", "Bash"])
        let r = ClaudeArgs.run(systemPrompt: "s", model: "", allowedTools: ["Read"], tools: ["Read", "Bash"], restricted: true)
        #expect(!base.contains("--restricted") && !base.contains("--settings"))
        #expect(r == base + ClaudeArgs.restriction)
        #expect(ClaudeArgs.restriction.first == "--restricted" && ClaudeArgs.restriction.contains(#"{"permissions":{"ask":["Bash"]}}"#))
        let fork = ClaudeArgs.run(systemPrompt: "s", model: "", allowedTools: [], resume: "a", fork: true, resumeAt: "u", restricted: true)
        #expect(fork.contains("--resume-session-at") && fork.contains("--restricted"))
    }

    @Test func chiefHasOnlyTheChannel() throws {
        let a = ClaudeArgs.chief(ChiefChannel(), systemPrompt: "s", model: "haiku", resume: "r")
        func value(_ f: String) -> String? { a.firstIndex(of: f).map { a[$0 + 1] } }
        #expect(a.filter { $0 == "--tools" }.count == 1 && value("--tools") == "")
        #expect(a.filter { $0 == "--allowedTools" }.count == 1 && value("--allowedTools") == "mcp__tracktasks__ping")
        #expect(a.contains("--strict-mcp-config") && a.filter { $0 == "--mcp-config" }.count == 1)
        let config = try #require(value("--mcp-config"))
        // The whole value is fixed: there is no room for a secret or another server.
        #expect(config == #"{"mcpServers":{"tracktasks":{"type":"sdk","name":"tracktasks"}}}"#)
        #expect(a.filter { $0.contains("mcpServers") }.count == 1)
        #expect(a.filter { $0 == "--setting-sources" }.count == 1 && value("--setting-sources") == "")
        #expect(a.contains("--disable-slash-commands") && value("--permission-mode") == "acceptEdits")
        #expect(!a.contains("--dangerously-skip-permissions") && !a.contains("--add-dir") && !a.contains("--settings"))
    }

    @Test func otherRunsHaveNoChannel() {
        for isolated in [false, true] {
            for restricted in [false, true] {
                let a = ClaudeArgs.run(systemPrompt: "", model: "", allowedTools: ["Read"], isolated: isolated, restricted: restricted)
                #expect(!a.contains { $0.contains(ChiefChannel.server) || $0.contains(#""sdk""#) })
            }
        }
    }

    @Test func noToolsIsEmptyValue() {
        #expect(ClaudeArgs.tools([]) == ["--tools", ""])
    }

    @Test func toolsAreCommaSeparated() {
        #expect(ClaudeArgs.tools(["Read", "Grep"]) == ["--tools", "Read,Grep"])
    }

    /// MCP servers of «Файлы» don't touch the code chat, the background runs of the queue and the restriction itself.
    @Test func codeAndQueueArgumentsUnchanged() {
        #expect(ClaudeArgs.isolation == ["--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#,
                                         "--setting-sources", "project,local", "--disable-slash-commands"])
        #expect(ClaudeArgs.restriction == ["--restricted", "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#,
                                           "--settings", #"{"permissions":{"ask":["Bash"]}}"#])
        #expect(ClaudeArgs.restriction(mcp: "/tmp/c.json") == ["--restricted", "--strict-mcp-config", "--mcp-config", "/tmp/c.json",
                                                               "--settings", #"{"permissions":{"ask":["Bash"]}}"#])
        #expect(ClaudeArgs.run(systemPrompt: "s", model: "m", allowedTools: ["Read", "Edit"], isolated: true)
            == ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                "--permission-mode", "acceptEdits", "--permission-prompt-tool", "stdio",
                "--allowedTools", "Read,Edit", "--append-system-prompt", "s", "--model", "m"] + ClaudeArgs.isolation)
    }

    @Test func isolationDisablesUserMCPAndSettings() {
        let a = ClaudeArgs.isolation
        #expect(a.contains("--strict-mcp-config"))
        #expect(a.firstIndex(of: "--mcp-config").map { a[$0 + 1] } == #"{"mcpServers":{}}"#)
        #expect(a.firstIndex(of: "--setting-sources").map { a[$0 + 1] } == "project,local")
    }
}

import Foundation
@testable import TrackTasksCore

@Suite struct SessionForkTests {
    private func info(_ id: String, cwd: String = "/p", prompt: String = "привет", started: Double = 100, updated: Double = 200) -> ClaudeSessionInfo {
        ClaudeSessionInfo(id: id, path: "/x/\(id).jsonl", cwd: cwd, title: "", firstPrompt: prompt,
                          started: Date(timeIntervalSince1970: started), updated: Date(timeIntervalSince1970: updated),
                          turns: 1, taskFile: nil)
    }

    @Test func resumeArgs() {
        #expect(ClaudeArgs.resume("abc", fork: false) == ["--resume", "abc"])
        #expect(ClaudeArgs.resume("abc", fork: true) == ["--resume", "abc", "--fork-session"])
    }

    @Test func matchesCopiedHistoryAfterClick() {
        let p = SessionFork.Pending(parent: "a", cwd: "/p", firstPrompt: "привет", at: Date(timeIntervalSince1970: 150))
        let all = [info("a"), info("b", started: 160, updated: 170), info("c", cwd: "/q", started: 160, updated: 170),
                   info("d", prompt: "другое", started: 160, updated: 170), info("e", started: 90, updated: 100)]
        #expect(SessionFork.match(p, in: all, taken: [])?.id == "b")
        #expect(SessionFork.match(p, in: all, taken: ["b"]) == nil)
    }
}
