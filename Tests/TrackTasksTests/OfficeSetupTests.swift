import Foundation
import Testing
import TrackTasksCore
@testable import TrackTasks

/// Install of the document environment with a stand-in Python (a shell script): no network, nothing outside a temp folder.
@Suite("Office: установка среды", .serialized)
struct OfficeSetupTests {
    private struct Box {
        let top: URL, base: URL, lock: URL, python: String, mode: URL
        func set(_ m: String) throws { try m.write(to: mode, atomically: true, encoding: .utf8) }
        var installer: OfficeInstaller { OfficeInstaller(base: base, lock: lock, python: .init(path: python, version: .init(3, 14, 4)), pipTimeout: 20) }
        var attempts: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []).filter(OfficeEnv.isAttempt).sorted() }
    }

    private static func script(mode: URL) -> String {
        """
        #!/bin/sh
        mode=$(cat "\(mode.path)")
        case "$1 $2" in
        "-m venv")
          [ "$mode" = venvfail ] && { echo "venv boom" >&2; exit 1; }
          mkdir -p "$3/bin" && cp "$0" "$3/bin/python" && chmod +x "$3/bin/python"; exit 0 ;;
        "-m pip")
          [ "$mode" = pipfail ] && { echo "pip boom" >&2; exit 1; }
          [ "$mode" = hang ] && exec sleep 30
          echo "Collecting foo"; exit 0 ;;
        "-I -c")
          [ "$mode" = importfail ] && { echo "ImportError: pptx" >&2; exit 1; }
          if [ "$mode" = wrongversion ]; then echo '{"foo":"1.0","bar":"9.9"}'; else echo '{"foo":"1.0","bar":"2.0"}'; fi; exit 0 ;;
        esac
        echo "$@"
        """
    }

    private func box() throws -> Box {
        let fm = FileManager.default
        let top = fm.temporaryDirectory.appendingPathComponent("tt-osetup-" + UUID().uuidString)
        let base = top.appendingPathComponent("office")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let lock = top.appendingPathComponent("requirements.lock"), mode = top.appendingPathComponent("mode"), py = top.appendingPathComponent("pyhome/bin/python3.14")
        try fm.createDirectory(at: py.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#pkg foo 1.0 100\nfoo==1.0 \\\n    --hash=sha256:00\n#pkg bar 2.0 200\nbar==2.0 \\\n    --hash=sha256:11\n".write(to: lock, atomically: true, encoding: .utf8)
        try "ok".write(to: mode, atomically: true, encoding: .utf8)
        try Self.script(mode: mode).write(to: py, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: py.path)
        return Box(top: top, base: base, lock: lock, python: py.path, mode: mode)
    }

    private func install(_ b: Box, cancel: OfficeInstaller.Cancel = .init()) async -> Result<OfficeEnv.Manifest, Error> {
        let i = b.installer
        return await Task.detached { Result { try i.install(cancel: cancel) { _ in } } }.value
    }

    @Test func successWritesCurrentJSONLast() async throws {
        let b = try box()
        let m = try await install(b).get()
        #expect(OfficeEnv.manifest(b.base) == m && b.attempts == [m.env] && m.packages == ["foo": "1.0", "bar": "2.0"] && m.pythonVersion == "3.14.4")
        #expect(OfficeEnv.state(base: b.base, installing: false, pick: .none) == .ready(python: b.base.appendingPathComponent(m.env + "/bin/python").path, packages: 2))
    }

    @Test func failureOfAnyStepLeavesNoEnvironment() async throws {
        for (mode, text) in [("venvfail", "venv boom"), ("pipfail", "pip boom"), ("importfail", "ImportError"), ("wrongversion", "bar")] {
            let b = try box()
            try b.set(mode)
            guard case .failure(let e) = await install(b) else { Issue.record("\(mode): ожидалась ошибка"); continue }
            #expect(e.localizedDescription.contains(text), "\(mode): \(e.localizedDescription)")
            #expect(OfficeEnv.manifest(b.base) == nil && !FileManager.default.fileExists(atPath: OfficeEnv.manifestURL(b.base).path) && b.attempts.isEmpty, "\(mode)")
            #expect(OfficeEnv.state(base: b.base, installing: false, pick: .use(.init(path: b.python, version: .init(3, 14, 4)))) == .notInstalled)
        }
    }

    @Test func cancelStopsTheProcessAndLeavesNothing() async throws {
        let b = try box()
        try b.set("hang")
        let c = OfficeInstaller.Cancel()
        let started = Date()
        let task = Task { await install(b, cancel: c) }
        // cancel whenever: before the process starts the flag is checked, after it the tree is killed
        try await Task.sleep(for: .milliseconds(400))
        c.cancel()
        guard case .failure(let e) = await task.value, case OfficeInstaller.Failure.cancelled = e else { Issue.record("ожидалась отмена"); return }
        #expect(Date().timeIntervalSince(started) < 15 && b.attempts.isEmpty && OfficeEnv.manifest(b.base) == nil)
    }

    @Test func crashBeforeCommitLeavesNoEnvironmentAndTheLeftoverIsCleaned() async throws {
        let b = try box()
        struct Boom: Error {}
        var i = b.installer
        i.beforeCommit = { throw Boom() }
        let r = await Task.detached { [i] in Result { try i.install(cancel: .init()) { _ in } } }.value
        if case .success = r { Issue.record("ожидалась ошибка") }
        #expect(OfficeEnv.manifest(b.base) == nil && b.attempts.isEmpty)
        // a process that died mid-way leaves a folder; it is not an environment and goes at the next start
        let stale = b.base.appendingPathComponent(OfficeEnv.attemptName())
        try FileManager.default.createDirectory(at: stale.appendingPathComponent("bin"), withIntermediateDirectories: true)
        #expect(OfficeEnv.state(base: b.base, installing: false, pick: .use(.init(path: b.python, version: .init(3, 14, 4)))) == .notInstalled)
        let m = try await install(b).get()
        #expect(b.attempts == [m.env])
    }

    @Test func failedReinstallKeepsTheWorkingEnvironment() async throws {
        let b = try box()
        let first = try await install(b).get()
        try b.set("pipfail")
        if case .success = await install(b) { Issue.record("ожидалась ошибка") }
        #expect(OfficeEnv.manifest(b.base) == first && b.attempts == [first.env])
        #expect(OfficeEnv.state(base: b.base, installing: false, pick: .none).isReady)
        try b.set("ok")
        let second = try await install(b).get()
        #expect(second.env != first.env && OfficeEnv.manifest(b.base) == second && b.attempts == [second.env])
    }

    @Test func secondInstallerIsRefused() async throws {
        let b = try box()
        let fd = open(b.base.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o600)
        defer { close(fd) }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        guard case .failure(let e) = await install(b), case OfficeInstaller.Failure.busy = e else { Issue.record("ожидалось busy"); return }
        #expect(b.attempts.isEmpty && OfficeEnv.manifest(b.base) == nil)
    }

    @Test func checkFindsAWorkingAndABrokenEnvironment() async throws {
        let b = try box()
        #expect(OfficeInstaller.verify(base: b.base, lock: b.lock) == "Среда не установлена.")
        _ = try await install(b).get()
        let (base, lock) = (b.base, b.lock)
        #expect(await Task.detached { OfficeInstaller.verify(base: base, lock: lock) }.value == nil)
        try b.set("importfail")
        #expect(await Task.detached { OfficeInstaller.verify(base: base, lock: lock) }.value?.contains("повреждена") == true)
    }

    // MARK: Store

    @MainActor private func store(_ b: Box, _ pick: OfficeEnv.Pick) -> OfficeStore {
        OfficeStore(base: b.base, lock: b.lock, reader: b.top.appendingPathComponent("office/office_reader.py"), finder: { pick })
    }

    @MainActor private func settle(_ s: OfficeStore, _ done: @MainActor () -> Bool) async {
        for _ in 0..<1500 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @MainActor @Test func storeReadsStateOnRefreshAndRemoves() async throws {
        let b = try box()
        let py = OfficeEnv.Found(path: b.python, version: .init(3, 14, 4))
        let s = store(b, .none)
        #expect(!s.probed && s.packages.map(\.name) == ["foo", "bar"] && s.totalBytes == 300)
        s.refresh()
        await settle(s) { s.probed }
        #expect(s.state == .noPython)
        let old = OfficeEnv.Found(path: "/old", version: .init(3, 9, 6))
        let u = store(b, .unsuitable(old))
        u.refresh()
        await settle(u) { u.probed }
        #expect(u.state == .unsuitablePython(found: "3.9.6 (/old)"))
        let ok = store(b, .use(py))
        ok.refresh()
        await settle(ok) { ok.probed }
        #expect(ok.state == .notInstalled)
        ok.install()
        #expect(ok.isInstalling)
        await settle(ok) { !ok.isInstalling }
        #expect(ok.state.isReady && ok.failure == nil && ok.output.contains("Collecting foo"))
        ok.chatBusy = { true }
        #expect(ok.lockedReason != nil)
        ok.remove()
        #expect(ok.state.isReady, "во время ответа чата удалять нельзя")
        ok.chatBusy = { false }
        ok.remove()
        #expect(ok.state == .notInstalled && OfficeEnv.manifest(b.base) == nil && b.attempts.isEmpty)
    }

    @MainActor @Test func storeShowsTheFailureAndKeepsNoEnvironment() async throws {
        let b = try box()
        try b.set("pipfail")
        let s = store(b, .use(.init(path: b.python, version: .init(3, 14, 4))))
        s.refresh()
        await settle(s) { s.probed }
        s.install()
        await settle(s) { !s.isInstalling }
        #expect(s.state == .notInstalled && s.failure?.contains("pip boom") == true && b.attempts.isEmpty)
    }

    // MARK: Access for the chat

    @Test func accessIsOnlyTheReaderAndOnlyForASafeFolder() throws {
        let top = FileManager.default.temporaryDirectory.appendingPathComponent("tt-oacc-" + UUID().uuidString).resolvingSymlinksInPath()
        let docs = top.appendingPathComponent("docs"), office = top.appendingPathComponent("office")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let ready = OfficeEnv.State.ready(python: office.path + "/env-1/bin/python", packages: 19)
        let a = OfficeAccess.make(state: ready, folder: docs.path, reader: "/app/office_reader.py", protected: [office.path])
        #expect(a.tools == ["mcp__tracktasks_office__read_document"] && a.blocked == nil)
        let json = try #require(a.mcpConfig)
        let cfg = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: [String: Any]]])
        #expect((cfg["mcpServers"]?["tracktasks_office"]?["args"] as? [String])?.suffix(2) == ["--root", docs.path])
        #expect(a.prompt.contains(office.path + "/env-1/bin/python") && a.prompt.contains("pip install запрещён") && a.prompt.contains("только через Bash"))
        // the chat's pre-approved set: reading plus the reader; no Bash, no python, no pip, no path of the environment
        let allowed = ChatProfile.files.allowedTools + a.tools
        #expect(allowed == ["Read", "Glob", "Grep", "mcp__tracktasks_office__read_document"])
        #expect(!allowed.contains { $0.hasPrefix("Bash") || $0.localizedCaseInsensitiveContains("python") || $0.contains("pip") || $0.contains(office.path) })
        #expect(!ChatProfile.files.offersAlways && ChatProfile.files.restricted)
        for folder in [top.path, top.deletingLastPathComponent().path, office.path] {
            let b = OfficeAccess.make(state: ready, folder: folder, reader: "/app/office_reader.py", protected: [office.path])
            #expect(b.mcpConfig == nil && b.tools.isEmpty && b.blocked?.contains("Выбери папку поуже") == true && b.prompt.contains("прочитать нельзя"), "\(folder)")
        }
        for (state, text) in [(OfficeEnv.State.noPython, "нет Python 3"), (.unsuitablePython(found: "3.9.6 (/x)"), "нужен 3.12–3.14"),
                              (.notInstalled, "не установлена"), (.installing, "ещё устанавливается"), (.broken("сломана"), "сломана")] {
            let n = OfficeAccess.make(state: state, folder: docs.path, reader: "/r.py", protected: [])
            #expect(n.mcpConfig == nil && n.tools.isEmpty && n.prompt.contains(text) && n.prompt.contains("«Установить среду»") && n.prompt.contains("PDF"), "\(state)")
            #expect(!n.prompt.contains("mcp__"))
        }
    }

    @Test func storeBuildsAccessFromTheInstalledEnvironment() async throws {
        let b = try box()
        let m = try await install(b).get()
        let (a, none) = await MainActor.run {
            let s = store(b, .none)
            let docs = b.top.appendingPathComponent("docs").path
            return (s.access(for: docs), store(b, .none).access(for: b.top.path))
        }
        #expect(a.tools == [OfficeEnv.allowedTool] && a.mcpConfig?.contains(b.base.path + "/" + m.env + "/bin/python") == true)
        // a folder that contains the environment gets no reader
        #expect(none.tools.isEmpty && none.blocked != nil)
    }
}

extension FilesChatTests {
    @Test func readerIsAttachedToTheFilesChatRun() async throws {
        let e = try env(), s = e.make(.files)
        let ready = OfficeEnv.State.ready(python: "/s/env-1/bin/python", packages: 19)
        let folder = e.folder.path
        s.officeAccess = { OfficeAccess.make(state: ready, folder: folder, reader: "/r/office_reader.py", protected: []) }
        s.submit("что в папке")
        try await wait("ответ") { !s.isBusy }
        // folder with the environment: no reader, the reason once in the chat
        s.officeAccess = { OfficeAccess.make(state: ready, folder: folder, reader: "/r/office_reader.py", protected: [folder]) }
        s.submit("ещё")
        try await wait("второй") { !s.isBusy }
        s.submit("и ещё")
        try await wait("третий") { !s.isBusy }
        s.officeAccess = nil
        s.submit("без среды")
        try await wait("четвёртый") { !s.isBusy }
        let args = e.lines("args")
        #expect(args.count == 4)
        #expect(args[0].contains("--allowedTools Read,Glob,Grep,mcp__tracktasks_office__read_document "))
        #expect(args[0].contains(#""command":"/s/env-1/bin/python""#) && args[0].contains(#""--root","\#(folder)""#) && args[0].contains("Документы Word, Excel, PowerPoint и PDF"))
        #expect(args[0].components(separatedBy: "--mcp-config").count == 2 && args[0].contains("--restricted") && !args[0].contains(#""mcpServers":{}"#))
        for a in args.dropFirst() {
            #expect(a.contains("--allowedTools Read,Glob,Grep ") && a.contains(#"--mcp-config {"mcpServers":{}}"#) && !a.contains("mcp__tracktasks_office"))
        }
        #expect(args[1].contains("прочитать нельзя") && !args[3].contains("прочитать нельзя"))
        #expect(texts(s, .info).filter { $0.contains("Выбери папку поуже") }.count == 1)
        #expect(args.allSatisfy { $0.contains(#"--settings {"permissions":{"ask":["Bash"]}}"#) && !$0.contains("--dangerously") })
    }
}
