import Foundation
import Testing
@testable import TrackTasksCore

@Suite("Office: среда Python", .serialized)
struct OfficeEnvTests {
    private func base() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-oenv-" + UUID().uuidString).appendingPathComponent("office")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func install(_ base: URL, python: Bool = true) throws -> OfficeEnv.Manifest {
        let m = OfficeEnv.Manifest(env: OfficeEnv.attemptName(), python: "/p/python3.14", pythonVersion: "3.14.4", packages: ["a": "1"])
        let bin = base.appendingPathComponent(m.env + "/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        if python {
            try "#!/bin/sh\n".write(to: bin.appendingPathComponent("python"), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("python").path)
        }
        try OfficeEnv.writeManifest(m, to: base)
        return m
    }

    @Test func versionsAndPicking() {
        #expect(OfficeEnv.Version(parsing: "Python 3.14.4\n") == .init(3, 14, 4))
        #expect(OfficeEnv.Version(parsing: "3.13") == .init(3, 13, 0) && OfficeEnv.Version(parsing: "Python 3.15.0rc1")?.minor == 15)
        #expect(OfficeEnv.Version(parsing: "хм") == nil)
        #expect([9, 11, 12, 14, 15].map { OfficeEnv.Version(3, $0).supported } == [false, false, true, true, false])
        let a = OfficeEnv.Found(path: "/a", version: .init(3, 9, 6)), b = OfficeEnv.Found(path: "/b", version: .init(3, 13, 1)), c = OfficeEnv.Found(path: "/c", version: .init(3, 14, 4))
        #expect(OfficeEnv.pick([a, b, c]) == .use(c) && OfficeEnv.pick([a, b]) == .use(b))
        #expect(OfficeEnv.pick([a]) == .unsuitable(a) && OfficeEnv.pick([]) == .none)
        #expect(OfficeEnv.pick([.init(path: "/n", version: .init(3, 15, 0)), a]) == .unsuitable(.init(path: "/n", version: .init(3, 15, 0))))
    }

    @Test func systemPythonOnlyWithDeveloperTools() {
        let with = OfficeEnv.pythonCandidates(home: "/h", developerTools: true), without = OfficeEnv.pythonCandidates(home: "/h", developerTools: false)
        #expect(with.contains("/usr/bin/python3") && !without.contains("/usr/bin/python3"))
        #expect(without.first == "/opt/homebrew/bin/python3.14" && without.contains("/h/.local/bin/python3.12") && without.contains("/usr/local/bin/python3.13"))
    }

    @Test func stateFollowsCurrentJSON() throws {
        let base = try base()
        let found = OfficeEnv.Found(path: "/p", version: .init(3, 14, 4))
        #expect(OfficeEnv.state(base: base, installing: false, pick: .none) == .noPython)
        #expect(OfficeEnv.state(base: base, installing: false, pick: .unsuitable(.init(path: "/o", version: .init(3, 9, 6)))) == .unsuitablePython(found: "3.9.6 (/o)"))
        #expect(OfficeEnv.state(base: base, installing: false, pick: .use(found)) == .notInstalled)
        #expect(OfficeEnv.state(base: base, installing: true, pick: .use(found)) == .installing)
        // a folder of an attempt without current.json is no environment
        try FileManager.default.createDirectory(at: base.appendingPathComponent(OfficeEnv.attemptName() + "/bin"), withIntermediateDirectories: true)
        #expect(OfficeEnv.state(base: base, installing: false, pick: .use(found)) == .notInstalled)
        let m = try install(base)
        #expect(OfficeEnv.state(base: base, installing: false, pick: .none) == .ready(python: base.appendingPathComponent(m.env + "/bin/python").path, packages: 1))
        try FileManager.default.removeItem(at: base.appendingPathComponent(m.env + "/bin/python"))
        if case .broken(let why) = OfficeEnv.state(base: base, installing: false, pick: .use(found)) { #expect(why.contains("переустанови")) } else { Issue.record("ожидалось broken") }
        try "{мусор".write(to: OfficeEnv.manifestURL(base), atomically: true, encoding: .utf8)
        if case .broken = OfficeEnv.state(base: base, installing: false, pick: .use(found)) {} else { Issue.record("битый current.json = broken") }
    }

    @Test func leftoversAndRemovalTouchOnlyOwnFolders() throws {
        let base = try base(), outside = base.deletingLastPathComponent().appendingPathComponent("мои-файлы")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "важное".write(to: outside.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let m = try install(base)
        let stale = base.appendingPathComponent(OfficeEnv.attemptName())
        try FileManager.default.createDirectory(at: stale.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let link = base.appendingPathComponent(OfficeEnv.attemptName())
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let other = base.appendingPathComponent("env-not-a-uuid")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        #expect(OfficeEnv.removeLeftovers(base: base) == 2)
        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: stale.path) && fm.fileExists(atPath: base.appendingPathComponent(m.env).path) && fm.fileExists(atPath: other.path))
        #expect((try? fm.destinationOfSymbolicLink(atPath: link.path)) == nil && fm.fileExists(atPath: outside.appendingPathComponent("a.txt").path))
        OfficeEnv.removeAll(base: base)
        #expect(!fm.fileExists(atPath: base.appendingPathComponent(m.env).path) && OfficeEnv.manifest(base) == nil && fm.fileExists(atPath: other.path))
        #expect(!OfficeEnv.removeAttempt(other) && fm.fileExists(atPath: other.path))
    }

    @Test func lockIsPinnedAndHashed() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/office/requirements.lock")
        let text = try String(contentsOf: url, encoding: .utf8)
        let pkgs = OfficeEnv.packages(lock: text)
        let names = Set(pkgs.map { $0.name.lowercased() })
        #expect(["python-pptx", "openpyxl", "python-docx", "pypdf", "matplotlib", "numpy", "pillow", "lxml"].allSatisfy(names.contains))
        #expect(pkgs.allSatisfy { !$0.version.isEmpty && $0.bytes > 0 })
        // every requirement is pinned with ==, has hashes, and nothing else (no URLs, no unpinned names)
        let blocks = text.components(separatedBy: "\n").filter { !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.contains("--hash=") }
        #expect(blocks.count == pkgs.count && blocks.allSatisfy { $0.contains("==") && !$0.contains("http") && !$0.contains(">") && !$0.contains("<") })
        #expect(text.components(separatedBy: "--hash=sha256:").count - 1 >= pkgs.count)
        #expect(!text.contains("--index-url") && !text.contains("--extra-index-url") && !text.contains("git+"))
    }

    @Test func pipRunsOnlyHashedWheelsFromPyPI() {
        let a = OfficeEnv.pipArguments(lock: URL(fileURLWithPath: "/l/requirements.lock"))
        for f in ["--require-hashes", "--no-deps", "--no-cache-dir", "--isolated"] { #expect(a.contains(f)) }
        #expect(zip(a, a.dropFirst()).contains { $0 == "--only-binary" && $1 == ":all:" })
        #expect(zip(a, a.dropFirst()).contains { $0 == "--index-url" && $1 == "https://pypi.org/simple" } && a.suffix(2) == ["-r", "/l/requirements.lock"])
        #expect(OfficeEnv.pipEnvironment["PIP_CONFIG_FILE"] == "/dev/null")
        #expect(OfficeEnv.verifyScript.contains("import_module") && OfficeEnv.modules.allSatisfy { OfficeEnv.verifyScript.contains("\"\($0)\"") })
    }

    @Test func mcpConfigNamesTheReaderAndTheRoot() throws {
        let json = OfficeEnv.mcpConfig(python: "/s/env-1/bin/python", reader: "/app/R/office/office_reader.py", root: "/Users/u/Мои файлы")
        let o = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: [String: Any]]])
        let s = try #require(o["mcpServers"]?[OfficeEnv.serverName])
        #expect(o["mcpServers"]?.count == 1 && s["command"] as? String == "/s/env-1/bin/python")
        #expect(s["args"] as? [String] == ["-I", "-B", "/app/R/office/office_reader.py", "serve", "--root", "/Users/u/Мои файлы"])
        #expect(OfficeEnv.allowedTool == "mcp__tracktasks_office__read_document")
    }

    @Test func folderThatCouldRewriteTheReaderIsRefused() throws {
        let top = try base().deletingLastPathComponent().resolvingSymlinksInPath()
        let office = top.appendingPathComponent("office"), app = top.appendingPathComponent("App.app")
        let docs = top.appendingPathComponent("docs")
        for d in [app, docs] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let protected = [office.path, app.path, ""]
        #expect(OfficeEnv.conflict(folder: docs.path, protected: protected) == nil)
        #expect(OfficeEnv.conflict(folder: top.path, protected: protected) != nil)
        #expect(OfficeEnv.conflict(folder: top.deletingLastPathComponent().path, protected: protected) != nil)
        #expect(OfficeEnv.conflict(folder: office.path, protected: protected) != nil)
        #expect(OfficeEnv.conflict(folder: office.appendingPathComponent("env-1").path, protected: protected) != nil)
        #expect(OfficeEnv.conflict(folder: app.path + "/Contents", protected: protected) != nil)
        // a link to the protected folder is followed
        let link = top.appendingPathComponent("ссылка")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
        #expect(OfficeEnv.conflict(folder: link.path, protected: protected) != nil)
        #expect(OfficeEnv.conflict(folder: top.path + "/docs-other", protected: protected) == nil)
    }

    @Test func restrictedRunKeepsOnlyTheReaderServer() {
        let cfg = OfficeEnv.mcpConfig(python: "/e/python", reader: "/r.py", root: "/f")
        let a = ClaudeArgs.run(systemPrompt: "s", model: "", allowedTools: ["Read", OfficeEnv.allowedTool], restricted: true, mcpConfig: cfg)
        #expect(a.suffix(6) == ClaudeArgs.restriction(mcp: cfg) && a.filter { $0 == "--strict-mcp-config" }.count == 1 && a.filter { $0 == "--mcp-config" }.count == 1)
        #expect(!a.contains(#"{"mcpServers":{}}"#) && a.contains("Read,mcp__tracktasks_office__read_document"))
        let none = ClaudeArgs.run(systemPrompt: "s", model: "", allowedTools: ["Read"], restricted: true)
        #expect(none.suffix(6) == ClaudeArgs.restriction && ClaudeArgs.restriction == ClaudeArgs.restriction(mcp: nil))
        // the reader is attached to the «Файлы» chat only
        let code = ClaudeArgs.run(systemPrompt: "s", model: "", allowedTools: ["Read"], mcpConfig: cfg)
        #expect(!code.contains("--mcp-config") && !code.contains("--restricted"))
    }
}
