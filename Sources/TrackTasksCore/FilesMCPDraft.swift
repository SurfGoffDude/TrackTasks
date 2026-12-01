import Foundation

extension FilesMCP {
    /// The form of one connection in the settings. Secret fields never hold the stored value: after saving they are empty,
    /// `saved` says a value is in the Keychain, a new value replaces it.
    public struct Draft: Equatable, Identifiable, Sendable {
        public struct Field: Equatable, Identifiable, Sendable {
            public var id = UUID()
            public var key: String
            public var value: String
            public var secret: Bool
            /// Keychain account of the saved secret; an empty `value` keeps it.
            public var stored: String?
            public var saved: Bool { stored != nil }
            public init(key: String = "", value: String = "", secret: Bool = true, stored: String? = nil) {
                self.key = key; self.value = value; self.secret = secret; self.stored = stored
            }
        }

        public var id: UUID
        public var name: String
        public var isHTTP: Bool
        /// Command and its arguments in one line, as in a terminal.
        public var command: String
        public var url: String
        /// `env` of a program, `headers` of an address.
        public var fields: [Field]
        public var enabled: Bool
        /// Empty: every folder.
        public var folders: [String]
        public var trusted: Bool

        public init(id: UUID = UUID(), name: String = "", isHTTP: Bool = false, command: String = "", url: String = "",
                    fields: [Field] = [], enabled: Bool = true, folders: [String] = [], trusted: Bool = false) {
            self.id = id; self.name = name; self.isHTTP = isHTTP; self.command = command; self.url = url
            self.fields = fields; self.enabled = enabled; self.folders = folders; self.trusted = trusted
        }

        public init(_ s: Server) {
            let values: [String: Value]
            switch s.kind {
            case .stdio(let c, let a):
                self.init(id: s.id, name: s.name, command: Draft.line([c] + a))
                values = s.env
            case .http(let u):
                self.init(id: s.id, name: s.name, isHTTP: true, url: u)
                values = s.headers
            }
            fields = values.sorted { $0.key < $1.key }.map { k, v in
                switch v {
                case .text(let t): Field(key: k, value: t, secret: false)
                case .secret(let a): Field(key: k, secret: true, stored: a)
                }
            }
            enabled = s.enabled
            trusted = s.trusted
            if case .only(let f) = s.folders { folders = f }
        }

        /// Keychain account of a secret field.
        public func account(_ key: String) -> String { "\(id.uuidString)/\(isHTTP ? "header" : "env")/\(key)" }

        /// The record to keep. New secret values go to `secrets`; nothing secret is in the result.
        /// `replaced`: some secret got a new value (the old check of the server no longer says anything).
        public func server(among others: [Server] = [], secrets: SecretStore) throws -> (server: Server, replaced: Bool) {
            let name = name.trimmingCharacters(in: .whitespaces)
            if let why = FilesMCP.nameProblem(name, among: others, id: id) { throw Note(text: why) }
            let kind: Kind
            if isHTTP {
                let u = url.trimmingCharacters(in: .whitespaces)
                guard let parsed = URL(string: u), ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""), parsed.host != nil else {
                    throw Note(text: "Адрес должен начинаться с https://")
                }
                kind = .http(url: u)
            } else {
                let words = Draft.words(command)
                guard let c = words.first else { throw Note(text: "Укажи команду программы") }
                kind = .stdio(command: c, args: Array(words.dropFirst()))
            }
            var values: [String: Value] = [:], replaced = false
            for f in fields {
                let k = f.key.trimmingCharacters(in: .whitespaces)
                if k.isEmpty, f.value.isEmpty { continue }
                if k.isEmpty { throw Note(text: "У значения нет названия") }
                if values[k] != nil { throw Note(text: "«\(k)» указан дважды") }
                if !f.secret { values[k] = .text(f.value); continue }
                if f.value.isEmpty {
                    guard let stored = f.stored else { throw Note(text: "Для «\(k)» нужно значение") }
                    values[k] = .secret(stored)
                } else {
                    guard secrets.store(f.value, account: account(k)) else { throw Note(text: "Не удалось сохранить «\(k)» в связке ключей") }
                    replaced = true
                    values[k] = .secret(account(k))
                }
            }
            let s = Server(id: id, name: name, kind: kind, env: isHTTP ? [:] : values, headers: isHTTP ? values : [:],
                           enabled: enabled, folders: folders.isEmpty ? .all : .only(folders), trusted: trusted)
            return (s, replaced)
        }

        /// Words of a command line: spaces split, quotes and `\` keep them together.
        public static func words(_ line: String) -> [String] {
            var out: [String] = [], cur = "", quote: Character?, escaped = false, started = false
            for ch in line {
                if escaped { cur.append(ch); escaped = false; continue }
                if ch == "\\", quote != "'" { escaped = true; started = true; continue }
                if let q = quote {
                    if ch == q { quote = nil } else { cur.append(ch) }
                    continue
                }
                if ch == "\"" || ch == "'" { quote = ch; started = true; continue }
                if ch.isWhitespace {
                    if started { out.append(cur); cur = ""; started = false }
                    continue
                }
                cur.append(ch); started = true
            }
            if started { out.append(cur) }
            return out
        }

        /// The opposite of `words`.
        public static func line(_ words: [String]) -> String {
            words.map { w in
                w.isEmpty || w.contains(where: { $0.isWhitespace || "\"'\\".contains($0) })
                    ? "'" + w.replacingOccurrences(of: "'", with: #"'\''"#) + "'" : w
            }.joined(separator: " ")
        }
    }

    /// Secret accounts of `old` that `new` no longer uses: to be removed from the Keychain.
    public static func dropped(_ old: Server, _ new: Server?) -> [String] {
        func accounts(_ s: Server?) -> Set<String> {
            Set(((s?.env.values).map(Array.init) ?? []) + ((s?.headers.values).map(Array.init) ?? []))
                .reduce(into: Set<String>()) { if case .secret(let a) = $1 { $0.insert(a) } }
        }
        return accounts(old).subtracting(accounts(new)).sorted()
    }

    // MARK: State

    /// What the list of connections shows about one of them.
    public enum State: Equatable, Sendable {
        case off
        /// Not checked since the record changed or the app started.
        case unchecked
        case ok(tools: Int)
        case failed(String)

        public var text: String {
            switch self {
            case .off: "выключено"
            case .unchecked: "ещё не проверялось"
            case .ok(let n): "работает, инструментов: \(n)"
            case .failed(let why): "не отвечает: \(why)"
            }
        }
    }

    /// `checked` and `failed` by fingerprint, as the store keeps them after checks.
    public static func state(_ s: Server, checked: [String: [MCPProbe.Tool]], failed: [String: String]) -> State {
        guard s.enabled else { return .off }
        if let why = nameProblem(s.name) { return .failed(why) }
        if let why = failed[s.fingerprint] { return .failed(why) }
        if let tools = checked[s.fingerprint] { return .ok(tools: tools.count) }
        return .unchecked
    }

    // MARK: A call

    /// A permission request of a tool of the list, in plain words.
    public struct Call: Equatable, Sendable {
        public var server: String
        public var tool: String
        /// What goes to the server: «ключ: значение» lines, or the raw text when it isn't whole JSON.
        public var sent: [String]
        public init(server: String, tool: String, sent: [String]) { self.server = server; self.tool = tool; self.sent = sent }
    }

    /// `title`: the line of the card, `<tool> <json of the input>`.
    public static func call(_ tool: String, title: String, in list: List) -> Call? {
        guard let (s, bare) = list.server(of: tool) else { return nil }
        let raw = title.hasPrefix(tool) ? String(title.dropFirst(tool.count)).trimmingCharacters(in: .whitespaces) : title
        var sent: [String]
        if let o = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] {
            sent = o.keys.sorted().map { k in
                let v = o[k]!
                let text = (v as? String) ?? ((try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .sortedKeys]))
                    .map { String(decoding: $0, as: UTF8.self) } ?? "\(v)")
                return "\(k): \(text)"
            }
        } else {
            sent = raw.isEmpty ? [] : [raw]
        }
        return Call(server: s.name, tool: bare, sent: sent)
    }
}
