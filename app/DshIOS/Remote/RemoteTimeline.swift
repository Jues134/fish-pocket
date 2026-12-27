import Foundation

/// A stretch of a turn between two things the user said, in the blocks the conversation's own views draw.
struct RemoteTurn: Identifiable, Hashable {
    let id: String
    var blocks: [AssistantBlock] = []
    /// How many trailing blocks are still being written.
    var liveCount = 0
    var startedAt: Date?
    var endedAt: Date?
    /// `interrupted` or `error` when it did not end well.
    var closed: String?
    var inProgress = false
    /// The whole turn's id, which a copy of the session can be cut at.
    var turnId: String?
}

enum RemoteRow: Identifiable, Hashable {
    case user(id: String, text: String, attachments: [RemoteAttachment], state: RemoteUserState)
    case turn(RemoteTurn)
    case notice(id: String, text: String, isError: Bool)
    /// A file the agent handed over, opened from the computer on a tap.
    case file(id: String, path: String)

    var id: String {
        switch self {
        case .user(let id, _, _, _): "u-\(id)"
        case .turn(let turn): "t-\(turn.id)"
        case .notice(let id, _, _): "n-\(id)"
        case .file(let id, _): "f-\(id)"
        }
    }

    /// A message that waits for the turn under way to end.
    var waits: Bool { if case .user(_, _, _, .queued) = self { true } else { false } }
}

/// How far a message of the user's has got.
enum RemoteUserState: Hashable {
    case sent
    /// Said while the agent worked, and taken into that work.
    case steered
    case sending
    case uncertain(String)
    /// On the computer, waiting for the turn to end.
    case queued
}

/// Turns a remote conversation's records into rows. The agents' adapters write one vocabulary
/// (`execute`, `edit`, `search`, `mcp`…); here that becomes the tool names this app already has
/// rows and cards for, so a remote turn reads like a local one. A record is mapped once per
/// version: a streamed reply re-maps only itself.
struct RemoteTimelineBuilder {
    private enum Piece: Hashable {
        case user(text: String, attachments: [RemoteAttachment])
        case blocks([AssistantBlock], streams: Bool)
        case notice(text: String, isError: Bool)
        case files([RemoteAttachment], text: String)
        case hidden
    }

    private var cache: [String: (item: RemoteItem, done: Bool, slots: Int, piece: Piece)] = [:]

    mutating func rows(_ conversation: RemoteConversation, pending: [RemotePendingMessage] = []) -> [RemoteRow] {
        var rows: [RemoteRow] = []
        var next: [String: (item: RemoteItem, done: Bool, slots: Int, piece: Piece)] = [:]
        next.reserveCapacity(cache.count)
        let slots = conversation.slots.hashValue

        for record in conversation.turns {
            var open: RemoteTurn?
            var spoken = false
            func close(at date: Date? = nil) {
                guard var turn = open else { return }
                turn.endedAt = date ?? record.startedAt
                rows.append(.turn(turn))
                open = nil
            }
            for (index, item) in record.items.enumerated() {
                let last = index == record.items.count - 1
                let done = !record.running || !last
                let key = record.id + "/" + item.id
                // Only tool calls and references look at what goes on beside the conversation.
                let beside = item.type == "tool" || item.type == "slot_ref" ? slots : 0
                let piece: Piece
                if let cached = cache[key], cached.item == item, cached.done == done, cached.slots == beside { piece = cached.piece } else {
                    piece = Self.piece(item, turn: record, done: done, slots: conversation.slots)
                }
                next[key] = (item, done, beside, piece)
                switch piece {
                case .hidden: continue
                case .user(let text, let attachments):
                    close()
                    rows.append(.user(id: item.id, text: text, attachments: attachments, state: spoken ? .steered : .sent))
                    spoken = true
                case .notice(let text, let isError):
                    close()
                    rows.append(.notice(id: item.id, text: text, isError: isError))
                case .files(let files, let text):
                    if !text.isEmpty {
                        var turn = open ?? RemoteTurn(id: item.id, startedAt: record.startedAt, turnId: record.id)
                        turn.blocks.append(.text(id: item.id, text: text))
                        turn.liveCount = 0
                        open = turn
                    }
                    close()
                    for file in files { rows.append(.file(id: "\(item.id)-\(file.id)", path: file.id)) }
                case .blocks(let blocks, let streams):
                    var turn = open ?? RemoteTurn(id: item.id, startedAt: record.startedAt, turnId: record.id)
                    turn.blocks += blocks
                    turn.liveCount = streams && !done ? turn.liveCount + blocks.count : 0
                    open = turn
                }
            }
            if var turn = open {
                turn.inProgress = record.running
                turn.closed = record.status == "interrupted" ? "interrupted" : record.status == "error" ? "error" : nil
                turn.endedAt = record.running ? nil : record.endedAt ?? record.startedAt
                rows.append(.turn(turn))
            } else if record.status == "interrupted" {
                // Stopped before it wrote anything: the line that says so, under what was asked.
                rows.append(.turn(RemoteTurn(id: record.id + "-end", startedAt: record.startedAt, endedAt: record.endedAt, closed: "interrupted", turnId: record.id)))
            }
            if record.status == "error", let error = Self.failure(record.error) {
                rows.append(.notice(id: record.id + "-error", text: error, isError: true))
            }
        }
        cache = next

        let known = Self.echoed(conversation)
        for message in conversation.queued {
            rows.append(.user(id: message.clientId ?? message.id, text: message.text, attachments: message.attachments, state: .queued))
        }
        for message in pending where !known.contains(message.id) {
            rows.append(.user(id: message.id, text: message.text,
                              attachments: message.attachments.enumerated().map { RemoteAttachment(upload: $0.element, id: "\(message.id)-\($0.offset)") },
                              state: { if case .uncertain(let why) = message.delivery { .uncertain(why) } else { .sending } }()))
        }
        return rows
    }

    /// Ids of the messages sent from here that the conversation carries now, sent or queued.
    static func echoed(_ conversation: RemoteConversation) -> Set<String> {
        var ids = Set(conversation.queued.compactMap(\.clientId))
        for turn in conversation.turns.suffix(6) {
            for item in turn.items where item.type == "user" { if let id = item.content["client_msg_id"].string { ids.insert(id) } }
        }
        return ids
    }

    /// Why a turn failed, without the notes Claude Code writes for its own developers.
    private static func failure(_ text: String?) -> String? {
        guard let text else { return nil }
        let clean = text.replacing(/\[ede_diagnostic\](?:\r?\n[a-z0-9_]+=[^\r\n]*)*/.ignoresCase(), with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : String(clean.prefix(600))
    }

    // MARK: Records

    private static func piece(_ item: RemoteItem, turn: RemoteTurnRecord, done: Bool, slots: [RemoteSlot]) -> Piece {
        let content = item.content
        switch item.type {
        case "user":
            let (text, attachments) = RemoteParts.read(content["parts"], command: content["command"])
            return text.isEmpty && attachments.isEmpty ? .hidden : .user(text: text, attachments: attachments)
        case "message":
            let (text, attachments) = RemoteParts.read(content["parts"])
            let files = attachments.filter { !$0.reference }
            // Files pointed at in the project read as the names they are.
            let names = attachments.filter(\.reference).map { "`\($0.id)`" }
            let whole = ([text] + names).filter { !$0.isEmpty }.joined(separator: "\n\n")
            if !files.isEmpty { return .files(files, text: whole) }
            return whole.isEmpty ? .hidden : .blocks([.text(id: item.id, text: whole)], streams: true)
        case "thinking":
            let text = content["text"].string ?? ""
            if text.isEmpty, done { return .hidden }
            return .blocks([.reasoning(id: item.id, text: text)], streams: true)
        case "tool":
            return .blocks(toolCalls(item, over: !turn.running, stopped: turn.status == "interrupted",
                                     slot: slots.first { $0.kind == .timeline && $0.parentItemId == item.id }).map(AssistantBlock.tool), streams: false)
        case "slot_ref":
            let slot = slots.first { $0.id == content["slot_id"].string }
            return .blocks([.tool(subagent(id: content["slot_id"].string ?? item.id, title: slot?.title ?? content["title"].string ?? "", slot: slot, over: !turn.running))], streams: false)
        case "notice":
            return notice(content, turn: turn, done: done)
        default:
            guard item.type.hasPrefix("custom:") else { return .hidden }
            let title = content["title"].string ?? ""
            let detail = content["data"].string ?? (content["data"].isNull ? "" : "```json\n\(pretty(content["data"]))\n```")
            let text = [title.isEmpty ? "" : "**\(title)**", detail].filter { !$0.isEmpty }.joined(separator: "\n\n")
            return text.isEmpty ? .hidden : .blocks([.text(id: item.id, text: text)], streams: false)
        }
    }

    private static func notice(_ content: JSON, turn: RemoteTurnRecord, done: Bool) -> Piece {
        let kind = content["kind"].string ?? ""
        if kind == "compaction" {
            let state = content["ext"]["aap/status"].string ?? (!done ? "running" : turn.status == "error" ? "failed" : "completed")
            let text = switch state {
            case "running": String(localized: "正在压缩上下文")
            case "failed", "cancelled": String(localized: "上下文压缩失败")
            default: String(localized: "上下文已压缩")
            }
            return .notice(text: text, isError: state == "failed")
        }
        let parts = [content["title"].string, content["detail"].string].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return .hidden }
        return .notice(text: String(parts.joined(separator: " · ").prefix(400)), isError: kind.contains("error"))
    }

    // MARK: Tool calls

    /// The agents' own tool names, as the names this app's rows and cards know.
    private static let known: [String: String] = [
        "bash": "bash", "read": "read", "write": "write", "edit": "edit", "multiedit": "multi_edit", "glob": "glob", "grep": "grep",
        "ls": "ls", "webfetch": "web_fetch", "websearch": "web_search", "todowrite": "todo_write", "skill": "skill",
        "exitplanmode": "exit_plan_mode", "task": "subagent", "agent": "subagent", "shell": "bash", "exec_command": "bash",
    ]

    /// A subagent, as the row a local one has; its own timeline opens from it (`RemoteSubagent`).
    private static func subagent(id: String, title: String, slot: RemoteSlot?, over: Bool, output: String? = nil, failed: Bool = false) -> ToolCall {
        var arguments: [String: JSON] = ["description": .string(title)]
        if let type = slot?.agentType { arguments["subagent_type"] = .string(type) }
        var call = ToolCall(id: id, name: "subagent", arguments: .object(arguments), rawArguments: "")
        call.historyComplete = false
        if !(slot?.running ?? false) || over {
            call.result = output ?? slot?.summary ?? ""
            call.isError = failed || slot?.status == "failed"
            if slot?.status == "cancelled" { call.errorCode = "interrupted" }
        }
        if let slot { call.meta = ["remoteSlot": .string(slot.id)] }
        return call
    }

    static func toolCalls(_ item: RemoteItem, over: Bool, stopped: Bool, slot: RemoteSlot? = nil) -> [ToolCall] {
        let content = item.content, input = content["input"]
        let title = content["title"].string ?? ""
        let status = content["status"].string ?? ""
        let finished = status == "completed" || status == "failed" || over
        let (output, exit) = output(content["output"])
        if let slot { return [subagent(id: item.id, title: slot.title.isEmpty ? title : slot.title, slot: slot, over: over, output: output, failed: status == "failed")] }

        func call(_ name: String, _ arguments: JSON, id: String = item.id) -> ToolCall {
            var call = ToolCall(id: id, name: name, arguments: arguments, rawArguments: "")
            // The previous list is not looked up here: the card shows the list as it stands.
            call.historyComplete = false
            guard finished else { return call }
            call.result = output ?? ""
            call.isError = status == "failed" || (exit ?? 0) != 0
            if stopped, status != "completed", status != "failed" { call.errorCode = "interrupted" }
            return call
        }

        // The agent's own name for the tool, where its adapter passes it on.
        let own = ["claude/tool", "pi/tool", "dsh/tool", "codex/tool"].lazy.compactMap { content["ext"][$0].string }.first
        if let own, let name = known[own.lowercased()], !input.object.isEmpty { return [call(name, input)] }
        if let own, own.hasPrefix("mcp__") { return [call(own, input)] }

        let diffs = content["diffs"].array
        if !diffs.isEmpty { return changes(item.id, diffs, make: call) }
        let path = [input["path"], input["file_path"], input["filePath"], content["locations"][0]["path"]].lazy.compactMap(\.string).first { !$0.isEmpty }
        switch content["kind"].string {
        case "execute":
            var arguments: [String: JSON] = ["command": .string(command(input["command"]) ?? command(input["cmd"]) ?? input.string ?? title)]
            if let cwd = input["cwd"].string, !cwd.isEmpty { arguments["workdir"] = .string(cwd) }
            if let description = input["description"].string, !description.isEmpty { arguments["description"] = .string(description) }
            return [call("bash", .object(arguments))]
        case "read":
            guard let path else { break }
            return [call("read", ["file_path": .string(path)])]
        case "edit", "write", "delete":
            guard let path else { break }
            return [call(content["kind"].string == "write" ? "write" : "edit", ["file_path": .string(path)])]
        case "search":
            if let pattern = input["pattern"].string {
                return [call("grep", .object(["pattern": .string(pattern), "path": input["path"]].filter { !$0.value.isNull }))]
            }
            // An agent that names its tool and does not call it a web search looks elsewhere (Claude's `ToolSearch`).
            if let query = input["query"].string, own == nil { return [call("web_search", ["query": .string(query)])] }
        case "fetch":
            if let url = input["url"].string { return [call("web_fetch", ["url": .string(url)])] }
        case "mcp":
            let names = title.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if names.count == 2 { return [call("mcp__\(names[0])__\(names[1])", input)] }
        default: break
        }
        return [call(own.map { known[$0.lowercased()] ?? $0 } ?? (title.isEmpty ? content["kind"].string ?? "tool" : title), input.object.isEmpty ? .object([:]) : input)]
    }

    /// What a call gave back, as text, and the exit code of a command.
    private static func output(_ value: JSON) -> (String?, Int?) {
        if let text = value.string { return (text, nil) }
        if value.isNull { return (nil, nil) }
        let exit = value["exit_code"].int
        for key in ["output", "stdout", "error", "text", "content"] {
            if let text = value[key].string, !text.isEmpty || exit != nil { return (text, exit) }
        }
        // A list of text blocks, as MCP tools answer.
        let texts = (value.array.isEmpty ? value["content"].array : value.array).compactMap { $0["text"].string ?? $0["content"]["text"].string }
        if !texts.isEmpty { return (texts.joined(separator: "\n"), exit) }
        return (pretty(value), exit)
    }

    static func pretty(_ value: JSON) -> String {
        if let text = value.string { return text }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private static func command(_ value: JSON) -> String? {
        if let text = value.string { return text.isEmpty ? nil : text }
        let parts = value.array.compactMap(\.string)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// One call per file changed: what it held and what it holds, or a patch split into what it
    /// removed and what it put there, which is all the diff card needs.
    private static func changes(_ id: String, _ diffs: [JSON], make: (String, JSON, String) -> ToolCall) -> [ToolCall] {
        diffs.enumerated().map { index, diff in
            let id = diffs.count == 1 ? id : "\(id)#\(index)"
            let path = diff["path"].string ?? ""
            let old = diff["old_text"].string ?? "", new = (diff["new_text"].string ?? "").replacingOccurrences(of: "\r\n", with: "\n")
            if old.isEmpty, !isPatch(new) { return make("write", ["file_path": .string(path), "content": .string(new)], id) }
            let hunks = old.isEmpty ? hunks(new) : [(old, new)]
            var call = make("edit", [
                "file_path": .string(path), "old_string": .string(hunks.map(\.0).joined(separator: "\n")), "new_string": .string(hunks.map(\.1).joined(separator: "\n")),
            ], id)
            if !hunks.isEmpty { call.meta = ["diffs": .array(hunks.map { ["oldText": .string($0.0), "newText": .string($0.1)] })] }
            return call
        }
    }

    private static func isPatch(_ text: String) -> Bool {
        text.hasPrefix("@@") || text.hasPrefix("diff --git") || text.contains("\n@@") || (text.hasPrefix("--- ") && text.contains("\n+++ "))
    }

    /// The before and after of each hunk of a unified diff.
    private static func hunks(_ patch: String) -> [(String, String)] {
        var result: [(String, String)] = []
        var old: [String] = [], new: [String] = []
        func flush() {
            if !old.isEmpty || !new.isEmpty { result.append((old.joined(separator: "\n"), new.joined(separator: "\n"))) }
            old = []
            new = []
        }
        for line in patch.components(separatedBy: "\n") {
            if line.hasPrefix("@@") { flush(); continue }
            if line.hasPrefix("--- ") || line.hasPrefix("+++ ") || line.hasPrefix("*** ") || line.hasPrefix("diff --git") || line.hasPrefix("index ") || line.hasPrefix("\\ ") { continue }
            if line.hasPrefix("+") { new.append(String(line.dropFirst())) }
            else if line.hasPrefix("-") { old.append(String(line.dropFirst())) }
            else {
                let context = line.hasPrefix(" ") ? String(line.dropFirst()) : line
                old.append(context)
                new.append(context)
            }
        }
        flush()
        return result
    }
}
