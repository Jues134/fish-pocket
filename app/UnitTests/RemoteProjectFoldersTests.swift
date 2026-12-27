import Foundation

// Which project a session on a computer is listed under (`Remote/RemoteProjectFolders.swift`,
// `RemoteProject.listed`): worktrees under their repository, temporary folders under none, as
// Agents Anywhere's own apps list them. And the times on the list, read by hand
// (`RemoteTime.quick`). Run with `scripts/test-swift-units.sh`.

// What the files built with it need of the app, and nothing more.
enum LinkTarget { static func lines(_ text: String?) -> ClosedRange<Int>? { nil } }

@main
enum RemoteProjectFoldersTests {
    static func main() {
        var failures = 0
        func expect<T: Equatable>(_ value: T, _ wanted: T, _ what: String) {
            if value == wanted { print("ok   \(what)") } else { failures += 1; print("FAIL \(what):\n\(value)\n≠\n\(wanted)") }
        }
        typealias F = RemoteProjectFolders

        // Worktrees fold back to their repository.
        expect(F.fold("/Users/a/code/shop/.claude/worktrees/brave-cat"), "/Users/a/code/shop", "a Claude Code worktree")
        expect(F.fold("/Users/a/code/shop/.orca/worktrees/x/app/src/"), "/Users/a/code/shop", "a folder inside another tool's worktree")
        expect(F.fold("/Users/a/code/shop/"), "/Users/a/code/shop", "a trailing slash")
        expect(F.fold("/Users/a/code/worktrees/shop"), "/Users/a/code/worktrees/shop", "a folder named worktrees is no worktree")
        expect(F.fold("C:\\code\\shop\\.claude\\worktrees\\x"), "C:\\code\\shop", "a Windows worktree")
        expect(F.fold("/private/tmp/x"), "/private/tmp/x", "a folder that is no worktree stays as written")
        expect(F.isWorktree("/Users/a/shop/.claude/worktrees/x"), true, "is a worktree")
        expect(F.isWorktree("/Users/a/shop"), false, "is no worktree")

        // Projects, and folders that are none.
        expect(F.project(of: "/Users/a/code/shop/.claude/worktrees/x", agent: "claude-code"), "/Users/a/code/shop", "a worktree session is the repository's")
        expect(F.project(of: "/tmp/scratch", agent: "codex"), nil, "the system's temporary folder")
        expect(F.project(of: "/private/var/folders/ab/T/x", agent: nil), nil, "macOS's temporary folders")
        expect(F.project(of: "/Users/a/.agents-anywhere/workspaces/2026-12-21/ab12cd34", agent: "codex"), nil, "Agents Anywhere's folder for sessions without a project")
        expect(F.project(of: "/Users/a/Documents/Codex/2026-12-21", agent: "codex"), nil, "Codex's own default folder")
        expect(F.project(of: "/Users/a/Documents/Codex/2026-12-21", agent: "claude-code"), "/Users/a/Documents/Codex/2026-12-21", "another agent's default folder, for a session of this one")
        expect(F.project(of: "/Users/a/.codex/worktrees/1a2b/shop", agent: "codex"), nil, "a Codex worktree is in Codex's own folder")
        expect(F.project(of: "/srv/runs/7", agent: "codex", rules: .init(scratch: "/srv/runs")), nil, "the computer's own folder for them")
        expect(F.project(of: "/tmp/kept", agent: "codex", rules: .init(chosen: ["/tmp/kept"])), "/tmp/kept", "made a project on purpose")
        expect(F.project(of: "", agent: "codex"), nil, "no folder")

        // Names.
        expect(F.name(of: "/Users/a"), String(localized: "主目录"), "the home folder")
        expect(F.name(of: "/Users/a/code/shop/"), "shop", "the last folder")

        // A computer's records.
        let records: [JSON] = [
            ["cwd": "/Users/a/code/shop", "name": "Shop", "updated_at": "2026-12-01T00:00:00Z"],
            ["cwd": "/Users/a/code/shop/.claude/worktrees/x", "name": "x"],
            ["cwd": "/Users/a/code/site/.claude/worktrees/y", "name": "y", "pinned": true],
            ["cwd": "/tmp/t", "name": "t"],
            ["cwd": "/tmp/kept", "name": "kept", "manual": true],
            ["cwd": "/Users/a/old", "name": "old", "archived": true],
        ]
        let (projects, rules) = RemoteProject.listed(records, on: "mac", scratch: nil)
        expect(projects.map(\.path), ["/Users/a/code/shop", "/Users/a/code/site", "/tmp/kept"], "worktrees fold, temporary and hidden folders go")
        expect(projects.map(\.name), ["Shop", "site", "kept"], "a folded record does not name its repository")
        expect(projects.first { $0.path == "/Users/a/code/site" }?.pinned, true, "a pinned worktree pins its repository")
        expect(rules.chosen.contains("/Users/a/code/site"), true, "a pinned worktree's repository is chosen")

        // A session's own folder stays its own: only the list groups it.
        let session = RemoteSession(["id": "claude-code:1", "cwd": "/Users/a/code/shop/.claude/worktrees/x"], on: "mac", online: true)
        expect(session?.cwd, "/Users/a/code/shop/.claude/worktrees/x", "the session keeps its folder")
        expect(session?.projectId, RemoteProject.id(of: "/Users/a/code/shop", on: "mac"), "and is listed under the repository")

        // Times, read by hand as the formatter reads them (`RemoteTime.quick`).
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        for text in ["2026-12-21T11:36:21.123Z", "2026-02-28T23:59:59.5+08:00", "1999-12-31T00:00:00.000-05:30", "2024-02-29T12:00:00.987654Z"] {
            let quick = RemoteTime.quick(text)?.timeIntervalSince1970 ?? .nan
            let wanted = formatter.date(from: text)!.timeIntervalSince1970
            expect(abs(quick - wanted) < 0.001, true, "the time \(text)")
        }
        expect(RemoteTime.quick("2026-12-21T11:36:21Z")?.timeIntervalSince1970, plain.date(from: "2026-12-21T11:36:21Z")?.timeIntervalSince1970, "a time without fractions")
        expect(RemoteTime.quick("2026-12-21 11:36:21Z"), nil, "another way of writing it is left to the formatter")
        expect(RemoteTime.date("2026-13-01T00:00:00Z"), nil, "no thirteenth month")

        if failures > 0 {
            print("\(failures) failed")
            exit(1)
        }
    }
}
