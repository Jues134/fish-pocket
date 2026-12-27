import SwiftUI

/// What goes on beside a remote conversation, over its composer: how far the agent is with its
/// to-do list, and the commands it left running on the computer. Gone when there is neither.
struct RemoteBesideBar: View {
    let model: RemoteSessionModel
    let openTodos: () -> Void
    let openCommands: () -> Void

    /// A finished list has nothing left to report once the agent has stopped.
    private var showsTodos: Bool { !model.todos.isEmpty && (model.busy || model.todos.contains { !$0.done }) }

    var body: some View {
        let commands = model.backgroundCommands
        if showsTodos || !commands.isEmpty {
            HStack(spacing: 8) {
                if showsTodos {
                    Button { Haptics.tap(); openTodos() } label: {
                        HStack(spacing: 6) {
                            Text(RemoteTodosSheet.progress(model.todos)).foregroundStyle(Palette.ink).monospacedDigit().layoutPriority(1)
                            if let now = model.todos.first(where: { $0.status == "in_progress" }) {
                                Text(now.text).foregroundStyle(Palette.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.up").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary)
                        }
                        .chip()
                    }
                    .buttonStyle(.plain)
                }
                if !commands.isEmpty {
                    Button { Haptics.tap(); openCommands() } label: {
                        HStack(spacing: 6) {
                            StatusDot(state: .running)
                            Text("\(commands.count) 个后台命令").foregroundStyle(Palette.ink).lineLimit(1)
                            if !showsTodos {
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.up").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary)
                            }
                        }
                        .chip()
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: showsTodos, vertical: false)
                }
            }
            .font(.footnote)
        }
    }
}

private extension View {
    func chip() -> some View {
        padding(.horizontal, 14)
            .frame(minHeight: 40)
            .background(Palette.grouped, in: Capsule())
            .contentShape(Capsule())
    }
}

/// The agent's to-do list as it stands.
struct RemoteTodosSheet: View {
    let model: RemoteSessionModel
    @Environment(\.dismiss) private var dismiss

    static func progress(_ todos: [RemoteTodo]) -> String {
        String(localized: "任务 \(todos.filter(\.done).count)/\(todos.count)")
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Array(model.todos.enumerated()), id: \.offset) { _, todo in
                        TodoRow(item: TodoItem(content: todo.text, status: todo.done ? "completed" : todo.status))
                    }
                }
                .groupedRow()
            }
            .groupedList()
            .navigationTitle(Self.progress(model.todos))
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
            // Cleared while it is open: nothing to show any more.
            .onChange(of: model.todos.isEmpty) { _, empty in if empty { dismiss() } }
        }
        .inkTint()
        .presentationDetents([.medium, .large])
    }
}

/// Commands the agent left running on the computer: their output so far, and a way to stop them.
struct RemoteBackgroundSheet: View {
    let model: RemoteSessionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let commands = model.slots.filter { $0.kind == .log }.sorted { ($0.running ? 0 : 1, $1.updated) < ($1.running ? 0 : 1, $0.updated) }
        NavigationStack {
            List {
                Section {
                    ForEach(commands) { slot in
                        NavigationLink { RemoteLogPage(model: model, slotId: slot.id) } label: {
                            HStack(spacing: 10) {
                                if slot.running { StatusDot(state: .running) }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(slot.title).font(.footnote.monospaced()).foregroundStyle(Palette.ink).lineLimit(2)
                                    if !slot.running { Text("已结束").font(.caption).foregroundStyle(Palette.secondary) }
                                }
                            }
                            .frame(minHeight: 36)
                        }
                    }
                }
                .groupedRow()
            }
            .groupedList()
            .navigationTitle("后台命令")
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
        }
        .inkTint()
        .presentationDetents([.medium, .large])
    }
}

private struct RemoteLogPage: View {
    let model: RemoteSessionModel
    let slotId: String
    @State private var text: String?
    @State private var exit: Int?
    @State private var failure: String?
    @State private var stopping = false

    private var slot: RemoteSlot? { model.slot(slotId) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let title = slot?.title { Text(title).font(.footnote.monospaced()).foregroundStyle(Palette.secondary).textSelection(.enabled) }
                if let failure {
                    Text(failure).font(.footnote).foregroundStyle(Palette.removed)
                } else if let text {
                    Text(text.isEmpty ? String(localized: "还没有输出") : text)
                        .font(.footnote.monospaced())
                        .foregroundStyle(text.isEmpty ? Palette.secondary : Palette.ink)
                        .textSelection(.enabled)
                    if let exit { Text("退出码 \(exit)").font(.caption).foregroundStyle(exit == 0 ? Palette.secondary : Palette.removed) }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .modifier(TimelineAnchor())
        .background(Palette.background)
        .navigationTitle("输出")
        .navigationBarTitleDisplayMode(.inline)
        .steadyBar()
        .toolbar {
            if let slot, slot.running, slot.canStop {
                ToolbarItem(placement: .topBarTrailing) {
                    if stopping { ProgressView() } else {
                        Button("停止") {
                            Haptics.firm()
                            stopping = true
                            Task { await model.interrupt(slot: slotId); stopping = false }
                        }
                    }
                }
            }
        }
        // Its output grows while it runs; the list says when it has.
        .task(id: slot?.updated) {
            guard let slot else { return }
            while !Task.isCancelled {
                do {
                    (text, exit) = try await model.log(slot)
                    failure = nil
                } catch {
                    let error = RemoteError(error)
                    if error.kind != .cancelled, text == nil { failure = error.message }
                }
                guard self.slot?.running == true else { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

/// What a subagent does, live: its own timeline, as a conversation reads, with nothing to write in.
struct RemoteSubagentSheet: View {
    let model: RemoteSessionModel
    let slotId: String
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [RemoteRow]?
    @State private var followed: RemoteSlot?
    @State private var failure: String?
    @State private var detail: TimelineDetail?
    @State private var deeper: Deeper?
    @State private var actionsBox = ConversationActions.Box()
    @State private var attempt = 0
    @State private var viewport = TimelineViewport()

    /// A subagent of this subagent.
    private struct Deeper: Identifiable { let id: String }

    private var slot: RemoteSlot? { model.slot(slotId) ?? followed }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let rows {
                    RemoteRows(rows: rows, session: slotId, loaded: true, busy: false, model: model, viewport: viewport, loadOlder: nil)
                        .modifier(LinkOpening())
                }
            }
            .modifier(TimelineAnchor())
            // What it asks is answered in the conversation, under this page.
            .safeAreaInset(edge: .bottom) {
                if model.current, model.interactions.contains(where: \.blocking) {
                    Button { Haptics.tap(); dismiss() } label: {
                        HStack(spacing: 6) {
                            StatusDot(state: .waiting)
                            Text("有请求等你回应").font(.footnote.weight(.semibold)).foregroundStyle(Palette.ink)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(Palette.waiting.opacity(0.18), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .background(Palette.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .readableWidth()
                }
            }
            .overlay {
                if let failure, rows == nil {
                    ContentUnavailableView {
                        Label("读不到这个子智能体", systemImage: "person.2.slash")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("重试") { self.failure = nil; attempt += 1 }
                    }
                } else if rows == nil { ProgressView() } else if rows?.isEmpty == true {
                    Text("还没有消息").font(.subheadline).foregroundStyle(Palette.secondary)
                }
            }
            .background(Palette.background)
            .navigationTitle(slot?.title.isEmpty == false ? slot!.title : String(localized: "子智能体"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let slot, slot.running, slot.canStop {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("停止") { Haptics.firm(); Task { await model.interrupt(slot: slotId) } }
                    }
                }
            }
            .closeButton(dismiss)
        }
        .inkTint()
        .environment(\.conversationActions, ConversationActions(actionsBox, .init(openChanges: {}, quote: nil, present: { item in
            if case .tool(let call) = item, let slot = call.meta["remoteSlot"].string { deeper = Deeper(id: slot) } else { detail = item }
        })))
        .environment(\.fileLinkScope, FileLinkScope(sessionId: model.id, root: model.cwd, deviceId: model.deviceId))
        .sheet(item: $detail) { item in
            switch item {
            case .tool(let call): ToolDetailSheet(call: call, current: { id in blocks.lazy.compactMap { if case .tool(let call) = $0, call.id == id { call } else { nil } }.last })
            case .reasoning(let id, let text):
                ReasoningSheet(id: id, text: text, current: { id in blocks.lazy.compactMap { if case .reasoning(id, let text) = $0 { text } else { nil } }.last })
            case .usage(let usage): TurnUsageSheet(usage: usage)
            case .text(let text, let markdown): SelectTextSheet(text: text, markdown: markdown, quote: nil)
            }
        }
        .sheet(item: $deeper) { RemoteSubagentSheet(model: model, slotId: $0.id) }
        .task(id: attempt) {
            var pause = 1.0
            while !Task.isCancelled {
                do {
                    try await model.follow(slot: slotId) { rows, slot in
                        self.rows = rows
                        followed = slot
                        pause = 1
                    }
                } catch {
                    let error = RemoteError(error)
                    guard error.transient else { if error.kind != .cancelled { failure = error.message }; return }
                }
                // The way there dropped: asked for again, unless the subagent is done.
                if rows != nil, slot?.running != true { return }
                try? await Task.sleep(for: .seconds(pause))
                pause = min(pause * 2, 10)
            }
        }
    }

    private var blocks: [AssistantBlock] {
        (rows ?? []).flatMap { row -> [AssistantBlock] in if case .turn(let turn) = row { turn.blocks } else { [] } }
    }
}
