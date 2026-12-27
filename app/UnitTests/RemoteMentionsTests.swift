import Foundation

// What an `@` in a message to a computer's agent becomes on the way there and back
// (`Remote/RemoteMentions.swift`), and the mark a model service kept with the account carries
// (`Remote/RemoteServiceRecord.swift`). The form is Agents Anywhere's: its apps read what this one
// writes, so it has to come out the same. Run with `scripts/test-swift-units.sh`.

@main
enum RemoteMentionsTests {
    static func main() {
        var failures = 0
        func expect<T: Equatable>(_ value: T, _ wanted: T, _ what: String) {
            if value == wanted { print("ok   \(what)") } else { failures += 1; print("FAIL \(what):\n\(value)\n≠\n\(wanted)") }
        }

        // What is being typed.
        expect(RemoteMentions.query(in: "看一下 @登"), "登", "a query after a space")
        expect(RemoteMentions.query(in: "请参考@"), "", "an @ right after Chinese words")
        expect(RemoteMentions.query(in: "me@example"), nil, "an email address")
        expect(RemoteMentions.query(in: "@登录 接着"), nil, "words after it")
        expect(RemoteMentions.query(in: "没有"), nil, "no @")

        let session = RemoteMention(target: .session(id: "codex:abc-1", agent: "codex", agentName: "Codex", cwd: "/srv/shop"), label: "修复登录", deviceId: "mac", deviceName: "书房")
        let project = RemoteMention(target: .project(cwd: "C:\\code\\My Shop"), label: "My Shop", deviceId: "win", deviceName: "Laptop")
        let file = RemoteMention(target: .file(path: "/srv/shop/a]b.md", folder: false), label: "a]b.md", deviceId: "mac", deviceName: "书房")
        let device = RemoteMention(target: .device(platform: "windows", online: true), label: "Laptop", deviceId: "win", deviceName: "Laptop", encrypted: true)

        // In the draft.
        expect(RemoteMentions.fill("看一下 @登", with: session), "看一下 @修复登录 ", "a pick takes the query's place")
        expect(RemoteMentions.present([session, project], in: "只说 @My Shop 的事").map(\.id), [project.id], "words deleted take the mention with them")
        let app = RemoteMention(target: .project(cwd: "/a"), label: "App", deviceId: "mac", deviceName: "书房"), settings = RemoteMention(target: .project(cwd: "/b"), label: "App 设置", deviceId: "mac", deviceName: "书房")
        expect(RemoteMentions.present([app, settings], in: "改 @App 设置"), [settings], "the longer name wins")

        // What is sent.
        let sent = RemoteMentions.compile("把 @修复登录 的做法用到 @My Shop，再看 @a]b.md，最后回 @修复登录", [session, project, file], here: "mac", chinese: true)
        expect(sent, """
        把 @[修复登录](#r1) 的做法用到 @[My Shop](#r2)，再看 @[a\\]b.md](#r3)，最后回 @[修复登录](#r1)

        <aa-refs>
        <!-- 引用资源：通过 orches CLI 访问或协同（先运行 orches status 检查环境；多行发送请用管道/heredoc 传入 -，重试时复用输出的 client_msg_id 防重） -->
        <ref id="r1" kind="session" label="修复登录" device="mac" device_name="书房" session="codex:abc-1" agent="codex" agent_name="Codex" cwd="/srv/shop">orches sessions read mac codex:abc-1 --max-turns 6 | orches sessions send mac codex:abc-1 - --delivery auto --wait</ref>
        <ref id="r2" kind="project" label="My Shop" device="win" device_name="Laptop" cwd="C:\\code\\My Shop">orches files ls win "C:\\\\code\\\\My Shop" | orches files search win "C:\\\\code\\\\My Shop" "&lt;query&gt;" | orches exec win -C "C:\\\\code\\\\My Shop" -- &lt;cmd&gt;</ref>
        <ref id="r3" kind="file" label="a]b.md" device="mac" device_name="书房" path="/srv/shop/a]b.md">当前设备可直接读取本地路径，或 orches files read mac "/srv/shop/a]b.md"</ref>
        </aa-refs>
        """, "compiled")
        expect(RemoteMentions.compile("  没有引用  ", [session], here: "mac", chinese: true), "没有引用", "a message without any stays as it is")
        expect(RemoteMentions.compile("on @Laptop", [device], here: "mac", chinese: false).contains("End-to-end encrypted device (excluded from cloud orches MCP; only accessible locally on that device)"), true, "an encrypted computer is out of reach")

        // And read back.
        let read = RemoteMentions.read(sent)
        expect(read?.text, "把 @修复登录 的做法用到 @My Shop，再看 @a]b.md，最后回 @修复登录", "read back as written")
        expect(read?.mentions, [session, project, file], "what each one was")
        expect(RemoteMentions.read("普通的话") == nil, true, "plain text")
        expect(RemoteMentions.read("Check @[Mac](#r9)\n\n<aa-refs>\n<ref id=\"r1\" kind=\"device\" label=\"Mac\" device=\"mac\" device_name=\"Mac\">x</ref>\n</aa-refs>") == nil, true, "an anchor that points nowhere")
        expect(RemoteMentions.read("Check @[Mac](#r1)\n\n<aa-refs>\nnot a ref\n</aa-refs>") == nil, true, "a block that is not one")
        expect(RemoteMentions.read("```\n@[Laptop](#r1)\n```\n@[Laptop](#r1)\n\n<aa-refs>\n<ref id=\"r1\" kind=\"device\" label=\"Laptop\" device=\"win\" device_name=\"Laptop\" encrypted=\"true\" platform=\"windows\" presence=\"online\">x</ref>\n</aa-refs>")?.text,
               "```\n@[Laptop](#r1)\n```\n@Laptop", "code stays code")

        // A title taken from such a message.
        expect(RemoteMentions.title(sent), "把 @修复登录 的做法用到 @My Shop，再看 @a]b.md，最后回 @修复登录", "a whole message as a title")
        let line = "@[A long history](#r1) <aa-refs> <!-- Referenced"
        expect(RemoteMentions.title(line), "@A long history", "on one line")
        for end in ["<aa-refs", "<aa-re…", "<aa-", "<a...", "<…", "<"] { expect(RemoteMentions.title("@[A long history](#r1) " + end), "@A long history", "the block cut at \(end)") }
        for end in ["](#r", "](#", "](…", "]…", "", "..."] { expect(RemoteMentions.title("看 @[修复登录" + end), "看 @修复登录…", "a mention cut at \(end)") }
        for title in ["修复登录", "a < b", "mail a@b.com", "List<a", "What is <aa-refs"] { expect(RemoteMentions.title(title), title, "a title of its own") }

        // The mark of a model service: the same however its address ends and its interfaces are listed.
        var service = RemoteModelService(id: "ap_1", name: " 我的/服务 ", place: .account, endpoints: [.init(format: .responses, address: "https://api.example.com/v1/"), .init(format: .chat, address: "https://api.example.com/v1")],
                                         models: [.init(id: "m-1", name: "M \"1\""), .init(id: "m-2", formats: [.responses, .chat], reasoning: "high", enabled: false, source: "auto")], key: " k ", hasKey: true)
        expect(service.digest, "60f7d202e9ee806092efaa8030ef03da", "digest as the other apps compute it")
        let before = service.digest
        service.endpoints.reverse()
        expect(service.digest, before, "the order of interfaces does not matter")
        service.models[1].enabled = true
        expect(service.digest == before, false, "what is turned on does")

        if failures > 0 { print("\(failures) failed"); exit(1) }
    }
}
