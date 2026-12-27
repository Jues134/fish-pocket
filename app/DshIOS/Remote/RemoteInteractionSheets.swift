import SwiftUI

/// The words of a request, in the reader's language: agents write their titles and buttons in English.
enum RemoteRequestText {
    static func title(of action: RemoteRequest.Action, in request: RemoteRequest) -> String {
        let id = action.id.lowercased()
        if request.isPlan {
            switch id {
            case "approve_accept_edits": return String(localized: "执行，改文件不再逐个问")
            case "approve": return String(localized: "执行，改文件前先问我")
            case "revise": return String(localized: "要求修改…")
            default: break
            }
        }
        return switch id {
        case "allow", "approve", "allow_once", "trust_once": String(localized: "允许")
        case "allow_always", "allow_tool", "allow_session", "always": lasting(action.label)
        case "deny", "reject", "reject_once": String(localized: "拒绝")
        case "trust_always": String(localized: "信任，以后不再问")
        case "deny_always": String(localized: "不信任，以后不再问")
        case "decline", "skip": request.isApproval ? String(localized: "拒绝") : String(localized: "跳过")
        case "accept": request.role == "permission" ? String(localized: "允许") : action.label
        case "deny_feedback", "deny_with_feedback", "feedback": String(localized: "告诉它该怎么做")
        case "cancel", "abort": String(localized: "停止这一轮")
        case "dismiss": String(localized: "关闭")
        case "submit": String(localized: "提交")
        default: action.label
        }
    }

    /// Yes to more than this once. How far that goes is in the agent's own label (for this session,
    /// for one kind of command, with a change of mode), and is never left out.
    private static func lasting(_ label: String) -> String {
        if label.localizedCaseInsensitiveContains("session") { return String(localized: "本会话都允许") }
        if let mode = label.wholeMatch(of: /Allow and switch to (.+)/)?.1 {
            return String(localized: "允许，并切换到「\(RemoteSelection.modeNames[String(mode)]?.name ?? String(mode))」")
        }
        if let rule = label.wholeMatch(of: /Always allow (.+)/)?.1 { return String(localized: "以后都允许 \(String(rule))") }
        return label == "Always allow" ? String(localized: "以后都允许") : label
    }

    /// What is asked, over what it is asked about.
    static func heading(_ request: RemoteRequest, call: ToolCall?) -> String {
        if request.isPlan { return String(localized: "计划写好了，要执行吗？") }
        guard request.role == "permission", let call else { return request.title }
        switch call.name {
        case "bash": return String(localized: "允许运行这条命令？")
        case "write", "edit", "multi_edit": return String(localized: "允许修改这些文件？")
        default: return String(localized: "允许使用「\(call.displayName)」？")
        }
    }

    /// What the agent adds to it, without repeating what is shown.
    static func summary(_ request: RemoteRequest, beside detail: String?) -> String? {
        guard let summary = request.summary else { return nil }
        let lines = summary.components(separatedBy: "\n").filter { line in
            guard let detail else { return true }
            return line != "$ " + detail && !(line.count > 2 && detail.hasSuffix(line))
        }
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// What is being approved, every character of it.
    static func detail(_ request: RemoteRequest, call: ToolCall?) -> String? {
        guard let call else { return nil }
        if let command = call.arguments["command"].string, !command.isEmpty { return command }
        if let path = call.arguments["file_path"].string ?? call.arguments["path"].string { return path }
        if let url = call.arguments["url"].string { return url }
        if !call.arguments.object.isEmpty { return RemoteTimelineBuilder.pretty(call.arguments) }
        return call.summary.isEmpty ? nil : call.summary
    }
}

/// A request from the agent, in the shape of the local approval and question sheets: what it is
/// about, then the answers under the thumb. Pulling it down keeps it waiting behind the line above
/// the composer. An approval is two buttons with the rest in a row under them; questions come one
/// a page; a plan is the plan itself, to run or send back with a note.
struct RemoteRequestSheet: View {
    let request: RemoteRequest
    let model: RemoteSessionModel
    @Environment(\.openURL) private var openURL
    @State private var page = 0
    @State private var choices: [String: Set<String>] = [:]
    @State private var custom: [String: String] = [:]
    @State private var others: Set<String> = []
    /// The answer being written out: one that takes a few words.
    @State private var writing: RemoteRequest.Action?
    @State private var words = ""
    @State private var confirming: RemoteRequest.Action?
    /// A link was opened: what it led to is done in the browser, and said here.
    @State private var visited: Set<String> = []
    @FocusState private var typing: Bool

    /// What it is about: the calls as the request describes them, else the one in the conversation.
    private var calls: [ToolCall] {
        if let subject = request.subject { return RemoteTimelineBuilder.toolCalls(subject, over: false, stopped: false) }
        return request.itemId.flatMap(model.toolCall).map { [$0] } ?? []
    }
    /// The subagent that asks, when it is one of the session's.
    private var subagent: RemoteSlot? { model.slot(request.slotId).flatMap { $0.kind == .timeline ? $0 : nil } }
    @State private var watching = false
    private var answered: Bool { model.answering.contains(request.id) }
    private var enabled: Bool { model.current && !request.expired && !answered && !model.lockedElsewhere }
    /// Questions and forms: the fields of the action that takes them.
    private var form: (action: RemoteRequest.Action, fields: [RemoteRequest.Field], submit: String?)? {
        for action in request.actions { if case .form(let fields, let submit) = action.kind, !fields.isEmpty { return (action, fields, submit) } }
        return nil
    }

    var body: some View {
        PinnedActionsSheet(typing: typing) {
            VStack(alignment: .leading, spacing: 14) {
                if let form { questionPage(form.fields) } else { about }
                if let writing { wordsField(writing) }
                status
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(EdgeInsets(top: 28, leading: 22, bottom: 8, trailing: 22))
        } actions: {
            actions.padding(EdgeInsets(top: 10, leading: 22, bottom: 22, trailing: 22))
        }
        .confirmationDialog(confirming?.confirm ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), titleVisibility: .visible, presenting: confirming) { action in
            Button(RemoteRequestText.title(of: action, in: request), role: action.refuses ? .destructive : nil) { answer(action) }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: What it is about

    @ViewBuilder
    private var about: some View {
        let calls = request.isPlan ? [] : calls
        let call = calls.first
        let detail = request.isPlan ? nil : RemoteRequestText.detail(request, call: call)
        let heading = RemoteRequestText.heading(request, call: call)
        let changes = Self.changes(calls)
        if let badge = request.badge { Text(badge).font(.footnote).foregroundStyle(Palette.secondary) }
        Text(heading).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
        if request.isPlan {
            // The document beside the conversation, or the plan as the request carries it.
            let plan = request.slotId.flatMap { model.documents[$0] }?.nonEmpty ?? request.summary ?? ""
            MarkdownView(text: plan).modifier(LinkOpening())
        } else {
            // The agent's own title, where ours does not already say it.
            if heading != request.title, request.title != detail, call == nil || request.role != "permission" {
                Text(request.title).font(.subheadline).foregroundStyle(Palette.secondary)
            }
            if !changes.isEmpty {
                ForEach(changes) { RemoteChangeBlock(change: $0) }
            } else if let detail { RemoteCommandBlock(text: detail) }
            if let summary = RemoteRequestText.summary(request, beside: detail) {
                Text(summary).font(.subheadline).foregroundStyle(Palette.secondary).lineSpacing(2)
            }
            if let subagent {
                Button { watching = true } label: {
                    HStack(spacing: 4) {
                        Text("来自子智能体「\(subagent.title)」").lineLimit(1)
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    }
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .frame(minHeight: 32)
                }
                .buttonStyle(.plain)
                .sheet(isPresented: $watching) { RemoteSubagentSheet(model: model, slotId: subagent.id) }
            }
        }
        if !request.metrics.isEmpty {
            VStack(spacing: 6) {
                ForEach(Array(request.metrics.enumerated()), id: \.offset) { _, metric in LabeledContent(metric.label, value: metric.value).font(.footnote) }
            }
        }
    }

    /// What edits would do to their files, when the calls say: they are asked about before they have run.
    private static func changes(_ calls: [ToolCall]) -> [FileChange] {
        FileChange.collect(calls.filter { ["write", "edit", "multi_edit"].contains($0.name) }.map { call in
            var done = call
            done.result = ""
            done.isError = false
            return .tool(done)
        })
    }

    @ViewBuilder
    private var status: some View {
        Group {
            if answered {
                Text("已提交，等待智能体确认…")
            } else if model.lockedElsewhere {
                Text("这个会话正在电脑上的另一个程序里打开着，请在那边回应。")
            } else if request.expired {
                Text("这个请求已过期，等待智能体更新。")
            } else if !model.current {
                Text("正在重新连接…")
            }
        }
        .font(.footnote)
        .foregroundStyle(Palette.secondary)
    }

    // MARK: Answers

    @ViewBuilder
    private var actions: some View {
        if let writing {
            HStack(spacing: 10) {
                Button("返回") { self.writing = nil; typing = false }.buttonStyle(.capsule(.secondary))
                let empty = words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button("发送") { answer(writing, input: .string(words.trimmingCharacters(in: .whitespacesAndNewlines))) }
                    .buttonStyle(.capsule())
                    .disabled(empty || !enabled)
                    .opacity(empty || !enabled ? 0.5 : 1)
            }
        } else if let form {
            questionFooter(form)
        } else {
            let links = request.actions.filter { if case .link = $0.kind { true } else { false } }
            let primary = links.first ?? request.approveAction
            let negative = request.rejectAction
            let rest = request.actions.filter { $0.id != primary?.id && $0.id != negative?.id }
            VStack(spacing: 6) {
                if request.isPlan {
                    // Two ways to run it, each in a line of its own: side by side neither would fit.
                    ForEach(request.actions.filter { $0.isButton && !$0.refuses }) { action in
                        button(action, style: action.id == primary?.id || action.tone == "accent" ? .primary : .secondary)
                    }
                    more(request.actions.filter { !$0.isButton || $0.refuses })
                } else {
                    // Side by side, or one over the other where the agent's own words are long.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            if let negative { button(negative, style: .secondary).lineLimit(1) }
                            if let primary { button(primary, style: .primary).lineLimit(1) }
                        }
                        VStack(spacing: 8) {
                            if let primary { button(primary, style: .primary) }
                            if let negative { button(negative, style: .secondary) }
                        }
                    }
                    more(rest)
                }
            }
        }
    }

    @ViewBuilder
    private func more(_ actions: [RemoteRequest.Action]) -> some View {
        if !actions.isEmpty {
            // As many as fit in a line, else one under another: the agents write them long.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { ForEach(actions) { small($0) } }
                VStack(spacing: 0) { ForEach(actions) { small($0) } }
            }
        }
    }

    private func small(_ action: RemoteRequest.Action) -> some View {
        Button(RemoteRequestText.title(of: action, in: request)) { take(action) }
            .font(.footnote.weight(.medium))
            .foregroundStyle(Palette.secondary)
            .frame(minHeight: 36)
            .disabled(!enabled)
    }

    private func button(_ action: RemoteRequest.Action, style: CapsuleButtonStyle.Kind) -> some View {
        var title = RemoteRequestText.title(of: action, in: request)
        if case .link(_, let confirm) = action.kind { title = visited.contains(action.id) ? confirm ?? String(localized: "已完成") : String(localized: "打开网页") }
        return Button(title) { take(action) }
            .buttonStyle(.capsule(style))
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.5)
    }

    private func take(_ action: RemoteRequest.Action) {
        switch action.kind {
        case .button, .form:
            if action.confirm != nil { confirming = action } else { answer(action) }
        case .text(_, let initial, _):
            words = initial
            writing = action
            typing = true
        case .link(let url, _):
            // First the page, then 「已完成」 once the user is back from it.
            if visited.contains(action.id) { answer(action) } else {
                visited.insert(action.id)
                RemoteExit.request.count(from: "question")
                openURL(url)
            }
        }
    }

    private func answer(_ action: RemoteRequest.Action, input: JSON? = nil) {
        guard enabled else { return }
        if action.refuses { Haptics.tap() } else { Haptics.success() }
        typing = false
        Task {
            if await !model.respond(request, action: action.id, input: input) { return }
            writing = nil
        }
    }

    private func wordsField(_ action: RemoteRequest.Action) -> some View {
        TextField("写给智能体", text: $words, axis: .vertical)
            .font(.callout)
            .lineLimit(2...6)
            .focused($typing)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Palette.field, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: Questions

    private func marker(on: Bool, multiple: Bool) -> some View {
        Image(systemName: on ? (multiple ? "checkmark.circle.fill" : "largecircle.fill.circle") : "circle")
            .font(.title3)
            .foregroundStyle(on ? Palette.ink : Palette.faint)
    }

    @ViewBuilder
    private func questionPage(_ fields: [RemoteRequest.Field]) -> some View {
        let index = min(page, fields.count - 1)
        let field = fields[index]
        VStack(alignment: .leading, spacing: 10) {
            if fields.count > 1 || field.detail != nil {
                HStack(spacing: 8) {
                    if index > 0 {
                        Button { move(to: index - 1) } label: {
                            Image(systemName: "chevron.left").font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink).hitTarget()
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, -14)
                        .accessibilityLabel("上一题")
                    }
                    if fields.count > 1 {
                        Text(verbatim: "\(index + 1)/\(fields.count)").font(.subheadline.monospacedDigit()).foregroundStyle(Palette.secondary)
                    }
                    if let detail = field.detail { Text(detail).font(.footnote).foregroundStyle(Palette.secondary) }
                }
                .frame(minHeight: 24)
            }
            Text(field.label).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if index == 0, let summary = request.summary, !summary.isEmpty, summary != field.label {
                Text(summary).font(.subheadline).foregroundStyle(Palette.secondary)
            }
        }
        Group {
            switch field.input {
            case .text(let placeholder, let secret, _):
                let text = Binding(get: { custom[field.id] ?? initial(field) }, set: { custom[field.id] = $0 })
                Group {
                    if secret { SecureField(placeholder ?? "", text: text) } else { TextField(placeholder ?? String(localized: "输入你的答案"), text: text, axis: .vertical).lineLimit(1...6) }
                }
                .focused($typing)
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Palette.field, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            case .choice(let options, let multiple, let allowsCustom):
                optionList(field, options, multiple: multiple, custom: allowsCustom, fields: fields, index: index)
            }
        }
        .disabled(!enabled)
    }

    private func optionList(_ field: RemoteRequest.Field, _ options: [RemoteRequest.Choice], multiple: Bool, custom allowsCustom: Bool, fields: [RemoteRequest.Field], index: Int) -> some View {
        VStack(spacing: 0) {
            ForEach(options) { option in
                let on = choices[field.id]?.contains(option.id) ?? false
                Button { pick(option, in: field, multiple: multiple, fields: fields, index: index) } label: {
                    HStack(alignment: .top, spacing: 12) {
                        marker(on: on, multiple: multiple)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(option.label).font(.callout).foregroundStyle(Palette.ink)
                            if let detail = option.detail, !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(Palette.secondary) }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 13)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            if allowsCustom || options.isEmpty {
                let open = options.isEmpty || others.contains(field.id)
                if !options.isEmpty {
                    Button { toggleOther(field, multiple: multiple, open: open) } label: {
                        HStack(spacing: 12) {
                            marker(on: open, multiple: multiple)
                            Text("其他…").font(.callout).foregroundStyle(Palette.ink)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 13)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if open {
                    TextField("输入你的答案", text: Binding(get: { custom[field.id] ?? "" }, set: { custom[field.id] = $0 }), axis: .vertical)
                        .font(.callout)
                        .lineLimit(1...6)
                        .focused($typing)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                }
            }
        }
        .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func initial(_ field: RemoteRequest.Field) -> String {
        if case .text(_, _, let initial) = field.input { return initial }
        return ""
    }

    private func move(to next: Int) {
        typing = false
        withAnimation(.snappy(duration: 0.2)) { page = next }
    }

    private func pick(_ option: RemoteRequest.Choice, in field: RemoteRequest.Field, multiple: Bool, fields: [RemoteRequest.Field], index: Int) {
        Haptics.select()
        var selected = choices[field.id] ?? []
        if multiple {
            if !selected.insert(option.id).inserted { selected.remove(option.id) }
        } else {
            selected = [option.id]
            others.remove(field.id)
        }
        choices[field.id] = selected
        if !multiple, index < fields.count - 1 { move(to: index + 1) }
    }

    private func toggleOther(_ field: RemoteRequest.Field, multiple: Bool, open: Bool) {
        Haptics.select()
        if open {
            others.remove(field.id)
            typing = false
        } else {
            others.insert(field.id)
            if !multiple { choices[field.id] = [] }
            Task {
                try? await Task.sleep(for: .milliseconds(50))
                typing = true
            }
        }
    }

    /// The answer to one question: the option, the options, or the user's own words. nil when there is none.
    private func value(_ field: RemoteRequest.Field) -> JSON? {
        let words = (custom[field.id] ?? initial(field)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard case .choice(let options, let multiple, _) = field.input else { return words.isEmpty ? nil : .string(words) }
        let own = options.isEmpty || others.contains(field.id) ? words : ""
        let picked = options.map(\.id).filter { choices[field.id]?.contains($0) ?? false } + (own.isEmpty ? [] : [own])
        guard !picked.isEmpty else { return nil }
        return multiple ? .array(picked.map(JSON.string)) : .string(picked[0])
    }

    @ViewBuilder
    private func questionFooter(_ form: (action: RemoteRequest.Action, fields: [RemoteRequest.Field], submit: String?)) -> some View {
        let index = min(page, form.fields.count - 1)
        let field = form.fields[index]
        let done = !field.required || value(field) != nil
        VStack(spacing: 6) {
            if index == form.fields.count - 1 {
                let ready = enabled && form.fields.allSatisfy { !$0.required || value($0) != nil }
                Button("提交") {
                    var answers: [String: JSON] = [:]
                    for field in form.fields { answers[field.id] = value(field) ?? { if case .choice(_, true, _) = field.input { [] } else { "" } }() }
                    answer(form.action, input: .object(answers))
                }
                .buttonStyle(.capsule())
                .disabled(!ready)
                .opacity(ready ? 1 : 0.5)
            } else {
                Button("下一题") { move(to: index + 1) }
                    .buttonStyle(.capsule())
                    .disabled(!done)
                    .opacity(done ? 1 : 0.5)
            }
            more(request.actions.filter { $0.id != form.action.id })
        }
    }
}

/// The file an edit is for and the lines it changes, as tall as a card has room for.
private struct RemoteChangeBlock: View {
    let change: FileChange
    @State private var height: CGFloat = 120
    private let limit: CGFloat = 260

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(change.path).font(.footnote.monospaced()).foregroundStyle(Palette.secondary).lineLimit(2).truncationMode(.head)
                Spacer(minLength: 0)
                ChangeCounts(added: change.added, removed: change.removed).font(.footnote)
            }
            ScrollView {
                DiffLinesView(lines: change.lines, cornerRadius: 16, wrap: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { LayoutLoopGuard.tick("RemoteChangeBlock.height"); height = $0 }
            }
            .frame(height: min(height, limit))
            .scrollBounceBehavior(.basedOnSize)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            if height > limit { Text("内容较长，滑动查看全部").font(.caption).foregroundStyle(Palette.secondary) }
        }
    }
}

/// What is being approved: lines wrap, and a long one scrolls in its own block.
private struct RemoteCommandBlock: View {
    let text: String
    @State private var height: CGFloat = 52
    private let limit: CGFloat = 220

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                Text(text)
                    .font(.subheadline.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { LayoutLoopGuard.tick("RemoteCommandBlock.height"); height = $0 }
            }
            .frame(height: min(height, limit))
            .scrollBounceBehavior(.basedOnSize)
            .background(Palette.field, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            if height > limit {
                Text("内容较长，滑动查看全部").font(.caption).foregroundStyle(Palette.secondary)
            }
        }
    }
}
