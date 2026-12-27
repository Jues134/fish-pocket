import Foundation

// A conversation on a computer (`Remote/RemoteModels.swift`, `Remote/RemoteTimeline.swift`): what its
// stream says, kept current, and the rows it is drawn as. Run with `scripts/test-swift-units.sh`.

// What the rows are filled with, without the rest of `Models/Timeline.swift` and the views behind it.
struct ToolCall: Hashable {
    let id: String, name: String
    var arguments: JSON
    var rawArguments: String
    var result: String?
    var isError = false
    var errorCode: String?
    var meta: JSON = .null
    var historyComplete = true
}
enum AssistantBlock: Hashable {
    case text(id: String, text: String), reasoning(id: String, text: String), tool(ToolCall)
}
enum LinkTarget { static func lines(_ text: String?) -> ClosedRange<Int>? { nil } }

private func json(_ text: String) -> JSON { try! JSONDecoder().decode(JSON.self, from: Data(text.utf8)) }

@main
enum RemoteConversationTests {
    static func main() {
        var failures = 0
        func expect<T: Equatable>(_ value: T, _ wanted: T, _ what: String) {
            if value == wanted { print("ok   \(what)") } else { failures += 1; print("FAIL \(what): \(value) ≠ \(wanted)") }
        }
        /// Rows in a line each: who says what, and how it stands.
        func shape(_ rows: [RemoteRow]) -> [String] {
            rows.map { row in
                switch row {
                case .user(_, let text, let files, let state): "user \(text)\(files.isEmpty ? "" : " +\(files.count)") \(state)"
                case .turn(let turn):
                    "turn " + turn.blocks.map { block in
                        switch block {
                        case .text(_, let text): text
                        case .reasoning: "(thinking)"
                        case .tool(let call): "[\(call.name)\(call.result == nil ? "…" : "")\(call.isError ? "!" : "")]"
                        }
                    }.joined(separator: " ") + (turn.inProgress ? " …" : "") + (turn.closed.map { " <\($0)>" } ?? "")
                case .notice(_, let text, let isError): "notice \(text)\(isError ? "!" : "")"
                case .file(_, let path): "file \(path)"
                }
            }
        }

        var conversation = RemoteConversation(), builder = RemoteTimelineBuilder()
        _ = conversation.apply(json("""
        {"type":"snapshot","snapshot":{"session":{"id":"codex:1","title":"Fix"},"load":{"state":"ready"},"epoch":"e1","has_more":true,
         "turns":[{"id":"t2","seq":2,"status":"completed","started_at":"2026-12-20T08:00:00Z","ended_at":"2026-12-20T08:01:00Z","items":[
            {"id":"i2","seq":2,"type":"message","parts":[{"type":"text","text":"Done."}]},
            {"id":"i1","seq":1,"type":"user","client_msg_id":"m1","parts":[{"type":"text","text":"Fix it"},{"type":"attachment","path":"/w/a.png","name":"a.png","media_type":"image/png"}]}]}],
         "queued":[],"interactions":[],"slots":[]}}
        """))
        expect(shape(builder.rows(conversation)), ["user Fix it +1 sent", "turn Done."], "a snapshot, its records in order")
        expect(conversation.hasOlder, true, "there is more before it")

        // A turn as it goes: a tool runs, the user says something into it, the reply grows.
        for event in [
            #"{"type":"turn_upsert","epoch":"e1","turn":{"id":"t3","seq":3,"status":"running","started_at":"2026-12-20T08:02:00Z","items":[]}}"#,
            #"{"type":"item_upsert","epoch":"e1","turn_id":"t3","item":{"id":"j1","seq":1,"type":"user","client_msg_id":"m2","parts":[{"type":"text","text":"And test"}]}}"#,
            #"{"type":"item_upsert","epoch":"e1","turn_id":"t3","item":{"id":"j2","seq":2,"type":"tool","kind":"execute","status":"in_progress","title":"npm test","input":{"command":["npm","test"]}}}"#,
            #"{"type":"item_upsert","epoch":"e1","turn_id":"t3","item":{"id":"j3","seq":3,"type":"user","client_msg_id":"m3","parts":[{"type":"text","text":"Only unit"}]}}"#,
            #"{"type":"item_upsert","epoch":"e1","turn_id":"t3","item":{"id":"j4","seq":4,"type":"message","parts":[{"type":"text","text":"Run"}]}}"#,
        ] { _ = conversation.apply(json(event)) }
        expect(shape(builder.rows(conversation)).suffix(4), ["user And test sent", "turn [bash…]", "user Only unit steered", "turn Run …"], "steering splits the turn")
        _ = conversation.apply(json(#"{"type":"item_upsert","epoch":"e1","turn_id":"t3","item":{"id":"j2","seq":2,"type":"tool","kind":"execute","status":"failed","title":"npm test","input":{"command":"npm test"},"output":{"stdout":"1 failed","exit_code":1}}}"#))
        _ = conversation.apply(json(#"{"type":"item_upsert","epoch":"e1","turn_id":"t3","item":{"id":"j4","seq":4,"type":"message","parts":[{"type":"text","text":"Running"}]}}"#))
        expect(shape(builder.rows(conversation)).suffix(3), ["turn [bash!]", "user Only unit steered", "turn Running …"], "records are replaced whole")
        expect(conversation.apply(json(#"{"type":"item_upsert","epoch":"e0","turn_id":"t3","item":{"id":"x","seq":9,"type":"message"}}"#)).isEmpty, true, "another epoch's record")

        // Waiting and on-the-way messages sit at the end, each once.
        _ = conversation.apply(json(#"{"type":"queued_upsert","queued":[{"id":"q1","client_msg_id":"m4","parts":[{"type":"text","text":"Then push"}]}]}"#))
        let pending = [RemotePendingMessage(id: "m3", text: "Only unit", attachments: []), RemotePendingMessage(id: "m4", text: "Then push", attachments: []),
                       RemotePendingMessage(id: "m5", text: "Hello", attachments: [])]
        expect(shape(builder.rows(conversation, pending: pending)).suffix(2), ["user Then push queued", "user Hello sending"], "queued, then on its way")

        // Stopped, and failed.
        _ = conversation.apply(json(#"{"type":"turn_upsert","epoch":"e1","turn":{"id":"t3","seq":3,"status":"interrupted","items":[{"id":"j4","seq":4,"type":"message","parts":[{"type":"text","text":"Running"}]}]}}"#))
        _ = conversation.apply(json(#"{"type":"queued_upsert","queued":[]}"#))
        _ = conversation.apply(json(#"{"type":"turn_upsert","epoch":"e1","turn":{"id":"t4","seq":4,"status":"error","error":{"message":"No credit"},"items":[]}}"#))
        expect(shape(builder.rows(conversation)).suffix(2), ["turn Running <interrupted>", "notice No credit!"], "stopped and failed turns")

        // Earlier pages, and a stream that starts over within the same epoch.
        expect(conversation.prepend(json(#"{"epoch":"e1","has_more":false,"turns":[{"id":"t1","seq":1,"status":"completed","items":[]}]}"#)), true, "an earlier page")
        expect(conversation.prepend(json(#"{"epoch":"e2","turns":[]}"#)), false, "an earlier page of a rewritten history")
        _ = conversation.apply(json(#"{"type":"snapshot","snapshot":{"session":{"id":"codex:1"},"load":{"state":"ready"},"epoch":"e1","has_more":true,"turns":[{"id":"t4","seq":4,"status":"completed","items":[]}]}}"#))
        expect(conversation.turns.map(\.id), ["t1", "t2", "t3", "t4"], "what was read before it stays")
        expect(conversation.hasOlder, false, "and its beginning is still known")
        _ = conversation.apply(json(#"{"type":"snapshot","snapshot":{"session":{"id":"codex:1"},"load":{"state":"ready"},"epoch":"e2","has_more":false,"turns":[{"id":"n1","seq":1,"status":"completed","items":[]}]}}"#))
        expect(conversation.turns.map(\.id), ["n1"], "a rewritten history replaces all")

        // A subagent: the row it has, and its own timeline.
        _ = conversation.apply(json("""
        {"type":"snapshot","snapshot":{"session":{},"load":{"state":"ready"},"epoch":"e3","has_more":false,
         "turns":[{"id":"t","seq":1,"status":"running","items":[{"id":"call","seq":1,"type":"tool","kind":"other","status":"in_progress","title":"Task","input":{"prompt":"look"}}]}],
         "slots":[{"id":"s1","kind":"timeline","role":"subagent","title":"Look around","status":"running","parent_item_id":"call","updated_at":"1"}]}}
        """))
        guard case .turn(let turn)? = builder.rows(conversation).first, case .tool(let call)? = turn.blocks.first else { print("FAIL subagent row"); exit(1) }
        expect([call.name, call.arguments["description"].string ?? "", call.meta["remoteSlot"].string ?? "", call.result ?? "running"],
               ["subagent", "Look around", "s1", "running"], "a subagent's row")

        // Files changed, as before and after or as a patch.
        func tool(_ text: String) -> [ToolCall] { RemoteTimelineBuilder.toolCalls(RemoteItem(json(text), stamp: 1)!, over: true, stopped: false) }
        let edit = tool(#"{"id":"e","type":"tool","kind":"edit","status":"completed","diffs":[{"path":"a.txt","old_text":"","new_text":"@@ -1,2 +1,2 @@\n one\n-two\n+2"},{"path":"b.txt","old_text":"","new_text":"new"}]}"#)
        expect(edit.map(\.name), ["edit", "write"], "a call per file")
        expect(edit[0].arguments["old_string"].string, "one\ntwo", "what a patch took away")
        expect(edit[0].arguments["new_string"].string, "one\n2", "and what it put there")
        expect(tool(#"{"id":"r","type":"tool","kind":"read","status":"completed","locations":[{"path":"/w/a"}]}"#).first?.arguments["file_path"].string, "/w/a", "a file read")
        expect(tool(#"{"id":"m","type":"tool","kind":"mcp","status":"completed","title":"github: list_issues","input":{"q":1}}"#).first?.name, "mcp__github__list_issues", "an MCP tool")

        // Requests.
        let approval = RemoteRequest(json("""
        {"id":"p1","role":"permission","blocking":true,"title":"Run npm test","actions":[{"id":"allow","kind":"button","label":"Allow"},
         {"id":"allow_always","kind":"button","label":"Always"},{"id":"deny","kind":"button","label":"Deny","tone":"danger"},{"id":"feedback","kind":"text_input","label":"Tell it"}]}
        """))!
        expect(approval.quickAnswers.map { [$0.allow, $0.refuse] }, ["allow", "deny"], "one tap answers, this once only")
        let plan = RemoteRequest(json(#"{"id":"p2","role":"plan_approval","slot_id":"d","title":"","summary":"1. …","actions":[{"id":"approve","kind":"button","label":"Go"},{"id":"revise","kind":"text_input","label":"Revise"}]}"#))!
        expect(plan.isPlan && plan.quickAnswers == nil, true, "a plan is read before it is agreed to")
        let question = RemoteRequest(json("""
        {"id":"q","role":"question","title":"Which?","actions":[{"id":"submit","kind":"form","label":"Submit","fields":[{"id":"f","label":"Which?","required":true,
         "input":{"type":"multi_select","allow_custom":true,"options":[{"value":"a","label":"A"}]}}]},{"id":"decline","kind":"button","label":"Skip"},{"id":"go","kind":"open_url","url":"javascript:alert(1)","label":"x"}]}
        """))!
        expect(question.actions.map(\.id), ["submit", "decline"], "a link that is no web page is left out")
        if case .form(let fields, _) = question.actions[0].kind { expect(fields[0].input, .choice([.init(id: "a", label: "A", detail: nil)], multiple: true, custom: true), "a question's choices") }

        // What is agreed to shows even where its call is in another timeline, a subagent's.
        let blind = RemoteRequest(json(#"{"id":"p3","role":"permission","title":"Claude wants to use Bash","item_id":"x","slot_id":"s1","actions":[],"ext":{"claude/tool":"Bash","claude/input":{"command":"rm -rf build"}}}"#))!
        expect(blind.subject.flatMap { RemoteTimelineBuilder.toolCalls($0, over: false, stopped: false).first?.arguments["command"].string }, "rm -rf build", "the command asked about")
        let acp = RemoteRequest(json("""
        {"id":"p4","role":"permission","title":"Edit","actions":[{"id":"o1","kind":"button","label":"Always","tone":"warning"},{"id":"o2","kind":"button","label":"Once","tone":"accent"},{"id":"o3","kind":"button","label":"No","tone":"danger"}],
         "ext":{"acp/tool_call":{"toolCallId":"t","title":"Edit a","kind":"edit","content":[{"type":"diff","path":"/w/a","oldText":"1","newText":"2"}]}}}
        """))!
        expect(acp.subject.flatMap { RemoteTimelineBuilder.toolCalls($0, over: false, stopped: false).first?.arguments["new_string"].string }, "2", "the change asked about")
        expect(acp.quickAnswers.map { [$0.allow, $0.refuse] }, ["o2", "o3"], "yes to this once, whatever the choices are called")

        // Settings.
        var model = RemoteSelection(json(#"{"id":"model","role":"model","kind":"single","label":"Model","value":"a","options":[{"value":"a","label":"A"},{"value":"b","label":"B"}]}"#))!
        expect(model.value(picking: "b"), "b", "a choice")
        model.pick("b")
        expect(model.current, "B", "the choice in force")
        let fast = RemoteSelection(json(#"{"id":"fast","kind":"toggle","label":"Fast","value":false}"#))!
        expect(fast.value(picking: nil), true, "a switch flips")
        // As DSH sends them, and as Claude Code does.
        let dsh = [
            #"{"id":"permission","role":"permission","kind":"single","label":"Access","value":"r","options":[{"value":"r","label":"Read"}]}"#,
            #"{"id":"agent_preset","role":"mode","kind":"single","label":"Agent preset","value":"s","options":[{"value":"s","label":"Standard"}]}"#,
            #"{"id":"plan_mode","role":"mode","kind":"toggle","label":"Plan mode","value":false}"#,
        ].map { RemoteSelection(json($0))! }
        expect(dsh.map(\.isPermission), [true, false, false], "a preset and a plan switch are not the permission")
        expect(dsh.map(\.name), [String(localized: "权限"), "Agent preset", "Plan mode"], "each by its own name")
        let claude = RemoteSelection(json(#"{"id":"mode","role":"mode","kind":"single","label":"Mode","value":"a","options":[{"value":"a","label":"Ask"}]}"#))!
        expect([claude.isPermission ? "permission" : "", claude.name], ["permission", String(localized: "权限")], "the setting others call their mode")

        // Sessions and paths.
        let session = RemoteSession(json(#"{"id":"codex:1","agent":{"id":"codex"},"cwd":"/w/app/","status":"idle","ext":{"aa/pending_interactions":[{"id":"p","blocking":true}]}}"#), on: "dev", online: true)!
        expect([session.id, session.projectId ?? "", session.agentTag], ["dev~codex:1", "dev~/w/app", "Codex"], "ids carry the computer")
        expect(session.waiting && session.needsAttention, true, "waiting while the agent rests")
        expect(RemoteId.split("dev~a~b").own, "a~b", "split at the first mark")
        expect(RemoteFileLinks.resolve("./src/a.ts", root: "/w/app"), "/w/app/src/a.ts", "a relative path")
        expect(RemoteFileLinks.resolve("~/a", root: "/w/app"), "~/a", "one from the home folder")
        expect(RemoteFileLinks.resolve("src\\a.ts", root: "C:\\w"), "C:\\w\\src\\a.ts", "one on Windows")

        if failures > 0 { print("\(failures) failed"); exit(1) }
    }
}
