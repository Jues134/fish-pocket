import Foundation

/// What the computers behind Agents Anywhere v3 say, read field by field: the payloads grow with
/// every agent it adds, so nothing here fails on a shape it has not seen (as `JSON` is used for the engine).

enum RemoteTime {
    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plain = ISO8601DateFormatter()

    static func date(_ value: JSON) -> Date? {
        guard let text = value.string, !text.isEmpty else { return nil }
        return quick(text) ?? fractional.date(from: text) ?? plain.date(from: text)
    }

    /// `2026-12-21T11:36:21.123Z` or `…+08:00`, read by hand: the formatter takes tens of
    /// microseconds a date, and a computer's list of a thousand sessions has a date in each.
    /// Anything written otherwise is the formatters' to read.
    static func quick(_ text: String) -> Date? {
        let b = Array(text.utf8)
        guard b.count >= 20 else { return nil }
        func number(_ from: Int, _ count: Int) -> Int? {
            var value = 0
            for i in from..<(from + count) {
                let c = b[i]
                guard c >= 48, c <= 57 else { return nil }
                value = value * 10 + Int(c - 48)
            }
            return value
        }
        guard let year = number(0, 4), b[4] == 45, let month = number(5, 2), b[7] == 45, let day = number(8, 2),
              b[10] == 84 || b[10] == 116, let hour = number(11, 2), b[13] == 58, let minute = number(14, 2), b[16] == 58,
              let second = number(17, 2), (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 60 else { return nil }
        var i = 19
        var fraction = 0.0
        if b[i] == 46 {
            i += 1
            var scale = 0.1
            let start = i
            while i < b.count, b[i] >= 48, b[i] <= 57 { fraction += Double(b[i] - 48) * scale; scale /= 10; i += 1 }
            guard i > start else { return nil }
        }
        guard i < b.count else { return nil }
        var offset = 0
        switch b[i] {
        case 90, 122: i += 1
        case 43, 45:
            guard i + 6 <= b.count, let hours = number(i + 1, 2), b[i + 3] == 58, let minutes = number(i + 4, 2) else { return nil }
            offset = (hours * 3600 + minutes * 60) * (b[i] == 43 ? 1 : -1)
            i += 6
        default: return nil
        }
        guard i == b.count else { return nil }
        // Days since 1970 of a proleptic Gregorian date.
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146097 + dayOfEra - 719468
        let seconds = days * 86400 + hour * 3600 + minute * 60 + second - offset
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
    }
}

/// Ids are a computer's own, and two computers may have the same (one agent's history copied to
/// another machine): what the app keeps and selects by is the computer's id and theirs together.
enum RemoteId {
    static func join(_ device: String, _ id: String) -> String { device + "~" + id }

    static func split(_ id: String) -> (device: String, own: String) {
        guard let cut = id.firstIndex(of: "~") else { return ("", id) }
        return (String(id[..<cut]), String(id[id.index(after: cut)...]))
    }
}

/// A computer this phone reaches: one of the account's, one connected directly, or one reached
/// through another.
struct RemoteDevice: Identifiable, Hashable {
    enum Link: Hashable {
        case account
        /// At its own address; `vpn` when that is one of a VPN such as Tailscale.
        case direct
        /// By way of the named computer.
        case through(String)
    }

    let id: String
    var name: String
    /// `macos`, `linux`, `windows` (`darwin`, `win32` from a direct one), or `iPhone`, `iPhone Duo`,
    /// `iPad` for a phone that lets itself be controlled (`RemoteHost`).
    var platform: String
    var version: String?
    var online: Bool
    var lastSeen: Date?
    /// End-to-end encrypted: the server in between cannot read what passes.
    var encrypted: Bool
    var link: Link
    /// Whose it is, when someone else shares it with this account.
    var owner: String?
    /// Encrypted, and not paired with this phone yet.
    var needsPairing = false
    /// Paired as encrypted, and its account now says it is not: nothing is asked of it until the
    /// user says that is right.
    var encryptionOff = false

    /// One of the account's, as its control service lists it.
    init?(account json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        name = json["name"].string ?? id
        platform = json["platform"].string ?? ""
        let version = (json["connector_version"].string ?? "").split(separator: "+", maxSplits: 1).map(String.init)
        self.version = version.first
        if version.count == 2, version[1].hasPrefix("iPhone") || version[1].hasPrefix("iPad") {
            platform = version[1].replacingOccurrences(of: "-", with: " ")
        }
        online = json["presence"].string == "online"
        lastSeen = RemoteTime.date(json["last_seen_at"])
        encrypted = json["mode_hint"].string == "encrypted"
        link = .account
        if json["ownership"].string == "shared" { owner = json["owner_display_name"].string ?? String(localized: "其他人") }
    }

    init(direct computer: RemoteDirectComputer, online: Bool) {
        id = computer.id
        name = computer.name
        platform = computer.platform ?? ""
        self.online = online
        encrypted = true
        link = .direct
    }

    /// One another computer passes calls on to.
    init?(peer json: JSON, through host: RemoteDevice) {
        guard let id = json["peer_device_id"].string else { return nil }
        self.id = id
        name = json["name"].string ?? id
        platform = json["platform"].string ?? ""
        online = host.online && json["status"].string == "online"
        encrypted = true
        link = .through(host.name)
    }

    /// Something can be asked of it right now.
    var usable: Bool { online && !needsPairing && !encryptionOff }

    /// A phone or a tablet that lets itself be controlled.
    var isPhone: Bool { platform.hasPrefix("iPhone") || platform.hasPrefix("iPad") }

    var symbol: String { Self.symbol(for: platform) }

    static func symbol(for platform: String) -> String {
        switch platform.lowercased() {
        case "darwin", "macos", "mac": "laptopcomputer"
        case "linux": "server.rack"
        case "windows", "win32": "pc"
        case "iphone", "iphone duo": "iphone"
        case "ipad": "ipad"
        default: "desktopcomputer"
        }
    }
}

/// A folder on a computer that sessions run in.
struct RemoteProject: Identifiable, Hashable {
    let id: String
    var deviceId: String
    var name: String
    /// The project's folder. A worktree is its repository's (`RemoteProjectFolders`).
    var path: String
    var pinned: Bool
    /// Added on purpose, not just a folder a session ran in: listed even with no sessions.
    var manual = false
    /// The computer's own record of it, to change it by; none for a folder only sessions name.
    var recordId: String?
    var updated: Date?

    /// A folder sessions are in that the computer lists no project for.
    init(path: String, on deviceId: String) {
        id = RemoteProject.id(of: path, on: deviceId)
        self.deviceId = deviceId
        self.path = path
        name = RemoteProjectFolders.name(of: path)
        pinned = false
    }

    static func id(of path: String, on deviceId: String) -> String { RemoteId.join(deviceId, key(path)) }

    /// The same folder, however its path ends or leans.
    static func key(_ path: String) -> String {
        var path = path.replacingOccurrences(of: "\\", with: "/")
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// A computer's projects as the list groups them, and what they say about grouping its
    /// sessions. A worktree's record counts for its repository only when the user made it a
    /// project on purpose; a temporary folder's likewise. Records that fold into one folder are
    /// one project, named as the record of that very folder names it.
    static func listed(_ records: [JSON], on deviceId: String, scratch: String?) -> (projects: [RemoteProject], rules: RemoteProjectFolders.Rules) {
        var rules = RemoteProjectFolders.Rules(scratch: scratch)
        let shown = records.filter { $0["archived"].bool != true }
        for record in shown where record["pinned"].bool == true || record["manual"].bool == true {
            guard let cwd = record["cwd"].string?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty else { continue }
            rules.chosen.insert(cwd)
            rules.chosen.insert(RemoteProjectFolders.fold(cwd))
        }
        struct Candidate {
            var project: RemoteProject
            var exact: Bool
            var manual: Bool { get { project.manual } set { project.manual = newValue } }
        }
        var byId: [String: Candidate] = [:]
        for record in shown {
            guard let cwd = record["cwd"].string?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty else { continue }
            let pinned = record["pinned"].bool ?? false, manual = record["manual"].bool ?? false
            if !pinned, !manual, RemoteProjectFolders.isWorktree(cwd) { continue }
            guard let path = RemoteProjectFolders.project(of: cwd, agent: nil, rules: rules) else { continue }
            var project = RemoteProject(path: path, on: deviceId)
            let exact = RemoteProjectFolders.same(cwd, path)
            if exact, let given = record["name"].string?.trimmingCharacters(in: .whitespacesAndNewlines), !given.isEmpty,
               !(RemoteProjectFolders.isHome(path) && given == "~") {
                project.name = given
            }
            project.pinned = pinned
            project.manual = manual
            project.recordId = record["id"].string
            project.updated = RemoteTime.date(record["updated_at"])
            let candidate = Candidate(project: project, exact: exact)
            guard let previous = byId[project.id] else {
                byId[project.id] = candidate
                continue
            }
            let wins = candidate.exact != previous.exact ? candidate.exact
                : candidate.project.pinned != previous.project.pinned ? candidate.project.pinned
                : candidate.manual != previous.manual ? candidate.manual
                : (candidate.project.updated ?? .distantPast) > (previous.project.updated ?? .distantPast)
            var merged = wins ? candidate : previous
            merged.project.pinned = candidate.project.pinned || previous.project.pinned
            merged.manual = candidate.manual || previous.manual
            byId[project.id] = merged
        }
        return (byId.values.map(\.project).sorted { $0.id < $1.id }, rules)
    }
}

/// An agent set up on a computer: Codex, Claude Code, DeepSeek Harness…
struct RemoteAgent: Identifiable, Hashable {
    let id: String
    var deviceId: String
    /// `codex`, `claude-code`, `dsh`…
    var type: String
    var name: String
    var enabled: Bool
    var installed: Bool
    /// `disabled`, `starting`, `running`, `error`.
    var status: String
    var asleep: Bool
    var problem: String?

    init?(_ json: JSON, on deviceId: String) {
        guard let type = json["agent_id"].string else { return nil }
        id = RemoteId.join(deviceId, type)
        self.deviceId = deviceId
        self.type = type
        name = json["name"].string ?? RemoteAgentKind.tag(type: type, name: nil)
        enabled = json["enabled"].bool ?? false
        installed = json["installed"].bool ?? false
        status = json["status"].string ?? ""
        asleep = json["sleeping"].bool ?? false
        problem = json["last_error"].string ?? json["missing"].string
    }

    /// A new session can start on it: one that sleeps wakes for it.
    var ready: Bool { enabled && installed && !["disabled", "error"].contains(status) }

    var statusText: String {
        if !installed { return String(localized: "未安装") }
        if !enabled { return String(localized: "未启用") }
        return switch status {
        case "running" where asleep: String(localized: "休眠中")
        case "running": String(localized: "运行中")
        case "starting": String(localized: "启动中")
        case "error": String(localized: "出错")
        default: String(localized: "未启动")
        }
    }
}

enum RemoteAgentKind {
    private static let names = [
        "codex": "Codex", "claude": "Claude Code", "claude-code": "Claude Code", "dsh": "DSH", "agy": "Antigravity", "antigravity": "Antigravity",
        "pi": "Pi", "omp": "Oh My Pi", "opencode": "OpenCode", "cursor": "Cursor", "copilot": "Copilot", "github-copilot": "Copilot", "qoder": "Qoder",
        "codebuddy": "CodeBuddy", "workbuddy": "WorkBuddy", "qwen": "Qwen Code", "qwen-code": "Qwen Code", "kimi": "Kimi Code", "kimi-code": "Kimi Code",
        "minimax": "MiniMax Code", "kilo": "Kilo Code", "goose": "Goose", "amp": "Amp", "auggie": "Auggie",
    ]

    /// One of the agents everybody has, not one the user added to a computer.
    static func known(_ type: String) -> Bool { names[type.lowercased()] != nil }

    /// The short name a row and a title use.
    static func tag(type: String, name: String?) -> String {
        names[type.lowercased()] ?? (name?.isEmpty == false ? name! : type)
    }
}

enum RemoteStatus: String {
    case idle, running, error, unknown
    /// It asked something and cannot go on without an answer.
    case waiting = "waiting_interaction"

    init(_ json: JSON) { self = json.string.flatMap(RemoteStatus.init(rawValue:)) ?? .unknown }

    /// A turn is under way.
    var busy: Bool { self == .running || self == .waiting }
}

/// One session of a computer's list.
struct RemoteSession: Identifiable, Hashable {
    /// The computer's id and the session's own together (`RemoteId`).
    let id: String
    var deviceId: String
    /// What the computer calls it.
    var own: String
    /// The folder of the project it is listed under; nil when it is in none (`RemoteProjectFolders`).
    var projectPath: String? {
        didSet { if projectPath != oldValue { projectId = projectPath.map { RemoteProject.id(of: $0, on: deviceId) } } }
    }
    /// That project's id, kept with it: the list asks for it of every session at every change.
    private(set) var projectId: String?
    var agentType: String
    var agentName: String?
    var title: String?
    var cwd: String?
    var branch: String?
    var status: RemoteStatus
    var deviceOnline: Bool
    var pinned: Bool
    var archived: Bool
    var unread: Bool
    var sortAt: Date
    /// What it waits with, as far as the list says: ids and titles.
    var asks: [Ask]

    struct Ask: Hashable {
        let id: String
        let question: Bool
        let blocking: Bool
        let title: String
    }

    /// nil for what is not a session of the user's (an agent's own helper sessions).
    init?(_ json: JSON, on deviceId: String, online: Bool) {
        guard let own = json["id"].string, json["ext"]["aa/hidden"].bool != true else { return nil }
        id = RemoteId.join(deviceId, own)
        self.deviceId = deviceId
        self.own = own
        agentType = json["agent"]["id"].string ?? String(own.prefix { $0 != ":" })
        agentName = json["agent"]["title"].string
        title = json["title"].string.map(RemoteMentions.title)
        cwd = json["cwd"].string
        projectPath = RemoteProjectFolders.project(of: cwd, agent: agentType)
        projectId = projectPath.map { RemoteProject.id(of: $0, on: deviceId) }
        branch = json["branch"].string
        status = RemoteStatus(json["status"])
        deviceOnline = online
        pinned = json["ext"]["aa/pinned"].bool ?? false
        archived = json["ext"]["aa/archived"].bool ?? false
        unread = json["ext"]["aa/unread"].bool ?? false
        sortAt = RemoteTime.date(json["updated_at"]) ?? RemoteTime.date(json["created_at"]) ?? .distantPast
        asks = json["ext"]["aa/pending_interactions"].array.compactMap { ask in
            ask["id"].string.map { Ask(id: $0, question: ask["role"].string == "question", blocking: ask["blocking"].bool ?? true, title: ask["title"].string ?? "") }
        }
    }

    var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        return String(localized: "新会话")
    }

    /// 「Codex」「Claude Code」「DSH」: the short tag on a row.
    var agentTag: String { RemoteAgentKind.tag(type: agentType, name: agentName) }

    /// Waiting on the user, working, or finished since it was last read; in that order.
    var waiting: Bool { status == .waiting || asks.contains(where: \.blocking) }
    var working: Bool { status == .running && !waiting }
    var hasUnread: Bool { unread && !status.busy }
    /// Something to say outside its conversation (lock screen, Dynamic Island, widgets, the watch),
    /// as the phone's own sessions do. Every session at work runs under Agents Anywhere and can be
    /// answered from here.
    var needsAttention: Bool { !archived && deviceOnline && (waiting || working) }
}

// MARK: A conversation's records

/// A record of a turn: what the user said, a reply, a thought, a tool call, a note.
struct RemoteItem: Identifiable, Hashable {
    let id: String
    var seq: Int
    /// `user`, `message`, `thinking`, `tool`, `slot_ref`, `notice`, `custom:…`.
    var type: String
    var content: JSON
    /// A new one for every version that arrives: versions are told apart by it, the content is not walked.
    var stamp: Int

    init?(_ json: JSON, stamp: Int) {
        guard let id = json["id"].string, let type = json["type"].string else { return nil }
        self.id = id
        self.type = type
        seq = json["seq"].int ?? 0
        content = json
        self.stamp = stamp
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.stamp == rhs.stamp }
    func hash(into hasher: inout Hasher) { hasher.combine(id); hasher.combine(stamp) }
}

struct RemoteTurnRecord: Identifiable, Hashable {
    let id: String
    var seq: Int
    /// `running`, `completed`, `interrupted`, `error`.
    var status: String
    var startedAt: Date?
    var endedAt: Date?
    var error: String?
    var items: [RemoteItem]

    init?(_ json: JSON, stamp: inout Int) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        seq = json["seq"].int ?? 0
        status = json["status"].string ?? "completed"
        startedAt = RemoteTime.date(json["started_at"])
        endedAt = RemoteTime.date(json["ended_at"])
        error = json["error"]["message"].string
        items = []
        for item in json["items"].array {
            stamp += 1
            if let item = RemoteItem(item, stamp: stamp) { items.append(item) }
        }
        items.sort { $0.seq < $1.seq }
    }

    var running: Bool { status == "running" }
}

/// A message sent while the agent was busy, waiting on the computer for the turn to end.
struct RemoteQueued: Identifiable, Hashable {
    let id: String
    let clientId: String?
    let text: String
    let attachments: [RemoteAttachment]
    let mentions: [RemoteMention]

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        clientId = json["client_msg_id"].string
        mentions = RemoteParts.mentions(json["parts"])
        (text, attachments) = RemoteParts.read(json["parts"], command: json["command"])
    }
}

/// Something that goes on beside the conversation: a subagent's own timeline, a plan, a to-do
/// list, the output of a command left running.
struct RemoteSlot: Identifiable, Hashable {
    enum Kind: String { case timeline, document, checklist, log, other }

    let id: String
    var kind: Kind
    var role: String
    var title: String
    /// `running`, `waiting_interaction`, `ready`, `completed`, `failed`, `cancelled`.
    var status: String
    var summary: String?
    /// The tool call it came from.
    var parentItemId: String?
    /// What kind of subagent, when its agent says.
    var agentType: String?
    var canStop: Bool
    var updated: String

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        kind = json["kind"].string.flatMap(Kind.init(rawValue:)) ?? .other
        role = json["role"].string ?? ""
        title = json["title"].string ?? ""
        status = json["status"].string ?? ""
        summary = json["summary"].string
        parentItemId = json["parent_item_id"].string
        agentType = json["ext"]["claude/subagent_type"].string
        canStop = json["capabilities"]["interrupt"]["available"].bool ?? false
        updated = json["updated_at"].string ?? ""
    }

    var running: Bool { status == "running" || status == "waiting_interaction" }
}

/// A line of the agent's to-do list.
struct RemoteTodo: Identifiable, Hashable {
    let id: String
    let text: String
    /// `pending`, `in_progress`, `completed`, `skipped`, `failed`.
    let status: String

    init?(_ json: JSON) {
        guard let text = json["text"].string else { return nil }
        id = json["id"].string ?? text
        self.text = text
        status = json["status"].string ?? "pending"
    }

    var done: Bool { status == "completed" || status == "skipped" }
}

// MARK: What the agent asks

/// An approval, a question, a plan to agree to: it has actions, and the session goes on when one is taken.
struct RemoteRequest: Identifiable, Hashable {
    struct Choice: Identifiable, Hashable {
        let id: String
        let label: String
        let detail: String?
    }

    struct Field: Identifiable, Hashable {
        enum Input: Hashable {
            case text(placeholder: String?, secret: Bool, initial: String)
            case choice([Choice], multiple: Bool, custom: Bool)
        }
        let id: String
        let label: String
        let detail: String?
        let required: Bool
        let input: Input
    }

    struct Action: Identifiable, Hashable {
        enum Kind: Hashable {
            case button
            case text(placeholder: String?, initial: String, submit: String?)
            case form([Field], submit: String?)
            case link(URL, confirm: String?)
        }
        let id: String
        let label: String
        /// `default`, `accent`, `warning`, `danger`, `success`.
        let tone: String
        /// Asked before it is taken.
        let confirm: String?
        let kind: Kind

        private static let refusals = /deny|decline|reject|cancel|skip|abort/
        /// Says no, whatever the agent calls it.
        var refuses: Bool { tone == "danger" || id.lowercased().contains(Self.refusals) }
        /// Says yes to more than this once.
        var lasting: Bool { tone == "warning" || ["always", "session", "allow_tool"].contains { id.lowercased().contains($0) } }
        var isButton: Bool { kind == .button }
    }

    let id: String
    /// `permission`, `question`, `plan_approval`, `plan_review`, `external_action`…
    var role: String
    var blocking: Bool
    var title: String
    var summary: String?
    var badge: String?
    var metrics: [(label: String, value: String)] { metricLabels.enumerated().map { ($1, metricValues[$0]) } }
    private var metricLabels: [String]
    private var metricValues: [String]
    /// The plan it is about, as a document beside the conversation.
    var slotId: String?
    /// The tool call it is about.
    var itemId: String?
    /// That call as the request itself describes it, in the shape of a record: what is being agreed
    /// to has to show even where the call is not in this conversation (a subagent's, above all).
    var subject: RemoteItem?
    var actions: [Action]
    var expiresAt: Date?

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        role = json["role"].string ?? "permission"
        blocking = json["blocking"].bool ?? true
        title = json["title"].string ?? ""
        summary = json["summary"].string
        badge = json["badge"]["label"].string
        let metrics = json["metrics"].array
        metricLabels = metrics.map { $0["label"].string ?? "" }
        metricValues = metrics.map { $0["value"].string ?? "" }
        slotId = json["slot_id"].string
        itemId = json["item_id"].string
        subject = Self.subject(json["ext"], id: itemId ?? id)
        expiresAt = RemoteTime.date(json["expires_at"])
        actions = json["actions"].array.compactMap { action in
            guard let id = action["id"].string else { return nil }
            let kind: Action.Kind
            switch action["kind"].string {
            case "button":
                kind = .button
            case "text_input":
                kind = .text(placeholder: action["placeholder"].string, initial: action["initial_value"].string ?? "", submit: action["submit_label"].string)
            case "form":
                kind = .form(action["fields"].array.compactMap(Self.field), submit: action["submit_label"].string)
            case "open_url":
                guard let url = action["url"].string.flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
                kind = .link(url, confirm: action["confirm_label"].string)
            default:
                return nil
            }
            return Action(id: id, label: action["label"].string ?? id, tone: action["tone"].string ?? "default", confirm: action["confirm"].string, kind: kind)
        }
    }

    private static func subject(_ ext: JSON, id: String) -> RemoteItem? {
        var record: [String: JSON] = ["id": .string(id), "type": "tool", "status": "pending"]
        if let tool = ext["claude/tool"].string {
            record["ext"] = ["claude/tool": .string(tool)]
            record["title"] = .string(tool)
            record["input"] = ext["claude/input"]
        } else if case let call = ext["acp/tool_call"].isNull ? ext["acp/subject"]["toolCall"] : ext["acp/tool_call"], !call.isNull {
            record["kind"] = call["kind"]
            record["title"] = call["title"]
            record["input"] = call["rawInput"]
            record["locations"] = call["locations"]
            record["diffs"] = .array(call["content"].array.filter { $0["type"].string == "diff" }.map {
                ["path": $0["path"], "old_text": $0["oldText"], "new_text": $0["newText"]]
            })
        } else { return nil }
        return RemoteItem(.object(record), stamp: 0)
    }

    private static func field(_ json: JSON) -> Field? {
        guard let id = json["id"].string else { return nil }
        let input = json["input"]
        let choices = input["options"].array.compactMap { option in
            option["value"].string.map { Choice(id: $0, label: option["label"].string ?? $0, detail: option["description"].string) }
        }
        let kind: Field.Input = switch input["type"].string {
        case "single_select": .choice(choices, multiple: false, custom: input["allow_custom"].bool ?? false)
        case "multi_select": .choice(choices, multiple: true, custom: input["allow_custom"].bool ?? false)
        default: .text(placeholder: input["placeholder"].string, secret: input["secret"].bool ?? false, initial: input["default_value"].string ?? "")
        }
        return Field(id: id, label: json["label"].string ?? "", detail: json["description"].string, required: json["required"].bool ?? false, input: kind)
    }

    /// Asks to go ahead, rather than for an answer.
    var isApproval: Bool { role != "question" }
    var isPlan: Bool { role.hasPrefix("plan") }
    var expired: Bool { expiresAt.map { $0 <= .now } ?? false }

    /// The answer that lets it go on this once, and the one that refuses.
    var approveAction: Action? { actions.first { $0.isButton && !$0.refuses && !$0.lasting } ?? actions.first { $0.isButton && !$0.refuses } }
    var rejectAction: Action? { actions.first { $0.isButton && $0.refuses } }

    /// An approval that one tap answers either way, so it can be answered from outside the
    /// conversation; nil when an answer takes input, or asks to be sure first.
    var quickAnswers: (allow: String, refuse: String)? {
        guard isApproval, !isPlan, !expired, let allow = approveAction, let refuse = rejectAction, allow.confirm == nil, refuse.confirm == nil else { return nil }
        return (allow.id, refuse.id)
    }

    /// What it asks, in a line.
    var line: String {
        // A plan's summary is the plan.
        for text in [title, isPlan ? nil : summary] {
            if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        }
        return isApproval ? String(localized: "请求执行一项操作") : String(localized: "有一个问题等你回答")
    }
}

// MARK: What the agent runs with

/// A setting the agent offers for a session: its model, how hard it thinks, what it may do
/// without asking. Which there are is the agent's to say.
struct RemoteSelection: Identifiable, Hashable {
    struct Option: Identifiable, Hashable {
        let id: String
        let label: String
        let detail: String?
        let group: String?
        /// `warning` and `danger` mark the choices that let it do more by itself.
        let tone: String
    }

    let id: String
    /// `model`, `effort`, `mode`, `collaboration`…
    var role: String
    var label: String
    var toggle: Bool
    var multiple: Bool
    /// The chosen options' ids; `["true"]` for a switch that is on.
    var chosen: [String]
    var options: [Option]
    var locked: String?

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        role = json["role"].string ?? id
        label = json["label"].string ?? id
        toggle = json["kind"].string == "toggle"
        multiple = json["kind"].string == "multi"
        if toggle { chosen = json["value"].bool == true ? ["true"] : [] } else if multiple { chosen = json["values"].array.compactMap(\.string) } else { chosen = [json["value"].string].compactMap { $0 } }
        options = json["options"].array.compactMap { option in
            option["value"].string.map {
                Option(id: $0, label: option["label"].string ?? $0, detail: option["description"].string, group: option["group"].string, tone: option["tone"].string ?? "default")
            }
        }
        if role == "mode" || role == "permission" {
            options = options.map { option in
                guard let own = Self.modeNames[option.label] else { return option }
                return Option(id: option.id, label: own.name, detail: own.detail, group: option.group, tone: option.tone)
            }
        }
        if json["disabled"].bool == true { locked = json["disabled_reason"].string ?? "" }
        guard toggle || !options.isEmpty else { return nil }
    }

    /// How freely an agent may act, by the name it gives each way, in the reader's language.
    static let modeNames: [String: (name: String, detail: String)] = [
        "Ask": (String(localized: "每次都问"), String(localized: "改文件、运行命令前都先问你")),
        "Accept edits": (String(localized: "改文件不用问"), String(localized: "直接改文件，运行命令前还会问你")),
        "Plan": (String(localized: "只做计划"), String(localized: "只看不动手，先把计划写给你")),
        "Auto": (String(localized: "自动判断"), String(localized: "由模型逐次判断能不能做")),
        "Don't ask": (String(localized: "不问，也不越权"), String(localized: "没有提前允许的操作一律不做")),
        "Bypass": (String(localized: "全部放行"), String(localized: "什么都不问，直接做")),
        "Ask for approval": (String(localized: "每次都问"), String(localized: "改项目外的文件、上网前都先问你")),
        "Approve for me": (String(localized: "自动判断"), String(localized: "只有可能不安全的操作才问你")),
        "Full access": (String(localized: "全部放行"), String(localized: "可以上网、改电脑上的任何文件，不会问你")),
    ]

    /// What is in force, by name.
    var current: String? { toggle ? nil : options.first { chosen.contains($0.id) }?.label }

    /// How freely the agent may act. DSH also gives its preset and its plan switch the role `mode`:
    /// those are not it, and go by their own names.
    var isPermission: Bool { !toggle && !multiple && (role == "permission" || role == "mode" && id == role) }

    /// The setting's name in the reader's language: the agents write theirs in English.
    var name: String {
        switch role {
        case "model": String(localized: "模型")
        case "effort", "thought_level": String(localized: "推理档位")
        case "mode", "permission", "approval_policy", "sandbox": id == role && !toggle ? String(localized: "权限") : label
        case "collaboration": String(localized: "协作方式")
        default: label
        }
    }

    /// The value to send for picking `option` (or flipping the switch).
    func value(picking option: String?) -> JSON {
        if toggle { return .bool(chosen.isEmpty) }
        guard let option else { return .null }
        if multiple { return .array((chosen.contains(option) ? chosen.filter { $0 != option } : chosen + [option]).map(JSON.string)) }
        return .string(option)
    }

    mutating func pick(_ option: String?) {
        if toggle { chosen = chosen.isEmpty ? ["true"] : [] } else if let option {
            chosen = !multiple ? [option] : chosen.contains(option) ? chosen.filter { $0 != option } : chosen + [option]
        }
    }
}

/// A slash command the agent offers.
struct RemoteCommand: Identifiable, Hashable {
    let id: String
    /// Without the slash.
    var name: String
    var detail: String?
    var disabledReason: String?
    /// Runs on its own instead of going out as a message.
    var action: Bool
    /// `none`, `optional`, `required`.
    var arguments: String
    var hint: String?

    init?(_ json: JSON) {
        guard let id = json["id"].string, let name = json["name"].string else { return nil }
        self.id = id
        self.name = name.hasPrefix("/") ? String(name.dropFirst()) : name
        detail = json["description"].string ?? json["title"].string
        if json["disabled"].bool == true { disabledReason = json["disabled_reason"].string ?? String(localized: "这个会话暂时无法使用这条指令") }
        action = json["execution"].string == "action"
        arguments = json["args"]["mode"].string ?? "optional"
        hint = json["args"]["placeholder"].string
    }

    func matches(_ query: String) -> Bool { query.isEmpty || name.lowercased().hasPrefix(query.lowercased()) }
}

/// Something else the agent offers for the session as it stands (Codex: its goal, its terminals).
struct RemoteSessionAction: Identifiable, Hashable {
    let id: String
    let label: String
    /// Takes a few words.
    let writes: Bool
    let initial: String
    let confirm: String?
    let refuses: Bool

    init?(_ json: JSON) {
        // Archiving is in the session's own menu, as for every session.
        guard let id = json["id"].string, id != "archive", json["disabled"].bool != true else { return nil }
        self.id = id
        writes = json["kind"].string == "text_input"
        initial = json["initial_value"].string ?? ""
        confirm = json["confirm"].string
        refuses = json["tone"].string == "danger"
        let given = json["label"].string ?? id
        label = Self.names[given] ?? given
    }

    /// The menu's other rows have one, and a row without stands out of line.
    var icon: String {
        let name = id.lowercased()
        if name.contains("pause"), !name.contains("set") { return "pause.circle" }
        if name.contains("resume") { return "play.circle" }
        if name.contains("clear") { return "xmark.circle" }
        if name.contains("goal") { return "target" }
        if name.contains("terminal") { return "rectangle.stack" }
        return "bolt"
    }

    /// The agents write their labels in English.
    private static let names = [
        "Pause goal": String(localized: "暂停目标"), "Resume goal": String(localized: "恢复目标"), "Clear goal": String(localized: "清除目标"),
        "Edit goal": String(localized: "编辑目标"), "Set goal": String(localized: "设定目标"), "Set paused goal": String(localized: "设定目标（先不开始）"),
        "Show background terminals": String(localized: "查看后台终端"),
    ]
}

/// What a session can do right now, by name: `send`, `steer`, `queue`, `interrupt`, `fork`…
struct RemoteCapabilities: Hashable {
    private var states: [String: State] = [:]
    private struct State: Hashable { let supported: Bool; let available: Bool; let reason: String? }

    init() {}

    init(_ json: JSON) {
        states = json.object.mapValues { State(supported: $0["supported"].bool ?? false, available: $0["available"].bool ?? false, reason: $0["reason"].string) }
    }

    func allows(_ name: String) -> Bool { states[name].map { $0.supported && $0.available } ?? false }
    func supports(_ name: String) -> Bool { states[name]?.supported ?? false }
    func reason(_ name: String) -> String? { states[name]?.reason }
}

/// How full the model's context is, and what the session has used.
struct RemoteUsage: Hashable {
    var used: Int?
    var limit: Int?
    var cost: Double?

    init?(_ json: JSON) {
        used = json["context_used_tokens"].int
        limit = json["context_limit_tokens"].int
        cost = json["cost_usd"].double
        if used == nil, cost == nil { return nil }
    }

    var fraction: Double? {
        guard let used, let limit, limit > 0 else { return nil }
        return min(1, Double(used) / Double(limit))
    }
}

// MARK: Files

/// An entry of a folder on a computer.
struct RemoteFileEntry: Identifiable, Hashable {
    var name: String
    var path: String
    var isDirectory: Bool
    var size: Int?
    var modified: Date?
    var id: String { path }

    init?(_ json: JSON) {
        guard let path = json["path"].string else { return nil }
        self.path = path
        name = json["name"].string ?? RemoteFileLinks.displayName(path)
        isDirectory = json["is_dir"].bool ?? (json["kind"].string == "dir")
        size = json["size_bytes"].int
        modified = RemoteTime.date(json["mtime"])
    }

    /// An SF Symbol for what the name says it is.
    var symbol: String { isDirectory ? "folder.fill" : Self.symbol(for: name) }

    static func symbol(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "md", "markdown", "txt", "rst", "log": return "doc.text"
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "ico": return "photo"
        case "pdf": return "doc.richtext"
        case "mp4", "mov", "m4v", "mkv", "webm", "avi": return "film"
        case "mp3", "m4a", "wav", "aac", "flac", "ogg": return "waveform"
        case "zip", "gz", "tar", "tgz", "xz", "7z", "rar": return "doc.zipper"
        case "json", "yml", "yaml", "toml", "xml", "plist", "lock", "ini", "env": return "curlybraces"
        case "swift", "js", "jsx", "ts", "tsx", "mjs", "cjs", "py", "rb", "go", "rs", "java", "kt", "c", "h", "cc", "cpp", "m", "mm", "cs", "php", "sh", "zsh", "bash", "css", "scss", "html", "vue", "sql":
            return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }
}

/// A file to send along with a message.
struct RemoteUpload: Hashable {
    var name: String
    var mediaType: String
    var data: Data
    /// The library photo or video it was picked from, so the ＋ tray's photo row shows it ticked
    /// while it is in the draft (`RecentPhotos`). Not sent.
    var libraryAsset: String?
}

/// A message sent from here that the conversation has not echoed yet.
struct RemotePendingMessage: Identifiable, Hashable {
    enum Delivery: Hashable { case sending, accepted, uncertain(String) }
    let id: String
    var text: String
    var attachments: [RemoteUpload]
    var delivery = Delivery.sending
}

// MARK: A conversation, kept current

/// A conversation as its computer streams it: a snapshot, then whole records that replace the ones
/// they share an id with. Applying the same event twice changes nothing, so a stream that starts
/// over picks up where it was.
struct RemoteConversation {
    /// What an event changed, as far as anything outside the records follows from it.
    struct Change: OptionSet {
        let rawValue: Int
        static let records = Change(rawValue: 1), session = Change(rawValue: 2), requests = Change(rawValue: 4), slots = Change(rawValue: 8)
        static let all: Change = [.records, .session, .requests, .slots]
    }

    private(set) var session: JSON = .null
    /// `loading`, `ready`, `failed`.
    private(set) var loading = "loading"
    private(set) var problem: String?
    private(set) var epoch = ""
    private(set) var turns: [RemoteTurnRecord] = []
    private(set) var hasOlder = false
    private(set) var queued: [RemoteQueued] = []
    private(set) var requests: [RemoteRequest] = []
    private(set) var slots: [RemoteSlot] = []
    private var stamp = 0

    mutating func apply(_ event: JSON) -> Change {
        switch event["type"].string {
        case "snapshot":
            let snapshot = event["snapshot"]
            session = snapshot["session"]
            read(load: snapshot["load"])
            let fresh = records(snapshot["turns"])
            let more = snapshot["has_more"].bool ?? false
            // The snapshot is the recent end: pages read before it are still good within an epoch.
            if more, snapshot["epoch"].string == epoch, let first = fresh.first?.seq {
                let older = turns.filter { $0.seq < first }
                if older.isEmpty { hasOlder = true }
                turns = older + fresh
            } else {
                turns = fresh
                hasOlder = more
            }
            epoch = snapshot["epoch"].string ?? ""
            queued = snapshot["queued"].array.compactMap(RemoteQueued.init)
            requests = snapshot["interactions"].array.compactMap(RemoteRequest.init)
            slots = snapshot["slots"].array.compactMap(RemoteSlot.init)
            return .all
        case "session_upsert":
            session = event["session"]
            return .session
        case "load_upsert":
            read(load: event["load"])
            return .records
        case "turn_upsert":
            guard event["epoch"].string == epoch, let turn = RemoteTurnRecord(event["turn"], stamp: &stamp) else { return [] }
            if let index = turns.lastIndex(where: { $0.id == turn.id }) { turns[index] = turn } else {
                turns.insert(turn, at: (turns.lastIndex { $0.seq <= turn.seq } ?? -1) + 1)
            }
            return .records
        case "item_upsert":
            stamp += 1
            guard event["epoch"].string == epoch, let index = turns.lastIndex(where: { $0.id == event["turn_id"].string }),
                  let item = RemoteItem(event["item"], stamp: stamp) else { return [] }
            if let place = turns[index].items.lastIndex(where: { $0.id == item.id }) {
                turns[index].items[place] = item
            } else {
                turns[index].items.insert(item, at: (turns[index].items.lastIndex { $0.seq <= item.seq } ?? -1) + 1)
            }
            return .records
        case "queued_upsert":
            queued = event["queued"].array.compactMap(RemoteQueued.init)
            return .records
        case "interactions_upsert":
            requests = event["interactions"].array.compactMap(RemoteRequest.init)
            return .requests
        case "slot_summary_upsert":
            guard let slot = RemoteSlot(event["slot"]) else { return [] }
            if let index = slots.firstIndex(where: { $0.id == slot.id }) { slots[index] = slot } else { slots.append(slot) }
            return .slots
        case "slot_deleted":
            slots.removeAll { $0.id == event["slot_id"].string }
            return .slots
        case "slot_snapshot":
            // A subagent's own timeline, followed by itself.
            let snapshot = event["snapshot"]
            epoch = snapshot["epoch"].string ?? ""
            turns = records(snapshot["turns"])
            hasOlder = snapshot["has_more"].bool ?? false
            slots = RemoteSlot(snapshot["slot"]).map { [$0] } ?? []
            loading = "ready"
            return .all
        default:
            return []
        }
    }

    /// An earlier page. False when it is of another epoch: the history was rewritten meanwhile.
    mutating func prepend(_ slice: JSON) -> Bool {
        guard slice["epoch"].string == epoch else { return false }
        let known = Set(turns.map(\.id))
        turns = records(slice["turns"]).filter { !known.contains($0.id) } + turns
        hasOlder = slice["has_more"].bool ?? false
        return true
    }

    /// Keeps the recent end only.
    mutating func trim(to count: Int) {
        guard turns.count > count else { return }
        turns.removeFirst(turns.count - count)
        hasOlder = true
    }

    private mutating func read(load: JSON) {
        loading = load["state"].string ?? "ready"
        problem = loading == "failed" ? load["error"]["message"].string ?? "" : nil
    }

    private mutating func records(_ json: JSON) -> [RemoteTurnRecord] {
        var turns: [RemoteTurnRecord] = []
        for value in json.array { if let turn = RemoteTurnRecord(value, stamp: &stamp) { turns.append(turn) } }
        return turns.sorted { $0.seq < $1.seq }
    }
}
