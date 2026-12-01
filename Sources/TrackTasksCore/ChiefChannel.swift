import Foundation

/// One function of the app that «Главный» may call.
public struct ChiefTool: Sendable {
    public let name: String
    public let description: String
    /// JSON Schema of the arguments.
    public let schema: String
    /// Arguments as a JSON object → text for the model; a thrown error goes to the model as a failed call.
    public let run: @Sendable (Data) async throws -> String

    public init(name: String, description: String, schema: String = #"{"type":"object","properties":{},"additionalProperties":false}"#,
                run: @escaping @Sendable (Data) async throws -> String) {
        self.name = name; self.description = description; self.schema = schema; self.run = run
    }

    public static let ping = ChiefTool(name: "ping", description: "Проверка связи с приложением: отвечает pong.") { _ in "pong" }
}

/// MCP server inside the app, spoken over stdin/stdout of the `claude` the app itself started (`mcp_message` control
/// requests, see docs/decisions/glavnyj-kanal.md). No socket, port or secret: only that process can call it.
public struct ChiefChannel: Sendable {
    public static let server = "tracktasks"
    /// Checked on the live CLI. An unknown version is refused, not guessed.
    public static let versions = ["2025-11-25"]
    /// `--mcp-config` value.
    public static let config = #"{"mcpServers":{"\#(server)":{"type":"sdk","name":"\#(server)"}}}"#

    public let tools: [ChiefTool]
    /// A call that takes longer is answered with an error, so that a stuck handler doesn't hold the run.
    public let timeout: Duration

    public init(tools: [ChiefTool] = [.ping], timeout: Duration = .seconds(120)) {
        self.tools = tools
        self.timeout = timeout
    }

    /// `--allowedTools`.
    public var allowedTools: [String] { tools.map { "mcp__\(Self.server)__\($0.name)" } }

    public struct Reply: Sendable {
        /// JSON-RPC response; nil for a notification.
        public var response: Data?
        /// `initialize` agreed on the version.
        public var ready = false
        /// The version `initialize` asked for and didn't get.
        public var refused: String?

        public init(response: Data? = nil, ready: Bool = false, refused: String? = nil) {
            self.response = response; self.ready = ready; self.refused = refused
        }
    }


    /// `ready`: the version was agreed on earlier in this run.
    public func handle(_ message: Data, ready: Bool) async -> Reply {
        guard let any = try? JSONSerialization.jsonObject(with: message, options: [.fragmentsAllowed]) else {
            return Reply(response: Self.failure(-32700, "parse error", id: NSNull()))
        }
        guard let m = any as? [String: Any], m["jsonrpc"] as? String == "2.0", let method = m["method"] as? String,
              m["id"] == nil || m["id"] is String || m["id"] is NSNumber else {
            return Reply(response: Self.failure(-32600, "invalid request", id: NSNull()))
        }
        guard let id = m["id"] else { return Reply() }
        let params = m["params"] as? [String: Any] ?? [:]
        func ok(_ result: [String: Any]) -> Data? { Self.encode(["jsonrpc": "2.0", "id": id, "result": result]) }

        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            guard Self.versions.contains(asked) else {
                return Reply(response: Self.failure(-32602, "Unsupported protocol version", id: id,
                                                    data: ["supported": Self.versions, "requested": asked]),
                             refused: asked)
            }
            return Reply(response: ok(["protocolVersion": asked, "capabilities": ["tools": [String: Any]()],
                                       "serverInfo": ["name": Self.server, "version": "1"]]), ready: true)
        case "ping":
            return Reply(response: ok([:]))
        case "tools/list", "tools/call":
            guard ready else { return Reply(response: Self.failure(-32600, "not initialized", id: id)) }
            if method == "tools/list" {
                return Reply(response: ok(["tools": tools.map {
                    ["name": $0.name, "description": $0.description,
                     "inputSchema": (try? JSONSerialization.jsonObject(with: Data($0.schema.utf8))) ?? ["type": "object"]] as [String: Any]
                }]))
            }
            let name = params["name"] as? String ?? ""
            guard let tool = tools.first(where: { $0.name == name }) else {
                return Reply(response: Self.failure(-32602, "unknown tool: \(name)", id: id))
            }
            let raw = params["arguments"] ?? [String: Any]()
            guard raw is [String: Any], let args = Self.encode(raw) else {
                return Reply(response: Self.failure(-32602, "arguments must be an object", id: id))
            }
            do {
                return Reply(response: ok(Self.content(try await tool.run(args), failed: false)))
            } catch {
                return Reply(response: ok(Self.content(error.localizedDescription, failed: true)))
            }
        default:
            return Reply(response: Self.failure(-32601, "method not found: \(method)", id: id))
        }
    }

    /// Answer to a call that ran out of time.
    public func timedOut(_ message: Data) -> Data? {
        guard let m = try? JSONSerialization.jsonObject(with: message) as? [String: Any], let id = m["id"] else { return nil }
        return Self.encode(["jsonrpc": "2.0", "id": id, "result": Self.content(
            "Инструмент не ответил за \(timeout.components.seconds) с. Действие могло выполниться: проверь, прежде чем повторять.", failed: true)])
    }

    private static func content(_ text: String, failed: Bool) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": failed]
    }

    private static func failure(_ code: Int, _ message: String, id: Any, data: [String: Any]? = nil) -> Data? {
        var e: [String: Any] = ["code": code, "message": message]
        if let data { e["data"] = data }
        return encode(["jsonrpc": "2.0", "id": id, "error": e])
    }

    private static func encode(_ o: Any) -> Data? { try? JSONSerialization.data(withJSONObject: o) }
}
