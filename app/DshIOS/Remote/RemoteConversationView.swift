import SwiftUI

/// A session on one of the user's computers. It reads like a local conversation (the same
/// turns, tool rows and sheets) and says in its title whose it is: the agent and the machine.
/// What it can do follows the computer: offline it shows what was read of it, and a session that
/// another program there has open can only be read.
struct RemoteConversationView: View {
    let sessionId: String
    @Binding var selection: String?
    /// Opens the drawer; nil where the sidebar is always shown (iPad).
    var openDrawer: (() -> Void)?
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: RemoteSessionModel?
    @State private var atBottom = true
    @State private var timelineTop: CGFloat = 0
    @State private var detail: TimelineDetail?
    /// The message whose text is picked from in place, if any (`InlineSelection`).
    @State private var inlineSelection = InlineSelection()
    @State private var actionsBox = ConversationActions.Box()
    @State private var scrollBox = TimelineScroll.Box()
    @State private var viewport = TimelineViewport()
    /// Requests swiped away; they stay answerable from the line above the composer.
    @State private var deferred: Set<String> = []
    /// A request the agent does not wait for, opened from its line.
    @State private var asked: String?
    @State private var panel: Panel?
    /// An action of the agent's own being asked about, and the words it takes.
    @State private var acting: RemoteSessionAction?
    @State private var words = ""
    /// A page is over the conversation, or still on its way out: nothing can come up until it has gone.
    @State private var covered = false

    enum Panel: Hashable, Identifiable {
        case options, info, changes, files, terminal, todos, commands, pairing, computer, export
        /// Web pages on the computer; one a reply named.
        case preview(RemoteLocalAddress?)
        /// A subagent's own timeline.
        case subagent(String)
        var id: Self { self }
    }

    private static let bottomId = "remote-timeline-bottom"

    var body: some View {
        Group {
            if let model {
                content(model)
            } else {
                ConversationLoading().background(Palette.background)
                    .toolbar { if let openDrawer { ToolbarItem(placement: .topBarLeading) { DrawerButton(action: openDrawer) } } }
            }
        }
        // Minor mode's day used up closes it, as it does the conversations on this phone.
        .modifier(ConversationWellbeing(sessionId: sessionId, bot: false))
        // Before the page is first drawn: one that takes the place of the page it was started on, or of
        // another session, was blank for a moment.
        .onAppear(perform: hold)
        .task(id: app.remote.signedIn) { hold() }
        .onDisappear {
            guard model != nil else { return }
            model = nil
            app.remote.release(sessionId)
        }
    }

    /// Kept from the last time it was open, it shows at once and catches up behind.
    private func hold() {
        guard model == nil, app.remote.signedIn else { return }
        model = app.remote.acquire(sessionId)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        Task { @MainActor in
            if animated {
                withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(Self.bottomId, anchor: .bottom) }
            } else {
                proxy.scrollTo(Self.bottomId, anchor: .bottom)
            }
        }
    }

    private func timeline(_ model: RemoteSessionModel) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                TimelineRows {
                    RemoteTimelineList(model: model, viewport: viewport)
                        .modifier(RemoteLocalLinks { if model.device?.link == .account { panel = .preview($0) } else { app.showToast(String(localized: "这个网页在电脑上。用账号连接的电脑才能在手机上预览它。")) } })
                        .modifier(LinkOpening())
                        .environment(\.inlineSelection, inlineSelection)
                    Color.clear.frame(height: 1).modifier(LegacyBottomFollow(atBottom: $atBottom)).id(Self.bottomId)
                }
            }
            .environment(\.timelineScroll, TimelineScroll(scrollBox, top: timelineTop) { id in
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(60))
                    proxy.scrollTo(id, anchor: .top)
                }
            })
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { timelineTop = $0 }
            .modifier(TimelineAnchor())
            .modifier(BottomFollow(atBottom: $atBottom) { scrollToBottom(proxy, animated: $0) })
            .scrollDismissesKeyboard(.immediately)
            .scrollBounceBehavior(.always)
            // A tap off the text picked from in place lets it go.
            .simultaneousGesture(SpatialTapGesture(coordinateSpace: .global).onEnded { tap in
                inlineSelection.tapped(at: tap.location)
                if !inlineSelection.isActive { dismissKeyboard() }
            })
            .onChange(of: model.rows.last?.id) { _, _ in
                if case .user? = model.rows.last { atBottom = true; scrollToBottom(proxy) }
            }
            .onChange(of: model.busy) { _, busy in if busy, atBottom { scrollToBottom(proxy) } }
            .overlay(alignment: .bottomTrailing) {
                ZStack {
                    if !atBottom, !model.rows.isEmpty {
                        FloatingIcon(systemName: "chevron.down", label: "回到底部") {
                            atBottom = true
                            scrollToBottom(proxy)
                        }
                        .padding(.trailing, 16)
                        .padding(.bottom, 12)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                }
                .animation(.snappy(duration: 0.18), value: atBottom)
            }
        }
    }

    private func content(_ model: RemoteSessionModel) -> some View {
        timeline(model)
        .overlay { placeholder(model) }
        // Above the input: the transcript and the ✕ while the bar is held to talk.
        .overlay { VoiceHoldOverlay(voice: model.voice) }
        .conversationDock {
            dock(model)
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .readableWidth()
        }
        .conversationBackground()
        .navigationTitle(model.meta?.displayTitle ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .conversationBar()
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if let openDrawer {
                ToolbarItem(placement: .topBarLeading) { DrawerButton(action: openDrawer) }
            }
            // Off the bar while the app is out of sight on iPhone Duo, as the conversation's
            // (`ConversationView.barButtonsAway`).
            if let meta = model.meta, !barButtonsAway {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Haptics.tap()
                        app.remoteSessionRequest = RemoteSessionTarget(deviceId: meta.deviceId, agentId: RemoteId.join(meta.deviceId, meta.agentType), projectId: meta.projectId)
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("在这台电脑上新建会话")
                }
            }
            ToolbarItem(placement: .principal) { RemoteTitleMenu(model: model) }
            if !barButtonsAway {
                ToolbarItem(placement: .topBarTrailing) { moreMenu(model) }
            }
        }
        .environment(\.conversationActions, ConversationActions(actionsBox, .init(
            openChanges: { panel = .changes },
            quote: quoteAction(model),
            present: { item in
                deferred.formUnion(interactions(model).map(\.id))
                // A subagent has a timeline of its own to show rather than a call's input and output.
                if case .tool(let call) = item, let slot = call.meta["remoteSlot"].string { panel = .subagent(slot) } else { detail = item }
            }
        )))
        .onChange(of: presented(model)?.id) { _, id in if id != nil { dismissKeyboard() } }
        .onChange(of: waiting(model)?.id) { old, new in if let new, new != old { Haptics.warning() } }
        // Archived from here or from another device: the main view moves on, as with a local session.
        .onChange(of: model.meta?.archived) { _, archived in if archived == true { selection = nil } }
        // Read once it is on screen, and again when a turn ends while it is.
        .onChange(of: "\(model.meta?.unread == true)-\(scenePhase == .active)", initial: true) {
            if scenePhase == .active { app.remote.markRead(sessionId) }
        }
        .cardSheet(item: interactionBinding(model), isCard: \.isCard) { sheet(for: $0, model) }
        // These are pages to read and choose from, like 设置: the system's own lists.
        .sheet(item: $panel, onDismiss: { covered = panel != nil }) { page(for: $0, model).environment(\.systemLists, true).sheetNotices() }
        .onChange(of: panel) { _, panel in if panel != nil { covered = true } }
        .alert(acting?.label ?? "", isPresented: Binding(get: { acting != nil }, set: { if !$0 { acting = nil } }), presenting: acting) { action in
            if action.writes { TextField("", text: $words) }
            Button("取消", role: .cancel) {}
            Button("好", role: action.refuses ? .destructive : nil) {
                let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
                if !action.writes || !words.isEmpty { Task { await model.run(action, input: action.writes ? words : nil) } }
            }
        } message: { action in
            Text(action.confirm ?? "")
        }
        // A copy of the session was made from here: that is where the user goes on.
        .onChange(of: model.opened) { _, id in
            guard let id else { return }
            model.opened = nil
            app.open(session: RemoteStore.selection(id))
        }
        .onChange(of: model.notice) { _, text in
            guard let text else { return }
            model.notice = nil
            app.showToast(text, tone: .warning)
        }
        .onChange(of: model.reply) { _, text in
            guard let text else { return }
            model.reply = nil
            app.showToast(text, tone: .success)
        }
        .alert("出错了", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.error ?? "")
        }
        // Files a reply, a tool or a plan names are on the computer: links and paths open them from
        // there, in the timeline and in the sheets over it.
        .environment(\.fileLinkScope, FileLinkScope(sessionId: sessionId, root: model.cwd, deviceId: model.deviceId))
    }

    @ViewBuilder
    private func page(for panel: Panel, _ model: RemoteSessionModel) -> some View {
        switch panel {
        case .options: RemoteOptionsSheet(model: model)
        case .info: RemoteInfoSheet(model: model)
        case .changes: RemoteChangesSheet(model: model)
        case .files: RemoteFilesSheet(deviceId: model.deviceId, root: model.cwd ?? "")
        case .terminal: RemoteTerminalSheet(deviceId: model.deviceId, cwd: model.cwd)
        case .todos: RemoteTodosSheet(model: model)
        case .commands: RemoteBackgroundSheet(model: model)
        case .subagent(let id): RemoteSubagentSheet(model: model, slotId: id)
        case .pairing: if let device = model.device { RemotePairingSheet(device: device) }
        case .computer: SheetStack { RemoteComputerPage(deviceId: model.deviceId) { self.panel = nil } }
        case .export: RemoteExportSheet(model: model)
        case .preview(let address): RemotePreviewSheet(deviceId: model.deviceId, wanted: address)
        }
    }

    // MARK: Empty and failed states

    @ViewBuilder
    private func placeholder(_ model: RemoteSessionModel) -> some View {
        if case .failed(let message) = model.link, !model.loaded {
            VStack(spacing: 12) {
                Text("会话打不开").font(.headline)
                Text(message).font(.subheadline).foregroundStyle(Palette.secondary).multilineTextAlignment(.center)
                if !model.gone {
                    Button("重试") { Task { await model.refresh() } }.buttonStyle(.capsule(.outline, height: 44, fill: false))
                }
            }
            .padding(32)
        } else if !model.loaded {
            // Waiting on someone (the computer is off, or not paired with yet) is not loading: the
            // bottom of the page says what to do.
            // One just made from here has its first message to show.
            if model.sendBlock == nil, model.rows.isEmpty { ConversationLoading() }
        } else if model.rows.isEmpty {
            Text("还没有消息").font(.subheadline).foregroundStyle(Palette.secondary)
        }
    }

    // MARK: The bottom of the page

    @ViewBuilder
    private func dock(_ model: RemoteSessionModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let waiting = waiting(model) {
                Button { deferred.remove(waiting.id) } label: {
                    HStack(spacing: 6) {
                        StatusDot(state: .waiting)
                        Text(waiting.isApproval ? "等你允许" : "等你回答").font(.footnote.weight(.semibold)).foregroundStyle(Palette.ink)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.up").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 40)
                    .background(Palette.waiting.opacity(0.18), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            ForEach(notes(model)) { request in
                RemoteNoteLine(request: request) { deferred.remove(Interaction.request(request).id); asked = request.id }
            }
            RemoteBesideBar(model: model, openTodos: { panel = .todos }, openCommands: { panel = .commands })
            if model.failed, !model.loaded {
                // Said in the middle of the empty page.
            } else if let block = model.sendBlock {
                RemoteBlockBar(text: block,
                               action: model.failed && !model.gone ? ("重试", { Task { await model.refresh() } })
                                   : model.device?.needsPairing == true ? ("配对", { panel = .pairing })
                                   : model.device?.encryptionOff == true ? ("去确认", { panel = .computer }) : nil)
            } else if model.loaded || !model.rows.isEmpty {
                RemoteComposer(model: model, openOptions: { panel = .options })
                    .allowsHitTesting(presented(model) == nil)
            }
        }
    }

    /// Quoting puts text in the draft: offered while the input is there to take it.
    private func quoteAction(_ model: RemoteSessionModel) -> ((String) -> Void)? {
        guard model.loaded, model.sendBlock == nil else { return nil }
        return { text in
            model.addQuote(text)
            Haptics.tap()
        }
    }

    /// Whether the bar's buttons are off it: while the app is out of sight on iPhone Duo.
    private var barButtonsAway: Bool { ThisDevice.isDuo && scenePhase == .background }

    private func moreMenu(_ model: RemoteSessionModel) -> some View {
        Menu {
            Section {
                Button { panel = .options } label: { Label("模型与权限", systemImage: "cpu") }
                    .disabled(!model.canChoose)
                Button { panel = .changes } label: { Label("改动", systemImage: "doc.badge.gearshape") }
                Button { panel = .files } label: { Label("浏览项目文件", systemImage: "folder") }
                    .disabled(!model.online || (model.cwd ?? "").isEmpty)
                Button { panel = .terminal } label: { Label("电脑上的终端", systemImage: "apple.terminal") }
                    .disabled(!model.online)
                // What the page shows passes through the account's server: only its computers have it.
                if model.device?.link == .account {
                    Button { panel = .preview(nil) } label: { Label("网页预览", systemImage: "macwindow") }
                        .disabled(!model.online)
                }
            }
            Section {
                ForEach(model.actions) { action in
                    Button(role: action.refuses ? .destructive : nil) {
                        if action.writes || action.confirm != nil { words = action.initial; acting = action } else { Task { await model.run(action) } }
                    } label: {
                        Label(action.label, systemImage: action.icon)
                    }
                }
            }
            Section {
                if model.capabilities.supports("fork") {
                    Button { Task { await model.fork() } } label: { Label("复制成新会话", systemImage: "arrow.triangle.branch") }
                        .disabled(!model.canFork)
                }
                Button { panel = .export } label: { Label("导出对话", systemImage: "square.and.arrow.up") }
                    .disabled(!model.online)
                Button { Task { await model.refresh() } } label: { Label("重新同步", systemImage: "arrow.clockwise") }
                Button { panel = .info } label: { Label("会话信息", systemImage: "info.circle") }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("更多")
    }

    // MARK: Requests and details

    enum Interaction: Identifiable {
        case request(RemoteRequest)
        case detail(TimelineDetail)

        var id: String {
            switch self {
            case .request(let request): "n-\(request.id)"
            case .detail(let detail): "d-\(detail.id)"
            }
        }

        var isApproval: Bool {
            if case .request(let request) = self { return request.isApproval }
            return false
        }

        var isCard: Bool { if case .detail = self { false } else { true } }
    }

    /// What comes up by itself: requests the agent cannot go on without, and one it can that was tapped.
    private func interactions(_ model: RemoteSessionModel) -> [Interaction] {
        guard model.current else { return [] }
        return model.interactions.filter { $0.blocking || $0.id == asked }.map(Interaction.request)
    }

    /// Requests the agent goes on without: a line each, to open when the user likes.
    private func notes(_ model: RemoteSessionModel) -> [RemoteRequest] {
        model.current ? model.interactions.filter { !$0.blocking } : []
    }

    private func presented(_ model: RemoteSessionModel) -> Interaction? {
        interactions(model).first { !deferred.contains($0.id) }
    }

    private func waiting(_ model: RemoteSessionModel) -> Interaction? {
        interactions(model).first { deferred.contains($0.id) }
    }

    private func interactionBinding(_ model: RemoteSessionModel) -> Binding<Interaction?> {
        Binding(
            get: { panel != nil || covered ? nil : presented(model) ?? detail.map(Interaction.detail) },
            set: { value in
                guard value == nil else { return }
                if let shown = presented(model) {
                    if case .request(let request) = shown, !request.blocking { asked = nil } else { deferred.insert(shown.id) }
                } else { detail = nil }
            }
        )
    }

    @ViewBuilder
    private func sheet(for interaction: Interaction, _ model: RemoteSessionModel) -> some View {
        switch interaction {
        case .request(let request):
            RemoteRequestSheet(request: request, model: model)
        case .detail(.tool(let call)):
            ToolDetailSheet(call: call, current: { model.toolCall($0) })
        case .detail(.reasoning(let id, let text)):
            ReasoningSheet(id: id, text: text, current: { model.reasoning($0) })
        case .detail(.usage(let usage)):
            TurnUsageSheet(usage: usage)
        case .detail(.text(let text, let markdown)):
            SelectTextSheet(text: text, markdown: markdown, quote: quoteAction(model))
        }
    }
}

/// The title of a remote conversation: its name over 「Codex · 书房的 Mac」, or how the
/// connection stands while it is not live. A tap opens the session's menu.
private struct RemoteTitleMenu: View {
    let model: RemoteSessionModel
    @Environment(AppModel.self) private var app

    private var subtitle: String {
        guard let meta = model.meta else { return "" }
        // A drop that mends itself in a moment is not worth a word: only one that lasts is said.
        switch model.link {
        case .connecting where model.struggling: return String(localized: "正在连接…")
        case .reconnecting where model.struggling: return String(localized: "正在重新连接…")
        case .failed where !model.gone: return String(localized: "连接失败")
        default: break
        }
        let place = "\(meta.agentTag) · \(app.remote.deviceName(of: meta))"
        // Out of reach, how it stands matters more than which agent it is: there is room for one of them.
        let name = app.remote.deviceName(of: meta)
        if model.device?.needsPairing == true { return String(localized: "\(name) · 未配对") }
        if model.device?.encryptionOff == true { return String(localized: "\(name) · 加密已关") }
        return meta.deviceOnline ? place : String(localized: "\(name) · 离线")
    }

    var body: some View {
        BarTitleRoom { capsule } content: { room in
            menu(room: room)
                .accessibilityLabel(Text("会话：\(model.meta?.displayTitle ?? "")，\(subtitle)"))
                .accessibilityHint("打开会话菜单")
        }
    }

    private func menu(room: CGFloat?) -> some View {
        let meta = model.meta
        return Menu {
            if let meta {
                Button { app.renameRequest = RenameRequest(target: .session(RemoteStore.selection(meta.id)), initial: meta.title ?? "") } label: {
                    Label("重命名", systemImage: "pencil")
                }
                Button { change { await app.remote.setPinned(meta.id, !meta.pinned) } } label: {
                    Label(meta.pinned ? "取消置顶" : "置顶会话", systemImage: meta.pinned ? "pin.slash" : "pin")
                }
                Button { change { await app.remote.setArchived(meta.id, true) } } label: {
                    Label("归档会话", systemImage: "archivebox")
                }
                Button { copyToPasteboard(meta.own); app.showToast(String(localized: "已复制"), tone: .success) } label: {
                    Label("复制会话 ID", systemImage: "doc.on.doc")
                }
            }
        } label: {
            capsule.frame(maxWidth: room)
        }
    }

    private var capsule: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(model.meta?.displayTitle ?? String(localized: "会话")).font(.callout.weight(.semibold)).foregroundStyle(Palette.ink).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary)
            }
            Text(subtitle).font(.caption2).foregroundStyle(Palette.secondary).lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: 200)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .barTitleGlass()
    }

    private func change(_ work: @escaping () async -> String?) {
        Task {
            if let failure = await work() { app.showToast(failure, tone: .warning) }
        }
    }
}

/// The conversation's timeline. Its own view so that list updates, which redraw the page, do not re-diff every row.
private struct RemoteTimelineList: View {
    let model: RemoteSessionModel
    let viewport: TimelineViewport

    var body: some View {
        RemoteRows(rows: model.rows, session: model.id, loaded: model.loaded, busy: model.busy, model: model, viewport: viewport,
                   loadOlder: model.hasOlder ? { await model.loadOlder() } : nil)
    }
}

/// The rows of a session or of one of its subagents, drawn a part at a time as a local
/// conversation's are (`TimelineWindow`): a coding agent's turn can say dozens of things.
struct RemoteRows: View {
    let rows: [RemoteRow]
    /// Whose rows they are.
    let session: String
    /// They have been read: where drawing begins is kept from then on.
    let loaded: Bool
    let busy: Bool
    let model: RemoteSessionModel
    let viewport: TimelineViewport
    /// nil: there is nothing older on the computer.
    let loadOlder: (() async -> Void)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let ids = rows.map(\.id)
        let size = { (index: Int) -> TimelineWindow.Size in
            if case .turn(let turn) = rows[index] { AssistantTurnView.size(turn.blocks) } else { .init() }
        }
        let start = viewport.window.start(in: ids, session: session, size: size)
        let drawn = ids.indices.contains(start.row) ? [ids[start.row], "\(start.skip)"] : []
        // What still waits to be said stands after what is going on.
        let waiting = rows.reversed().prefix(while: \.waits).count
        let said = rows.dropLast(waiting)
        let turnOpen: Bool = if case .turn(let turn)? = said.last { turn.inProgress } else { false }
        VStack(alignment: .leading, spacing: ReadingType.at(dynamicTypeSize).rowSpacing) {
            if !start.isTop {
                LoadOlderTrigger(session: session, oldest: ids.first, viewport: viewport, drawn: drawn) {
                    let above = TimelineWindow.back(from: start, size: size)
                    guard !Task.isCancelled, viewport.window.isAt(start, in: ids, session: session) else { return }
                    viewport.addAbove { viewport.hold(above, in: ids, session: session) }
                }
            } else if let loadOlder {
                // On its own: the rows it brings start this over, and that must not cancel the read.
                LoadOlderTrigger(session: session, oldest: ids.first, viewport: viewport, drawn: drawn) { await Task { await loadOlder() }.value }
            }
            ForEach(said.dropFirst(start.row)) { row in
                RemoteRowView(row: row, model: model, skip: row.id == drawn.first ? start.skip : 0).equatable().id(row.id)
            }
            // Busy before it has written anything of this turn: the step line alone.
            if busy, !turnOpen {
                AssistantTurnView(blocks: [], turn: nil, inProgress: true, startedAt: nil, endedAt: nil)
            }
            ForEach(rows.suffix(min(waiting, rows.count - start.row))) { row in
                RemoteRowView(row: row, model: model).equatable().id(row.id)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 12)
        .readableWidth()
        .background(ScrollViewFinder(viewport: viewport))
        // Where it opened stays drawn as rows come in under it.
        .onChange(of: loaded && !rows.isEmpty ? [session] + drawn : nil, initial: true) { _, drawn in
            if drawn != nil { viewport.hold(start, in: ids, session: session) }
        }
        // Too short to fill the page, they take the next part at once: there is no place to keep.
        .onGeometryChange(for: TimelineFill.self) { proxy in
            TimelineFill(height: proxy.size.height, room: proxy.bounds(of: .scrollView)?.height ?? 0)
        } action: { fill in
            viewport.short = fill.room > 0 && fill.height < fill.room
            guard viewport.short, !start.isTop else { return }
            viewport.hold(TimelineWindow.back(from: start, size: size), in: ids, session: session)
        }
    }
}

/// A stretch of the agent's turn, drawn as a local one is.
struct RemoteTurnView: View {
    let turn: RemoteTurn
    var skip = 0

    var body: some View {
        AssistantTurnView(
            blocks: turn.blocks, turn: nil, inProgress: turn.inProgress, liveCount: turn.liveCount,
            startedAt: turn.startedAt, endedAt: turn.inProgress ? nil : turn.endedAt ?? turn.startedAt ?? .distantPast,
            info: TurnInfo(startedAt: turn.startedAt, closedKind: turn.closed),
            pickGroup: "turn-\(turn.id)", showsWaiting: true, skip: skip
        )
    }
}

struct RemoteNoticeRow: View {
    let text: String
    let isError: Bool

    var body: some View {
        Label(text, systemImage: isError ? "exclamationmark.triangle" : "info.circle")
            .font(.footnote)
            .foregroundStyle(isError ? Palette.removed : Palette.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}

private struct RemoteRowView: View, Equatable {
    let row: RemoteRow
    let model: RemoteSessionModel
    var skip = 0

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.row == rhs.row && lhs.model === rhs.model && lhs.skip == rhs.skip }

    var body: some View {
        switch row {
        case .user(let id, let text, let attachments, let state):
            RemoteUserBubble(id: id, text: text, attachments: attachments, state: state, model: model)
        case .turn(let turn):
            RemoteTurnView(turn: turn, skip: skip)
        case .notice(_, let text, let isError):
            RemoteNoticeRow(text: text, isError: isError)
        case .file(_, let path):
            RemoteMadeFile(path: path, model: model)
        }
    }
}

struct RemoteUserBubble: View {
    let id: String
    let text: String
    let attachments: [RemoteAttachment]
    let state: RemoteUserState
    let model: RemoteSessionModel
    @State private var taking = false
    @Environment(\.conversationActions) private var actions
    @Environment(\.inlineSelection) private var selection

    var body: some View {
        let group = "user-\(id)"
        let picking = PickingState(selection: selection, group: group).active
        VStack(alignment: .trailing, spacing: 6) {
            let images = attachments.filter(\.isImage)
            if !images.isEmpty {
                // In as many rows as they need: in one, four of them were wider than a phone, and the
                // whole timeline widened with them, cut off on both sides (#509).
                ThumbRows(spacing: 6, alignment: .trailing) { ForEach(images) { RemoteImageThumb(attachment: $0, model: model) } }
            }
            ForEach(attachments.filter { !$0.isImage }) { attachment in
                RemoteAttachmentCard(attachment: attachment, model: model)
            }
            if !text.isEmpty {
                QuotedText(text: text, pickId: id)
                    .environment(\.selectionGroup, group)
                    .bubbleText()
                    .opacity(state == .queued ? 0.6 : 1)
                    .contextMenu {
                        if state == .queued {
                            Button { take { await model.promote(queued: id) } } label: { Label("立即发送", systemImage: "paperplane") }
                            Button { take { await model.withdraw(queued: id, edit: true) } } label: { Label("取消", systemImage: "arrow.uturn.backward") }
                        }
                        // Picking from it in place, the long press is the text's.
                        if !picking {
                            Button { copyToPasteboard(text) } label: { Label("复制", systemImage: "doc.on.doc") }
                            Button { actions.present(.text(text)) } label: { Label("选择文本", systemImage: "selection.pin.in.out") }
                            if let quote = actions.quote {
                                Button { quote(text) } label: { Label("引用", systemImage: "quote.opening") }
                            }
                        }
                    }
            }
            footer
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 60)
    }

    /// What is still to happen to it, said in words: dimming alone reads as a failure.
    @ViewBuilder
    private var footer: some View {
        switch state {
        case .sent, .steered: EmptyView()
        case .sending:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("发送中…").font(.caption2).foregroundStyle(Palette.faint)
            }
        case .uncertain(let message):
            HStack(spacing: 10) {
                Text("不确定是否送达：\(message)").font(.caption).foregroundStyle(Palette.waiting)
                Button("移除") { model.dismiss(pending: id) }.font(.caption.weight(.semibold)).foregroundStyle(Palette.ink)
            }
        case .queued:
            HStack(spacing: 14) {
                Text("排队中，这一轮结束后发送").foregroundStyle(Palette.secondary)
                if taking {
                    ProgressView().controlSize(.mini).frame(minWidth: 44)
                } else {
                    Button("取消") { take { await model.withdraw(queued: id, edit: true) } }
                        .buttonStyle(.plain)
                        .foregroundStyle(Palette.ink)
                        .hitTarget()
                        .accessibilityHint("撤回这条消息，文字放回输入框")
                }
            }
            .font(.footnote)
            .frame(minHeight: 28)
        }
    }

    private func take(_ work: @escaping () async -> Void) {
        guard !taking else { return }
        Haptics.tap()
        taking = true
        Task {
            await work()
            taking = false
        }
    }
}

/// A picture a message carries, read from the computer it is on; opened full screen on a tap.
private struct RemoteImageThumb: View {
    let attachment: RemoteAttachment
    let model: RemoteSessionModel
    @State private var image: UIImage?
    @State private var failed = false
    @State private var viewing = false

    var body: some View {
        Group {
            if let image {
                Button { viewing = true } label: {
                    Picture(image: image)
                }
                .buttonStyle(.plain)
            } else if failed {
                Image(systemName: "photo").foregroundStyle(Palette.faint)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 96, height: 96)
        .background(Palette.field)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityLabel(Text(attachment.name))
        // Again when the computer comes back: it is read from there.
        .task(id: "\(attachment.id)-\(model.meta?.deviceOnline ?? true)") {
            guard image == nil else { return }
            failed = false
            if case .local(let data) = attachment.source {
                image = await Task.detached(priority: .userInitiated) { AnimatedPicture.picture(data) }.value
                failed = image == nil
                return
            }
            guard let data = try? await RemoteFileFetch.data(attachment, deviceId: model.deviceId, cwd: model.cwd),
                  let loaded = await Task.detached(priority: .userInitiated, operation: { AnimatedPicture.picture(data) }).value else { failed = true; return }
            image = loaded
        }
        .fullScreenCover(isPresented: $viewing) {
            if let image { ImageViewer(image: image, name: attachment.name) }
        }
    }
}

/// A document a message carries, shown in place on a tap: Markdown laid out, PDFs, Office documents.
private struct RemoteAttachmentCard: View {
    let attachment: RemoteAttachment
    let model: RemoteSessionModel
    @State private var open = false

    var body: some View {
        Button { Haptics.tap(); open = true } label: {
            FileCard(name: attachment.name, bytes: attachment.size).contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("打开预览"))
        .sheet(isPresented: $open) {
            RemoteFilePreviewSheet(file: .attachment(attachment, deviceId: model.deviceId, cwd: model.cwd), size: attachment.size)
        }
    }
}

/// A file the agent made on the computer: read from there when tapped.
struct RemoteMadeFile: View {
    let path: String
    let model: RemoteSessionModel
    @State private var open = false

    private var name: String { RemoteFileLinks.displayName(path) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("生成了文件").font(.footnote).foregroundStyle(Palette.secondary)
            Button { Haptics.tap(); open = true } label: {
                FileCard(name: name).contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("打开预览"))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $open) {
            RemoteFilePreviewSheet(file: .device(deviceId: model.deviceId, root: model.cwd, path: path))
        }
    }
}

/// In the composer's place while nothing can be sent: why, and the one thing to do about it.
private struct RemoteBlockBar: View {
    let text: String
    var action: (title: LocalizedStringKey, perform: () -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Text(text).font(.subheadline).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let action {
                Button(action.title) { Haptics.tap(); action.perform() }
                    .buttonStyle(.capsule(height: 36, fill: false))
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 9)
        .frame(minHeight: 54)
        .background(Palette.field, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }
}

/// Something the agent asks without waiting for the answer: a line to open it from.
private struct RemoteNoteLine: View {
    let request: RemoteRequest
    let open: () -> Void

    var body: some View {
        Button { Haptics.tap(); open() } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: request.isApproval ? "info.circle" : "questionmark.bubble").foregroundStyle(Palette.secondary)
                Text(request.line).foregroundStyle(Palette.ink).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary)
            }
            .font(.footnote)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
