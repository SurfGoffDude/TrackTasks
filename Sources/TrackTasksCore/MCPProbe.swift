import Foundation

/// Check of an MCP server before a run: `initialize` and `tools/list` within a time limit. claude itself doesn't show
/// a server that failed to start or refused the version — the run just goes on without its tools.
public enum MCPProbe {
    public struct Tool: Codable, Hashable, Sendable {
        public var name: String
        /// `annotations.readOnlyHint` of the server.
        public var readOnly: Bool
        public init(name: String, readOnly: Bool) { self.name = name; self.readOnly = readOnly }
    }

    public enum Failure: Error, Equatable, Sendable {
        case notStarted(String)
        case exited(Int32, String)
        case timeout(TimeInterval)
        case version(String)
        /// 401/403: OAuth of claude.ai and Claude Code needs a terminal; only a token in a header works here.
        case auth
        case http(Int)
        case invalid(String)

        public var reason: String {
            switch self {
            case .notStarted(let why): return "не запустился (\(why))"
            case .exited(let code, let err): return "завершился с кодом \(code)" + (err.isEmpty ? "" : ": \(err)")
            case .timeout(let t): return "не ответил за \(Int(t.rounded())) с"
            case .version(let v): return "отказал по версии протокола (\(v))"
            case .auth: return "нужна авторизация: вход через браузер (OAuth) здесь не работает, укажи токен в заголовке"
            case .http(let code): return "ответил HTTP \(code)"
            case .invalid(let why): return "ответил не по протоколу MCP (\(why))"
            }
        }
    }

    public enum Outcome: Equatable, Sendable {
        case ok([Tool])
        case failed(Failure)
    }

    public static let version = "2025-06-18"
    static let supported: Set<String> = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    static func message(_ id: Int?, _ method: String, _ params: [String: Any] = [:]) -> Data {
        var o: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        if let id { o["id"] = id }
        return (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
    }

    static var initialize: Data {
        message(1, "initialize", ["protocolVersion": version, "capabilities": [:] as [String: Any],
                                  "clientInfo": ["name": "TrackTasks", "version": "1"]])
    }
    static var initialized: Data { message(nil, "notifications/initialized") }
    static var toolsList: Data { message(2, "tools/list") }

    /// The answer to `initialize`: nil — fine.
    static func initFailure(_ o: [String: Any]) -> Failure? {
        if let e = o["error"] as? [String: Any] {
            let m = e["message"] as? String ?? "ошибка"
            return m.localizedCaseInsensitiveContains("version") ? .version(m) : .invalid(m)
        }
        guard let r = o["result"] as? [String: Any] else { return .invalid("нет result") }
        let v = r["protocolVersion"] as? String ?? ""
        return supported.contains(v) ? nil : .version(v.isEmpty ? "не указана" : v)
    }

    static func tools(_ o: [String: Any]) -> Outcome {
        if let e = o["error"] as? [String: Any] { return .failed(.invalid(e["message"] as? String ?? "ошибка tools/list")) }
        guard let list = (o["result"] as? [String: Any])?["tools"] as? [[String: Any]] else { return .failed(.invalid("нет списка инструментов")) }
        return .ok(list.compactMap { t in
            (t["name"] as? String).map { Tool(name: $0, readOnly: (t["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true) }
        })
    }

    // MARK: stdio

    /// Output lines of the server, waited for with a deadline.
    private final class Lines: @unchecked Sendable {
        private let c = NSCondition()
        private var buffer = Data()
        private var lines: [[String: Any]] = []
        private var done = false
        private(set) var stderr = ""

        func append(_ d: Data) {
            c.lock(); defer { c.unlock() }
            buffer.append(d)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                if let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { lines.append(o) }
            }
            c.broadcast()
        }

        func error(_ d: Data) {
            c.lock(); defer { c.unlock() }
            if stderr.count < 2000 { stderr += String(decoding: d, as: UTF8.self) }
        }

        func close() { c.lock(); done = true; c.broadcast(); c.unlock() }

        /// nil: no answer by the deadline or the output ended.
        func response(_ id: Int, until deadline: Date) -> [String: Any]? {
            c.lock(); defer { c.unlock() }
            while true {
                if let i = lines.firstIndex(where: { ($0["id"] as? Int) == id }) { return lines.remove(at: i) }
                if done || !c.wait(until: deadline) { return lines.first { ($0["id"] as? Int) == id } }
            }
        }
    }

    /// Blocking, no longer than `limit`. The server is stopped afterwards whatever it did.
    public static func stdio(command: String, args: [String], env: [String: String], cwd: String, limit: TimeInterval) -> Outcome {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = [command] + args
        var e = ProcessInfo.processInfo.environment
        e["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", e["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
        for (k, v) in env { e[k] = v }
        p.environment = e
        p.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = inp
        let lines = Lines()
        out.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; lines.close() } else { lines.append(d) }
        }
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { lines.error(d) }
        }
        let deadline = Date().addingTimeInterval(limit)
        do { try p.run() } catch { return .failed(.notStarted(error.localizedDescription)) }
        defer {
            try? inp.fileHandleForWriting.close()
            if p.isRunning { ProcessTree.killTree(p.processIdentifier); p.terminate() }
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
        }
        func send(_ d: Data) { try? inp.fileHandleForWriting.write(contentsOf: d + Data([0x0A])) }
        func silent() -> Outcome {
            // The output ended before the deadline: the server is exiting (or closed it and hangs).
            while p.isRunning, Date() < deadline { usleep(10_000) }
            if p.isRunning { return .failed(.timeout(limit)) }
            let tail = lines.stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300)
            if p.terminationStatus == 127 { return .failed(.notStarted(tail.isEmpty ? "нет команды \(command)" : String(tail))) }
            return .failed(.exited(p.terminationStatus, String(tail)))
        }
        send(initialize)
        guard let r1 = lines.response(1, until: deadline) else { return silent() }
        if let f = initFailure(r1) { return .failed(f) }
        send(initialized)
        send(toolsList)
        guard let r2 = lines.response(2, until: deadline) else { return silent() }
        return tools(r2)
    }

    // MARK: http

    private final class Box: @unchecked Sendable {
        var data: Data?
        var response: HTTPURLResponse?
        var error: Error?
    }

    /// Blocking, no longer than `limit`.
    public static func http(url: String, headers: [String: String], limit: TimeInterval) -> Outcome {
        guard let u = URL(string: url), u.scheme == "https" || u.scheme == "http" else { return .failed(.notStarted("неверный адрес")) }
        if u.scheme == "http", !headers.isEmpty, !["localhost", "127.0.0.1", "::1"].contains(u.host ?? "") {
            return .failed(.notStarted("заголовки ушли бы открытым текстом — нужен адрес https://"))
        }
        let deadline = Date().addingTimeInterval(limit)
        var session: String?
        func post(_ body: Data) -> Result<(HTTPURLResponse, Data), Failure> {
            var r = URLRequest(url: u, timeoutInterval: max(0.1, deadline.timeIntervalSinceNow))
            r.httpMethod = "POST"
            r.httpBody = body
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
            if let session { r.setValue(session, forHTTPHeaderField: "Mcp-Session-Id"); r.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
            let box = Box(), done = DispatchSemaphore(value: 0)
            let task = URLSession.shared.dataTask(with: r) { d, resp, e in
                box.data = d; box.response = resp as? HTTPURLResponse; box.error = e
                done.signal()
            }
            task.resume()
            if done.wait(timeout: .now() + max(0.1, deadline.timeIntervalSinceNow)) == .timedOut { task.cancel(); return .failure(.timeout(limit)) }
            if let e = box.error as? URLError, e.code == .timedOut { return .failure(.timeout(limit)) }
            if let e = box.error { return .failure(.notStarted(e.localizedDescription)) }
            guard let resp = box.response else { return .failure(.invalid("нет ответа")) }
            if resp.statusCode == 401 || resp.statusCode == 403 { return .failure(.auth) }
            guard (200..<300).contains(resp.statusCode) else { return .failure(.http(resp.statusCode)) }
            return .success((resp, box.data ?? Data()))
        }
        func answer(_ d: Data, _ id: Int) -> [String: Any]? {
            if let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { return o }
            // text/event-stream: the answer is in a `data:` line.
            return String(decoding: d, as: UTF8.self).split(whereSeparator: \.isNewline)
                .filter { $0.hasPrefix("data:") }
                .compactMap { try? JSONSerialization.jsonObject(with: Data($0.dropFirst(5).utf8)) as? [String: Any] }
                .first { ($0["id"] as? Int) == id }
        }
        switch post(initialize) {
        case .failure(let f): return .failed(f)
        case .success(let (resp, d)):
            guard let o = answer(d, 1) else { return .failed(.invalid("нет ответа на initialize")) }
            if let f = initFailure(o) { return .failed(f) }
            session = resp.value(forHTTPHeaderField: "Mcp-Session-Id")
        }
        _ = post(initialized)
        switch post(toolsList) {
        case .failure(let f): return .failed(f)
        case .success(let (_, d)):
            guard let o = answer(d, 2) else { return .failed(.invalid("нет ответа на tools/list")) }
            return tools(o)
        }
    }
}
