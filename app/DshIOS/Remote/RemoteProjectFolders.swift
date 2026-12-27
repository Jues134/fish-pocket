import Foundation

/// Which project a folder on a computer belongs to in the list, grouped the way Agents
/// Anywhere's own apps group theirs, so a computer reads the same here as there:
/// - an agent's worktree (`<repo>/.claude/worktrees/<name>`, or another tool's
///   `<repo>/.<tool>/worktrees/<name>`) is a checkout of its repository: its sessions are the
///   repository's, not a project each;
/// - a temporary folder (the system's, the one Agents Anywhere starts sessions without a project
///   in, an agent's own default folder) is no project: its sessions are 未分组;
/// - unless the user made the folder a project on purpose (pinned it, or added it).
enum RemoteProjectFolders {
    /// What a computer says about its folders that changes the grouping.
    struct Rules: Hashable, Sendable {
        /// Folders made projects on purpose, as listed and as folded.
        var chosen: Set<String> = []
        /// Where the computer starts sessions that have no project (`scratch_root`).
        var scratch: String?
    }

    /// The project a session in `path` is grouped under; nil when it has none (temporary).
    static func project(of path: String?, agent: String?, rules: Rules = Rules()) -> String? {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let project = fold(raw)
        guard !project.isEmpty else { return nil }
        if rules.chosen.contains(raw) || rules.chosen.contains(project) { return project }
        // Each path is made comparable once; the folders it is compared with already are.
        let here = Folder(raw)
        let scratch = rules.scratch.flatMap { $0.isEmpty ? nil : Folder($0) }
        if isTemporary(here) || isScratch(here, agent: agent, root: scratch) { return nil }
        if project != raw {
            let repository = Folder(project)
            if isTemporary(repository) || isScratch(repository, agent: agent, root: scratch) { return nil }
        }
        return project
    }

    /// `path` with a worktree folded back to its repository, and no separators at the end.
    static func fold(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let plain = unprivate(trimEnd(collapse(trimmed)))
        let repository = repository(of: plain)
        if hasDrive(trimmed) {
            // Windows keeps its own separators, and a capital drive letter.
            let parent = repository.map(String.init) ?? plain
            let tail = String(parent.dropFirst(2)).replacingOccurrences(of: "/", with: "\\")
            return parent.prefix(1).uppercased() + ":" + (tail.isEmpty ? "\\" : tail)
        }
        if let repository { return String(repository) }
        if trimmed == "/" { return trimmed }
        return trimEnd(trimmed)
    }

    /// `path` is in an agent's worktree.
    static func isWorktree(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && repository(of: slashed(trimmed)) != nil
    }

    /// The user's home folder (`/Users/<name>`, `/home/<name>`, `C:\Users\<name>`, `~`).
    static func isHome(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && tilde(slashed(trimmed)) == "~"
    }

    /// How a project's folder is named in the list: its last folder; the home folder 主目录.
    static func name(of path: String) -> String {
        if isHome(path) { return String(localized: "主目录") }
        let trimmed = trimEnd(path.trimmingCharacters(in: .whitespacesAndNewlines))
        return trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? trimmed
    }

    /// The same folder, however its separators lean.
    static func same(_ a: String, _ b: String) -> Bool { slashed(a) == slashed(b) }

    // MARK: The kinds of folder

    /// A path as the rules compare it: `slashed`, and that from the home folder (`~/…`).
    private struct Folder {
        let plain: String
        let home: String

        init(_ raw: String) {
            plain = RemoteProjectFolders.slashed(raw)
            home = RemoteProjectFolders.tilde(plain)
        }
    }

    /// The system's temporary folders, and an empty or root folder: never a project.
    private static func isTemporary(_ folder: Folder) -> Bool {
        let path = folder.plain
        if path.isEmpty || path == "/" { return true }
        if under(path, "/tmp") || under(path, "/var/tmp") || under(path, "/var/folders") { return true }
        // Windows: %TEMP% under the user's AppData (a Windows path is in lower case by now).
        return hasDrive(path) && contains(path, "/appdata/local/temp", asFolder: true)
    }

    /// Where sessions without a project are started: the computer's own folder for them, and the
    /// default folder of the agent the session is with (of any agent, for a folder no session names).
    private static func isScratch(_ folder: Folder, agent: String?, root: Folder?) -> Bool {
        if folder.plain.isEmpty { return true }
        if let root, within(folder, root) { return true }
        if within(folder, workspaces) { return true }
        if contains(folder.plain, "/connector-v3/workspaces", asFolder: true) { return true }
        if let agent, !agent.isEmpty {
            return (agentFolders[agent.lowercased()] ?? []).contains { within(folder, $0) }
        }
        return everyAgentFolder.contains { within(folder, $0) }
    }

    private static let workspaces = Folder("~/.agents-anywhere/workspaces")

    /// The folders each agent starts a session in when it is given none.
    private static let agentFolders: [String: [Folder]] = [
        "claude": ["~/Documents/Claude", "~/.claude"],
        "claude-code": ["~/Documents/Claude", "~/.claude"],
        "codex": ["~/Documents/Codex", "~/.codex"],
        "antigravity": ["~/Documents/antigravity", "~/.gemini/antigravity"],
        "pi": ["~/.pi"],
        "omp": ["~/.omp"],
        "amp": ["~/.amp"],
        "auggie": ["~/.augment"],
        "copilot": ["~/.copilot"],
        "cursor": ["~/.cursor"],
        "opencode": ["~/.opencode"],
        "qwen": ["~/.qwen"],
        "kimi": ["~/.kimi-code"],
        "minimax": ["~/.minimax"],
        "goose": ["~/.config/goose"],
        "kilo": ["~/.kilocode"],
        "qoder": ["~/.qoder"],
        "codebuddy": ["~/.codebuddy"],
        "workbuddy": ["~/WorkBuddy", "~/.workbuddy", "~/.agents-anywhere/workbuddy-placeholder"],
    ].mapValues { $0.map(Folder.init) }

    private static let everyAgentFolder: [Folder] = agentFolders.values.flatMap { $0 }

    // MARK: Paths

    /// The repository a worktree path is a checkout of: what comes before its last
    /// `/.<tool>/worktrees/<name>`. `plain` has `/` for separators. Read byte by byte: a list of
    /// thousands of sessions asks this of every one.
    private static func repository(of plain: String) -> Substring? {
        let bytes = Array(plain.utf8)
        let marker = Array("/worktrees/".utf8)
        let slash = UInt8(ascii: "/"), dot = UInt8(ascii: ".")
        guard bytes.count > marker.count else { return nil }
        func lower(_ byte: UInt8) -> UInt8 { byte >= 65 && byte <= 90 ? byte + 32 : byte }
        func toolLetter(_ byte: UInt8) -> Bool {
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || byte == UInt8(ascii: "-")
        }
        for start in stride(from: bytes.count - marker.count, through: 0, by: -1) {
            guard (0..<marker.count).allSatisfy({ lower(bytes[start + $0]) == marker[$0] }) else { continue }
            // A name after it, and `/.<tool>` before it.
            let after = start + marker.count
            guard after < bytes.count, bytes[after] != slash else { continue }
            guard let cut = bytes[..<start].lastIndex(of: slash), start - cut > 2, bytes[cut + 1] == dot,
                  bytes[(cut + 2)..<start].allSatisfy(toolLetter) else { continue }
            guard cut > 0 else { return nil }
            return plain[..<plain.utf8.index(plain.utf8.startIndex, offsetBy: cut)]
        }
        return nil
    }

    /// `parent` holds `target` (or is it). A parent written from the home folder (`~/…`) holds
    /// the same folder under any user's home; the home folder itself and `/` hold nothing here.
    private static func within(_ target: Folder, _ parent: Folder) -> Bool {
        guard !target.plain.isEmpty, !parent.plain.isEmpty, parent.plain != "/", parent.home != "~" else { return false }
        if parent.plain.hasPrefix("~/") { return under(target.home, parent.home) }
        if under(target.plain, parent.plain) { return true }
        return target.home.hasPrefix("~/") && parent.home.hasPrefix("~/") && under(target.home, parent.home)
    }

    /// Separators as single `/`s, none at the end; `/private/tmp` and `/private/var` as macOS
    /// links them; a Windows path in lower case.
    private static func slashed(_ raw: String) -> String {
        let path = unprivate(trimEnd(collapse(raw.trimmingCharacters(in: .whitespacesAndNewlines))))
        return hasDrive(path) ? path.lowercased() : path
    }

    /// `path` is `folder` or inside it.
    private static func under(_ path: String, _ folder: String) -> Bool {
        guard path.utf8.starts(with: folder.utf8) else { return false }
        let rest = path.utf8.dropFirst(folder.utf8.count)
        return rest.isEmpty || rest.first == UInt8(ascii: "/")
    }

    /// `part` is somewhere in `path`; `asFolder`: ending there or at a `/`.
    private static func contains(_ path: String, _ part: String, asFolder: Bool) -> Bool {
        let hay = Array(path.utf8), needle = Array(part.utf8)
        guard !needle.isEmpty, hay.count >= needle.count else { return false }
        search: for start in 0...(hay.count - needle.count) {
            for k in 0..<needle.count where hay[start + k] != needle[k] { continue search }
            let end = start + needle.count
            if !asFolder || end == hay.count || hay[end] == UInt8(ascii: "/") { return true }
        }
        return false
    }

    /// The home folder at the start of a `slashed` path as `~`.
    private static func tilde(_ path: String) -> String {
        // A Windows path is in lower case by now.
        let tops = hasDrive(path) ? [String(path.prefix(2)) + "/users/"] : ["/Users/", "/home/"]
        for top in tops where path.utf8.starts(with: top.utf8) {
            let rest = path.dropFirst(top.count)
            guard let first = rest.first, first != "/" else { return path }
            guard let next = rest.firstIndex(of: "/") else { return "~" }
            return "~" + rest[next...]
        }
        return path
    }

    private static func collapse(_ raw: String) -> String {
        // Most paths have nothing to collapse.
        var plain = true, previous: UInt8 = 0
        for byte in raw.utf8 {
            if byte == UInt8(ascii: "\\") || (byte == UInt8(ascii: "/") && previous == byte) { plain = false; break }
            previous = byte
        }
        if plain { return raw }
        var out = ""
        var separated = false
        for character in raw {
            if character == "/" || character == "\\" {
                if !separated { out.append("/") }
                separated = true
            } else {
                out.append(character)
                separated = false
            }
        }
        return out
    }

    private static func trimEnd(_ raw: String) -> String {
        var path = raw
        while path.utf8.count > 1, path.utf8.last == UInt8(ascii: "/") || path.utf8.last == UInt8(ascii: "\\") { path.removeLast() }
        return path
    }

    private static func unprivate(_ path: String) -> String {
        for top in ["/private/tmp", "/private/var"] where under(path, top) {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    /// Starts with a Windows drive: `C:`, `C:\…`, `C:/…`.
    private static func hasDrive(_ path: String) -> Bool {
        let head = Array(path.prefix(3))
        guard head.count >= 2, head[0].isASCII, head[0].isLetter, head[1] == ":" else { return false }
        return head.count == 2 || head[2] == "/" || head[2] == "\\"
    }
}
