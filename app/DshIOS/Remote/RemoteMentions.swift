import Foundation

/// Something a message points an agent at with `@`: another session, a project, an agent, a
/// computer, or a file, on this computer or another of the account's. In the draft it is
/// `@<label>`; what is sent names it exactly and says how the agent reaches it, with the `orches`
/// command Agents Anywhere puts on computers. The form is Agents Anywhere's own (`aa-refs`), so its
/// apps show these messages as this one does. Plain Foundation: `scripts/test-swift-units.sh` tests it.
struct RemoteMention: Hashable, Identifiable {
    enum Target: Hashable {
        case session(id: String, agent: String, agentName: String, cwd: String?)
        case project(cwd: String)
        case agent(id: String, name: String)
        case device(platform: String?, online: Bool?)
        case file(path: String, folder: Bool)
    }

    var target: Target
    var label: String
    var deviceId: String
    var deviceName: String
    /// Its computer is end-to-end encrypted: other computers' agents cannot reach it.
    var encrypted = false

    var id: String {
        switch target {
        case .session(let id, _, _, _): "session:\(deviceId):\(id)"
        case .project(let cwd): "project:\(deviceId):\(cwd)"
        case .agent(let id, _): "agent:\(deviceId):\(id)"
        case .device: "device:\(deviceId)"
        case .file(let path, _): "file:\(deviceId):\(path)"
        }
    }

    var token: String { "@" + label }
}

enum RemoteMentions {
    // MARK: In the draft

    /// What is being typed after an `@` at the end of the draft; nil when that is not what is
    /// going on: an email address, or words after it.
    static func query(in draft: String) -> String? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        let query = draft[draft.index(after: at)...]
        guard query.count <= 80, !query.contains(where: \.isWhitespace) else { return nil }
        if at > draft.startIndex, let before = draft[draft.index(before: at)].asciiValue,
           (48...57).contains(before) || (65...90).contains(before) || (97...122).contains(before) || "._%+-".utf8.contains(before) { return nil }
        return String(query)
    }

    /// The draft with the query replaced by what was picked.
    static func fill(_ draft: String, with mention: RemoteMention) -> String {
        guard let at = draft.lastIndex(of: "@") else { return draft + mention.token + " " }
        return draft[..<at] + mention.token + " "
    }

    /// The ones the draft still names: deleting the words takes the reference away.
    static func present(_ mentions: [RemoteMention], in draft: String) -> [RemoteMention] {
        let found = Set(pieces(draft, mentions).compactMap { if case .mention(let mention) = $0 { mention.id } else { nil } })
        return mentions.filter { found.contains($0.id) }
    }

    private enum Piece { case text(String), mention(RemoteMention) }

    private static func pieces(_ text: String, _ mentions: [RemoteMention]) -> [Piece] {
        // The longest first: `@App` must not take the start of `@App 设置`.
        let mentions = mentions.sorted { $0.label.count > $1.label.count }
        var pieces: [Piece] = [], rest = text[...], plain = ""
        while let first = rest.first {
            if first == "@", let mention = mentions.first(where: { rest.hasPrefix($0.token) }) {
                if !plain.isEmpty { pieces.append(.text(plain)); plain = "" }
                pieces.append(.mention(mention))
                rest = rest.dropFirst(mention.token.count)
            } else {
                plain.append(first)
                rest = rest.dropFirst()
            }
        }
        if !plain.isEmpty { pieces.append(.text(plain)) }
        return pieces
    }

    // MARK: What is sent

    /// The text an agent is sent: each mention an anchor, and after the words what each one is.
    /// `here` is the computer the agent runs on; what is on it can be read without `orches`.
    static func compile(_ text: String, _ mentions: [RemoteMention], here: String, chinese: Bool) -> String {
        var order: [RemoteMention] = [], body = ""
        for piece in pieces(text, mentions) {
            switch piece {
            case .text(let words): body += words
            case .mention(let mention):
                if !order.contains(where: { $0.id == mention.id }) { order.append(mention) }
                let number = (order.firstIndex { $0.id == mention.id } ?? 0) + 1
                let label = mention.label.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "]", with: "\\]")
                body += "@[\(label)](#r\(number))"
            }
        }
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !order.isEmpty else { return body }
        let note = chinese
            ? "引用资源：通过 orches CLI 访问或协同（先运行 orches status 检查环境；多行发送请用管道/heredoc 传入 -，重试时复用输出的 client_msg_id 防重）"
            : "Referenced resources: use orches CLI to inspect or coordinate (run orches status first; pipe multi-line text via stdin '-', and reuse the printed client_msg_id on retries)"
        let lines = order.enumerated().map { line($1, number: $0 + 1, here: here, chinese: chinese) }
        return "\(body)\n\n<aa-refs>\n<!-- \(note) -->\n\(lines.joined(separator: "\n"))\n</aa-refs>"
    }

    private static func line(_ mention: RemoteMention, number: Int, here: String, chinese: Bool) -> String {
        var fields = [("id", "r\(number)"), ("kind", kind(mention)), ("label", mention.label), ("device", mention.deviceId), ("device_name", mention.deviceName)]
        if mention.encrypted { fields.append(("encrypted", "true")) }
        switch mention.target {
        case .session(let id, let agent, let name, let cwd):
            fields += [("session", id), ("agent", agent), ("agent_name", name)]
            if let cwd, !cwd.isEmpty { fields.append(("cwd", cwd)) }
        case .project(let cwd): fields.append(("cwd", cwd))
        case .agent(let id, let name): fields += [("agent", id), ("agent_name", name)]
        case .device(let platform, let online):
            if let platform, !platform.isEmpty { fields.append(("platform", platform)) }
            if let online { fields.append(("presence", online ? "online" : "offline")) }
        case .file(let path, let folder):
            fields.append(("path", path))
            if folder { fields.append(("is_dir", "true")) }
        }
        let written = fields.map { "\($0.0)=\"\(attribute($0.1))\"" }.joined(separator: " ")
        return "<ref \(written)>\(escaped(guidance(mention, here: here, chinese: chinese)))</ref>"
    }

    private static func kind(_ mention: RemoteMention) -> String {
        switch mention.target {
        case .session: "session"
        case .project: "project"
        case .agent: "agent"
        case .device: "device"
        case .file: "file"
        }
    }

    /// How the agent gets at it.
    private static func guidance(_ mention: RemoteMention, here: String, chinese: Bool) -> String {
        let same = mention.deviceId == here
        if mention.encrypted, !same {
            return chinese ? "端到端加密设备（云端 orches MCP 不可访问；仅在本机同设备或本机显式开启回环 MCP 时可用）"
                : "End-to-end encrypted device (excluded from cloud orches MCP; only accessible locally on that device)"
        }
        let device = argument(mention.deviceId)
        switch mention.target {
        case .session(let id, _, _, _):
            let id = argument(id)
            return "orches sessions read \(device) \(id) --max-turns 6 | orches sessions send \(device) \(id) - --delivery auto --wait"
        case .project(let cwd):
            let cwd = quoted(cwd)
            if same { return (chinese ? "当前设备可直接访问本地目录，或 " : "Local on this device, or ") + "orches files ls \(device) \(cwd) | orches exec \(device) -C \(cwd) -- <cmd>" }
            return "orches files ls \(device) \(cwd) | orches files search \(device) \(cwd) \"<query>\" | orches exec \(device) -C \(cwd) -- <cmd>"
        case .agent(let id, _):
            return "orches sessions create \(device) \(argument(id)) -C \"<cwd>\" -p \"<prompt>\" --wait (or --prompt-file <file>)"
        case .device:
            return "orches projects \(device) | orches agents \(device) | orches sessions --device \(device) | orches exec \(device) -- <cmd>"
        case .file(let path, let folder):
            let command = "orches files \(folder ? "ls" : "read") \(device) \(quoted(path))"
            return same ? (chinese ? "当前设备可直接读取本地路径，或 " : "Local on this device, or ") + command : command
        }
    }

    private static func argument(_ value: String) -> String {
        value.wholeMatch(of: /[A-Za-z0-9._:\/@\-]+/) != nil ? value : quoted(value)
    }

    private static func quoted(_ value: String) -> String {
        "\"" + ["\\", "\"", "$", "`"].reduce(value) { $0.replacingOccurrences(of: $1, with: "\\" + $1) } + "\""
    }

    private static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func attribute(_ value: String) -> String {
        escaped(value).replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "\r", with: "&#13;").replacingOccurrences(of: "\n", with: "&#10;")
    }

    private static func plain(_ value: String) -> String {
        [("&quot;", "\""), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&#10;", "\n"), ("&#13;", "\r"), ("&amp;", "&")]
            .reduce(value) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    // MARK: What is read back

    /// A sent message as it was written: the words with `@<label>` in them, and what each one is.
    /// nil for a message without mentions, or one whose block is not as it should be.
    static func read(_ raw: String) -> (text: String, mentions: [RemoteMention])? {
        let close = "</aa-refs>", open = "\n<aa-refs>\n"
        guard raw.contains(close) else { return nil }
        let raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasSuffix(close), let start = raw.range(of: open, options: .backwards) else { return nil }
        var refs: [String: RemoteMention] = [:], order: [RemoteMention] = []
        for line in raw[start.upperBound...].dropLast(close.count).split(separator: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("<!--") { continue }
            guard let parts = line.wholeMatch(of: /<ref\s+([^>]+?)(?:\s*\/>|>.*<\/ref>)/) else { return nil }
            var fields: [String: String] = [:]
            for field in parts.1.matches(of: /([a-zA-Z_][a-zA-Z0-9_\-]*)="([^"]*)"/) { fields[String(field.1)] = plain(String(field.2)) }
            guard let id = fields["id"], refs[id] == nil, let mention = mention(fields) else { return nil }
            refs[id] = mention
            order.append(mention)
        }
        guard !order.isEmpty else { return nil }
        let body = raw[..<start.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        var fence: String?, matched = false
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            // The same characters inside a code block are code.
            let mark = line.drop { $0 == " " }.prefix { $0 == "`" || $0 == "~" }
            if mark.count >= 3 {
                if fence == nil { fence = String(mark) } else if let open = fence, mark.hasPrefix(open) { fence = nil }
                return String(line)
            }
            guard fence == nil else { return String(line) }
            return String(line).replacing(/@\[((?:\\[\]\\]|[^\]\\])*)\]\(#(r[0-9]+)\)/) { match in
                guard let mention = refs[String(match.2)] else { return String(match.0) }
                matched = true
                return mention.token
            }
        }
        return matched ? (lines.joined(separator: "\n"), order) : nil
    }

    /// A session's title. Until its agent gives it one, that is the first message as it was sent,
    /// on one line and cut off anywhere: its mentions read as they were typed, the block is left out.
    static func title(_ raw: String) -> String {
        guard raw.contains("@[") else { return raw }
        func name(_ label: Substring) -> String { "@" + String(label).replacing(/\\([\]\\])/) { String($0.1) } }
        var title = raw.replacing(/@\[((?:\\[\]\\]|[^\]\\])*)\]\(#r[0-9]+\)/) { name($0.1) }
        if let block = title.range(of: "<aa-refs") { title = String(title[..<block.lowerBound]) }
        // What the cut left of the block's opening, or of the last mention.
        title = title.replacing(/\s<(?:a(?:a(?:-(?:r(?:ef?)?)?)?)?)?(?:…|\.{3})?$/, with: "")
        title = title.replacing(/@\[((?:\\[\]\\]|[^\]\\])*?)(?:\](?:\((?:#(?:r[0-9]*)?)?)?)?(?:…|\.{3})?$/) { name($0.1) + "…" }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func mention(_ fields: [String: String]) -> RemoteMention? {
        guard let label = fields["label"], !label.isEmpty, let device = fields["device"], !device.isEmpty else { return nil }
        let target: RemoteMention.Target
        switch fields["kind"] {
        case "session":
            guard let id = fields["session"], let agent = fields["agent"] else { return nil }
            target = .session(id: id, agent: agent, agentName: fields["agent_name"] ?? agent, cwd: fields["cwd"])
        case "project":
            guard let cwd = fields["cwd"] else { return nil }
            target = .project(cwd: cwd)
        case "agent":
            guard let id = fields["agent"] else { return nil }
            target = .agent(id: id, name: fields["agent_name"] ?? id)
        case "device": target = .device(platform: fields["platform"], online: fields["presence"].map { $0 == "online" })
        case "file":
            guard let path = fields["path"] else { return nil }
            target = .file(path: path, folder: fields["is_dir"] == "true")
        default: return nil
        }
        return RemoteMention(target: target, label: label, deviceId: device, deviceName: fields["device_name"] ?? device, encrypted: fields["encrypted"] == "true")
    }
}
