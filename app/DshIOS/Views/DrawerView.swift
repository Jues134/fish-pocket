import os
import SwiftUI

/// The left drawer (the iPad sidebar) is for finding a session. One list: the feature rows
/// (插件 … 远程控制), the sessions under a header that carries the view menu (by time, by
/// workspace, by device), and 「已归档」 at the end. The app's name and the search button float
/// over its top, settings and the new conversation button over its bottom; search itself is a
/// page of its own over everything (docs/design/README.md 4.2).
struct DrawerView: View {
    /// `device` joins once the user has signed in to remote control: this phone, then each computer.
    enum GroupBy: String { case time, workspace, device }

    /// Where a session sits in the time view.
    enum Period: CaseIterable {
        case pinned, today, week, earlier

        var title: String {
            switch self {
            case .pinned: String(localized: "drawer.section.pinned", defaultValue: "置顶", comment: "Section header; the swipe action 置顶 is a verb")
            case .today: String(localized: "今天")
            case .week: String(localized: "本周")
            case .earlier: String(localized: "更早")
            }
        }
    }

    /// What it is drawn as: the sidebar (the drawer that slides out over the tab bar on an iPhone), the
    /// 会话 tab's list (search included), or 设置 → 已归档会话 (`archive()`).
    enum Style { case sidebar, sessions, archived }

    /// The pages of the 会话 tab's stack (`MainView`).
    enum Route: Hashable {
        /// The conversation `MainView` has open (`pushedSession`): one page for whichever it is.
        case conversation
    }

    @Environment(AppModel.self) private var app
    @EnvironmentObject private var engine: NodeEngine
    let selection: String?
    /// Where a new conversation from the top button goes: the current session's workspace.
    let workspace: Workspace?
    /// Tells the root view where session rows are: a swipe there is the row's.
    let rowFrames: DrawerRowFrames
    let select: (String) -> Void
    /// 新会话, where the person started the last one: this phone or a computer.
    let newSession: () -> Void
    /// A new conversation in that workspace of this phone.
    let newConversation: (Workspace) -> Void
    let openSchedules: () -> Void
    let openCordis: () -> Void
    let openSignIn: () -> Void
    /// Bumped to put the cursor in the search field (⌘K).
    var searchRequest = 0
    /// Open a session in a window of its own, where the system has windows.
    var openInWindow: ((String) -> Void)?
    /// Open a Mini App from its row, the drawer going as it opens.
    var openMiniApp: (String) -> Void = { MiniAppPresenter.open($0) }
    /// The sidebar is the drawer over the tab bar (an iPhone's): what the tabs and 探索 hold at hand
    /// (活动, 模型设置, 桌宠, 插件, 网页版, 快捷指令, 远程控制) is not in it. It is in zones: 连接器 and
    /// 操控手机 with no title, then Mini Apps (`miniAppRows`), Bot (`botRows`) and 会话, each under its
    /// own (`zoneHeader`).
    var style = Style.sidebar
    /// Whether the drawer is out; nil where this is not the drawer.
    var wake: DrawerWake?
    @State private var kept = KeptLines()

    @AppStorage("dsh.drawer.groupBy") private var groupBy = GroupBy.workspace
    /// Groups the user opened or closed, as JSON `{workspaceId: Bool}`.
    @AppStorage("dsh.drawer.expansion") private var expansionJSON = "{}"
    /// How many sessions each group shows beyond the base five.
    @State private var watermark: [String: Int] = [:]
    /// The sidebar's Mini Apps and Bot zones show every row, not the base five.
    @State private var allMiniApps = false
    @State private var allBots = false
    @State private var search = ""
    @State private var showInvites = false
    /// The search page is up; `searchShown` fades it, `searchActive` is the system field's focus.
    @State private var searchOpen = false
    @State private var searchShown = false
    @State private var searchActive = false
    @State private var remoteHits: [String: String] = [:]
    @State private var remoteMore = false
    @State private var searching = false
    @State private var phoneControl = PhoneControlService()
    @State private var miniApps = MiniAppStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var removingWorkspace: Workspace?
    @State private var showNewWorkspace = false
    /// Archived conversations the person asked to delete for good, waiting for the confirmation.
    @State private var deleting: DeleteRequest?
    @State private var deleteRunning = false

    private static let ungrouped = ""
    private static let baseRows = 5
    /// How many more sessions one tap on 「展开其余 n 个会话」 shows. The web adds five, which
    /// is too few for a tap here.
    private static let moreRows = 20
    private static let autoMaxRows = 50
    private static let searchLimit = 20

    var body: some View {
        Group {
            switch style {
            case .sidebar: sidebar
            case .sessions: sessionsTab
            case .archived: archivedPage
            }
        }
        .task(id: search) { await searchRemote() }
        .onChange(of: groupBy) { Haptics.select() }
        .onChange(of: selection) { revealSelection() }
        .onChange(of: selectionRowGroupId) { revealSelection() }
        .confirmationDialog("删除「\(removingWorkspace?.displayTitle ?? "")」？", isPresented: Binding(get: { removingWorkspace != nil }, set: { if !$0 { removingWorkspace = nil } }), titleVisibility: .visible) {
            Button("删除工作区", role: .destructive) {
                if let workspace = removingWorkspace {
                    Task { await app.perform { try await app.client.call("workspace/delete", ["request": ["workspaceId": .string(workspace.id)]]) } }
                }
            }
        } message: {
            Text("文件夹和会话都会保留，会话移到「未分组」。")
        }
        .sheet(isPresented: $showNewWorkspace) { NewWorkspaceView().sheetNotices() }
    }

    private var sidebar: some View {
        NavigationStack {
            List {
                connectorsRow
                if app.fishPocket.phoneControlEntry { phoneControlRow }
                miniAppRows
                botRows
                sessionsHeader
                if app.remote.expired { remoteExpiredRow }
                if grouping == .time { timeList } else { groupList }
            }
            .sessionList()
            // Both bars float: the list scrolls under them, up to the screen's edges.
            .floatingBars(top: topBar, bottom: bottomBar)
            .background(Palette.background)
            // 操控手机's row says whether iCTRL runs; it changes while the user is in iCTRL. Whether the
            // row is there at all is the service's call (`loadAppOptions`).
            .task { await phoneControl.refresh() }
            .task { await app.fishPocket.loadAppOptions() }
            .task(id: scenePhase) {
                if scenePhase == .active { await app.fishPocket.loadInviteStatus() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await phoneControl.refresh() }
                    Task { await app.fishPocket.loadAppOptions() }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .onChange(of: searchRequest) { openSearch() }
        .sheet(isPresented: $showInvites) {
            SheetStack { FishPocketInvitePage() }.inkTint().sheetNotices()
        }
        .fullScreenCover(isPresented: $searchOpen, onDismiss: { search = "" }) { searchPage }
    }

    // MARK: On the tab bar

    /// The 会话 tab: the sessions alone, under a small title. What the sidebar also holds has tabs
    /// of its own (Bot, 工具); the view menu and a new conversation are in the bar, and the system's
    /// search field is above the list, shown by pulling down.
    /// The stack around it is the shell's, which pushes the conversation.
    private var sessionsTab: some View {
        List {
            if !search.trimmingCharacters(in: .whitespaces).isEmpty {
                searchResults
            } else {
                if let engineStatus {
                    Text(engineStatus).font(.footnote).foregroundStyle(Palette.secondary).padding(.horizontal, 12).plainRow()
                }
                if app.remote.expired { remoteExpiredRow }
                if grouping == .time { timeList } else { groupList }
            }
        }
        .sessionList()
        .background(Palette.background)
        .tabEdgesSoftened()
        .navigationTitle(Self.sessionsTitle)
        // A small title, as every tab's: a large one only takes room.
        .navigationBarTitleDisplayMode(.inline)
        // The system's field in the bar, out of sight above the list until it is pulled down; what
        // is typed turns the list into the matches.
        .searchable(text: $search, isPresented: $searchActive, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索会话")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        // ⌘F and the like.
        .onChange(of: searchRequest) { searchActive = true }
        #if DEBUG
        .task { await ListPerf.run { "\(groups.count) groups, \(remote.listed().count) sessions on computers, by \(grouping)" } }
        #endif
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { viewMenu(compact: true) }
            ToolbarItem(placement: .topBarTrailing) {
                newConversationControl {
                    NewSessionIcon(starting: app.startingSession)
                }
                .accessibilityLabel(app.startingSession ? Text("正在新建会话") : Text("新会话"))
            }
        }
    }

    /// The 会话 tab's name and title: the whole list, so plural where a language says so.
    static var sessionsTitle: String {
        String(localized: "tab.sessions", defaultValue: "会话", comment: "Tab and page title: the list of all sessions")
    }

    // MARK: Header and footer

    /// The app's name, and search one tap away. No fill of its own: the list shows through.
    private var topBar: some View {
        HStack(spacing: 8) {
            Text(verbatim: "Fish Pocket").font(.title2.weight(.bold)).foregroundStyle(Palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if app.fishPocket.invitesOpen {
                Button {
                    Haptics.tap()
                    Task {
                        if !app.fishPocket.signedIn { await FishPocketGate.signInPage(app) }
                        showInvites = app.fishPocket.signedIn && app.fishPocket.invitesOpen
                    }
                } label: {
                    Image(systemName: "gift").font(.body.weight(.medium)).foregroundStyle(Palette.ink)
                        .frame(width: 44, height: 44)
                        .floatingGlass(in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("邀请好友")
            }
            Button { Haptics.tap(); openSearch() } label: {
                Image(systemName: "magnifyingglass").font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink)
                    .frame(width: 44, height: 44)
                    .floatingGlass(in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("搜索会话")
        }
        .padding(.leading, 20)
        .padding(.trailing, 12)
        .padding(.top, 6)
        .padding(.bottom, 6)
        // A bar, as the system's are: its controls have fixed sizes and do not grow without limit.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    // MARK: Search

    /// Search is a page of its own over everything, not a field in the drawer: the system's
    /// search field (in glass at the bottom from iOS 26, in the bar before) and the matches.
    /// It fades in over the drawer rather than sliding up as a cover does.
    private var searchPage: some View {
        NavigationStack {
            List {
                if !search.trimmingCharacters(in: .whitespaces).isEmpty { searchResults }
            }
            .sessionList()
            .overlay(alignment: .top) {
                if search.trimmingCharacters(in: .whitespaces).isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(Palette.ink)
                        Text("搜索会话标题和消息内容").font(.subheadline).foregroundStyle(Palette.secondary)
                    }
                    .padding(.top, 96)
                    .accessibilityElement(children: .combine)
                }
            }
            .background(Palette.background)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, isPresented: $searchActive, prompt: "搜索会话")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .searchFieldAtBottom()
            .modifier(SearchPageClose(action: closeSearch))
        }
        .inkTint()
        .opacity(searchShown ? 1 : 0)
        .presentationBackground(.clear)
        .onAppear { withAnimation(.easeOut(duration: 0.2)) { searchShown = true } }
        // The field's own ✕ (取消 before iOS 26) is the way out.
        .onChange(of: searchActive) { if !searchActive { closeSearch() } }
    }

    private func openSearch() {
        guard !searchOpen else { return }
        searchActive = true
        withoutAnimation { searchOpen = true }
    }

    private func closeSearch() {
        guard searchOpen, searchShown else { return }
        searchActive = false
        withAnimation(.easeIn(duration: 0.15)) { searchShown = false } completion: {
            search = ""
            withoutAnimation { searchOpen = false }
        }
    }

    /// Opens a session from any list here. From the search page, the page goes at once:
    /// the drawer under it is closing too.
    private func open(_ id: String) {
        if searchOpen {
            search = ""
            searchShown = false
            searchActive = false
            withoutAnimation { searchOpen = false }
        } else if style == .sessions, searchActive || !search.isEmpty {
            // The 会话 tab's own field: back from the conversation, the list is whole again.
            clearFocusedSearchField()
            search = ""
            searchActive = false
        }
        select(id)
    }

    /// The cover's own slide is not wanted: the page fades.
    private func withoutAnimation(_ change: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }

    // MARK: Footer

    /// Over the list's bottom: settings (the account's picture once signed in) and the new
    /// conversation button, the one filled control here. The engine shows only when it is not running.
    private var bottomBar: some View {
        HStack(spacing: 10) {
            settingsButton
            if let engineStatus {
                Text(engineStatus).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            newConversationButton
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var newConversationButton: some View {
        newConversationControl { newConversationLabel }
    }

    /// Straight to the page a conversation starts on, where the device is chosen (`NewSessionDeviceChip`).
    private func newConversationControl(@ViewBuilder label: () -> some View) -> some View {
        // A computer needs nothing of this phone's engine.
        let waits = app.workspaces.isEmpty && RemoteStarts.shared.next == nil
        return Button(action: newSession) { label() }
            .buttonStyle(.plain)
            .disabled(waits || app.startingSession)
            .opacity(waits ? 0.4 : 1)
    }

    private var newConversationLabel: some View {
        HStack(spacing: 8) {
            NewSessionIcon(starting: app.startingSession)
            Text("新会话").lineLimit(1).fixedSize()
        }
        .font(.callout.weight(.semibold))
        .foregroundStyle(Palette.onInk)
        .tint(Palette.onInk)
        .padding(.horizontal, 18)
        .frame(minHeight: 46)
        .background(Palette.ink, in: Capsule())
        .contentShape(Capsule())
        .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
    }

    /// The Bot zone: the five Bots or groups whose chats moved last, the rest a tap away in place.
    /// Not there while there is none to list (the plugin off or still starting).
    @ViewBuilder
    private var botRows: some View {
        let entries = botEntries
        if !entries.isEmpty {
            zoneHeader(Text("Bot"))
            ForEach(allBots ? entries : Array(entries.prefix(Self.baseRows))) { recentBotRow($0) }
            if entries.count > Self.baseRows { zoneMoreRow($allBots) }
        }
    }

    /// The Bots and groups, the one that moved last first, hidden ones left out; any that never
    /// moved come after those that did, in the team's order.
    private var botEntries: [BotListEntry] {
        let team = app.botTeam
        guard team.status == .ready else { return [] }
        let entries = team.bots.filter { !$0.hidden }.map(BotListEntry.bot) + team.rooms.filter { !$0.hidden }.map(BotListEntry.room)
        let dated = entries.enumerated().map { (at: team.activeAt($0.element) ?? .distantPast, order: -$0.offset, entry: $0.element) }
        return dated.sorted { ($0.at, $0.order) > ($1.at, $1.order) }.map(\.entry)
    }

    /// A Bot's chat or a group, opened on the Bot tab: its face where the rows above have their
    /// icon, and on the right what it waits for, that it has news, or when it last moved.
    private func recentBotRow(_ entry: BotListEntry) -> some View {
        let team = app.botTeam
        let route: BotRoute, name: String, waiting: Bool
        switch entry {
        case .bot(let bot): (route, name, waiting) = (.bot(bot.id), bot.name, team.pendingCount(of: bot) > 0)
        case .room(let room): (route, name, waiting) = (.room(room.id), team.name(of: room), team.roomPaused(room))
        }
        return Button { Haptics.tap(); team.openRequest = BotOpenRequest(route: route) } label: {
            HStack(spacing: 12) {
                Group {
                    switch entry {
                    case .bot(let bot): BotAvatar(bot: bot, size: 24)
                    case .room(let room): RoomAvatar(room: room, size: 24)
                    }
                }
                .frame(width: 22)
                Text(name).font(.subheadline).foregroundStyle(Palette.ink).lineLimit(1)
                Spacer(minLength: 4)
                if waiting {
                    Text("等你处理").font(.caption.weight(.medium)).foregroundStyle(Palette.waiting)
                } else {
                    if app.completionUnread.contains(entry.sessionId) {
                        Circle().fill(Palette.ink).frame(width: 7, height: 7).accessibilityLabel("有新消息")
                    }
                    if let at = team.activeAt(entry) { Text(Self.relative(at)).font(.caption).foregroundStyle(Palette.faint) }
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .plainRow()
    }

    /// What the agent can reach: services over MCP (GitHub, Notion…) and, as a category of their
    /// own, this phone's device capabilities. The MCP services come with the Bot plugin but every
    /// conversation gets their tools, so the way in is here, not only in the Bot team's settings.
    /// The row is always there: the device capabilities need no plugin, and if this row is hard to
    /// find they are simply never switched on (docs/native-services.md §5.5).
    private var connectorsRow: some View {
        let team = app.botTeam
        let connected = team.status == .ready ? team.connectors.filter { $0["state"].string == "ready" }.count : 0
        return Button { Haptics.tap(); app.connectorsRequest = UUID() } label: {
            HStack(spacing: 12) {
                Image(systemName: "point.3.connected.trianglepath.dotted").font(.callout).foregroundStyle(Palette.ink).frame(width: 22)
                Text("连接器").font(.subheadline).foregroundStyle(Palette.ink)
                Spacer()
                Text(connected > 0 ? String(localized: "\(connected) 个已连接") : String(localized: "服务和本机能力")).font(.footnote).foregroundStyle(Palette.secondary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.bottom, 2)
        .plainRow()
    }

    /// The Mini Apps zone: the five the person made last, the rest a tap away in place. Only their own:
    /// the examples are not theirs and stay on the Mini Apps page, which the zone's one row opens
    /// while they have made none. The pinned one is a tab here, no row of its own.
    @ViewBuilder
    private var miniAppRows: some View {
        let mine = miniApps.mine
        zoneHeader(Text(MiniAppsPage.tabTitle))
            .task { miniApps.loadIfNeeded() }
        if mine.isEmpty {
            miniAppsRow
        } else {
            ForEach(allMiniApps ? mine : Array(mine.prefix(Self.baseRows))) { recentMiniAppRow($0) }
            if mine.count > Self.baseRows { zoneMoreRow($allMiniApps) }
        }
    }

    /// With no Mini App of the person's own: the Mini Apps page, its examples and ideas.
    private var miniAppsRow: some View {
        Button { Haptics.tap(); app.miniAppsRequest = UUID() } label: {
            HStack(spacing: 12) {
                Image(systemName: "apps.iphone").font(.callout).foregroundStyle(Palette.ink).frame(width: 22)
                Text("小工具和小游戏").font(.subheadline).foregroundStyle(Palette.ink)
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .plainRow()
    }

    /// One of the person's Mini Apps: full screen over everything, the drawer gone behind it.
    private func recentMiniAppRow(_ miniApp: MiniApp) -> some View {
        Button { Haptics.tap(); openMiniApp(miniApp.id) } label: {
            HStack(spacing: 12) {
                MiniAppIcon(miniApp, size: 22)
                Text(miniApp.name).font(.subheadline).foregroundStyle(Palette.ink).lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .plainRow()
        .contextMenu { MiniAppPinButton(app: miniApp) }
    }

    /// 操控手机: the agent taps and reads other apps through iCTRL, which the user installs
    /// themselves. One of the app's main features, so a row of its own; it says whether the
    /// service is up.
    private var phoneControlRow: some View {
        Button { Haptics.tap(); app.phoneControlRequest = UUID() } label: {
            HStack(spacing: 12) {
                Image(systemName: "hand.tap").font(.callout).foregroundStyle(Palette.ink).frame(width: 22)
                Text("操控手机").font(.subheadline).foregroundStyle(Palette.ink)
                Spacer()
                if phoneControl.state == .running {
                    HStack(spacing: 5) {
                        Circle().fill(.green).frame(width: 7, height: 7)
                        Text("运行中")
                    }
                    .font(.footnote).foregroundStyle(Palette.secondary)
                } else {
                    Text("让智能体点按其他 App").font(.footnote).foregroundStyle(Palette.secondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.bottom, 2)
        .plainRow()
    }

    /// What the 远程控制 row on the 探索 tab says beside its name.
    static func remoteControlNote(_ remote: RemoteStore) -> String {
        if remote.expired { return String(localized: "重新登录") }
        // Signed in with no computer on the account yet (or the last one removed): the same invitation.
        guard remote.signedIn, !remote.devices.isEmpty else { return String(localized: "连接电脑") }
        let online = remote.devices.filter(\.online).count
        return online > 0 ? String(localized: "\(online) 台在线") : String(localized: "电脑离线")
    }

    /// A zone of the sidebar starts here: a line under the zone before, then the zone's title,
    /// darker than the names of the groups under 会话 (`groupLine`).
    private func zoneHeader(_ title: Text, @ViewBuilder trailing: () -> some View = { EmptyView() }) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(Palette.stroke).frame(height: 1)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .accessibilityHidden(true)
            HStack(spacing: 8) {
                title.font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                trailing()
            }
            .padding(.leading, SessionMark.edge)
            .padding(.trailing, 4)
            .frame(minHeight: 32)
        }
        .plainRow()
    }

    /// Under a zone's first five rows: the rest of them in place, then 「收起」.
    private func zoneMoreRow(_ all: Binding<Bool>) -> some View {
        Button {
            Haptics.select()
            withAnimation(.snappy(duration: 0.2)) { all.wrappedValue.toggle() }
        } label: {
            Text(all.wrappedValue ? "收起" : "查看全部")
                .font(.footnote)
                .foregroundStyle(Palette.secondary)
                .padding(.leading, 46)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .plainRow()
    }

    /// The sessions' zone: the view menu sits with the sessions it arranges.
    private var sessionsHeader: some View {
        zoneHeader(Text(Self.sessionsTitle)) { viewMenu() }
    }

    /// `compact`: an icon alone, for the 会话 tab's bar.
    private func viewMenu(compact: Bool = false) -> some View {
        Menu {
            Picker("分组方式", selection: Binding(get: { grouping }, set: { groupBy = $0 })) {
                Label("按时间", systemImage: "clock").tag(GroupBy.time)
                Label(hasComputers ? "按项目" : "按工作区", systemImage: "folder").tag(GroupBy.workspace)
                if hasComputers { Label("按设备", systemImage: "laptopcomputer.and.iphone").tag(GroupBy.device) }
            }
            .pickerStyle(.inline)
            Button { showNewWorkspace = true } label: { Label("添加工作区", systemImage: "folder.badge.plus") }
            if hasComputers {
                Button { app.remoteSessionRequest = RemoteSessionTarget() } label: { Label("在电脑上新建会话", systemImage: "laptopcomputer") }
            }
        } label: {
            if compact {
                Image(systemName: "line.3.horizontal.decrease")
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "line.3.horizontal.decrease")
                    Text(groupingTitle)
                }
                .font(.footnote)
                .foregroundStyle(Palette.secondary)
                .padding(.horizontal, 8)
                .hitTarget()
            }
        }
        // Plain: from iOS 26 the system otherwise puts a grey capsule under the label in the sidebar.
        .buttonStyle(.plain)
        .accessibilityLabel("视图选项")
        .accessibilityValue(groupingTitle)
    }

    private var groupingTitle: String {
        switch grouping {
        case .time: String(localized: "按时间")
        case .workspace: hasComputers ? String(localized: "按项目") : String(localized: "按工作区")
        case .device: String(localized: "按设备")
        }
    }

    /// 模型设置 on a tap, in a sheet over the drawer as 连接器 opens (设置 itself is the 探索 tab's
    /// gear). Holding it reaches what is not about finding a session:
    /// automations (also in settings), the Cordis panel, signing in.
    /// Signed in, it is Platform's picture, as the web sidebar's account button is.
    private var settingsButton: some View {
        Menu {
            Button(action: openModelSettings) { Label("模型设置", systemImage: "cpu") }
            Button(action: openSchedules) {
                if let count = app.scheduleCount, count > 0 {
                    Label("自动化（\(count)）", systemImage: "clock")
                } else {
                    Label("自动化", systemImage: "clock")
                }
            }
            if !app.cordis.rows.isEmpty {
                Button(action: openCordis) {
                    if app.cordis.runningCount > 0 {
                        Label("Cordis 插件（\(app.cordis.runningCount) 运行中）", systemImage: "shippingbox")
                    } else {
                        Label("Cordis 插件", systemImage: "shippingbox")
                    }
                }
            }
            if !app.account.signedIn {
                Button(action: openSignIn) { Label("登录", systemImage: "person") }
            }
        } label: {
            Group {
                if app.account.signedIn {
                    AccountAvatar(url: app.account.profileValue?["avatarUrl"].string.flatMap(URL.init(string:)), size: 38)
                } else {
                    Image(systemName: "slider.horizontal.3").font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink)
                }
            }
            .frame(width: 46, height: 46)
            .floatingGlass(in: Circle())
            .contentShape(Circle())
        } primaryAction: {
            openModelSettings()
        }
        // Plain: from iOS 26 the system otherwise rings the glass circle with a grey one of its own.
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accountTitle))
    }

    private func openModelSettings() {
        Haptics.tap()
        app.modelSettingsRequest = UUID()
    }

    private var accountTitle: String {
        guard app.account.signedIn else { return String(localized: "模型设置") }
        let profile = app.account.profileValue
        return profile?["name"].string ?? profile?["contact"].string ?? String(localized: "已登录 DeepSeek")
    }

    private var engineStatus: String? {
        switch engine.phase {
        case .starting: String(localized: "引擎启动中")
        case .running: nil
        case .exited(let code): String(localized: "引擎已退出（\(code)）")
        case .unsupported: String(localized: "这台设备运行不了引擎")
        }
    }

    // MARK: Groups

    /// Sessions in list order, of this phone's engine or on the computers. A line of the list keeps
    /// where it is in them, not a copy of the session: there can be thousands.
    private enum Rows {
        case local([SessionSummary])
        case remote([RemoteSession])

        var count: Int {
            switch self {
            case .local(let sessions): sessions.count
            case .remote(let sessions): sessions.count
            }
        }

        var isEmpty: Bool { count == 0 }

        /// What the shell selects the session by.
        func id(at index: Int) -> String {
            switch self {
            case .local(let sessions): sessions[index].id
            case .remote(let sessions): RemoteStore.selection(sessions[index].id)
            }
        }

        func contains(_ id: String) -> Bool {
            switch self {
            case .local(let sessions): sessions.contains { $0.id == id }
            case .remote(let sessions): RemoteStore.sessionId(of: id).map { own in sessions.contains { $0.id == own } } ?? false
            }
        }
    }

    /// One line of the list. The list is one flat run of these, and each is drawn as exactly one
    /// view (`drawn`): the system then goes by their ids alone and builds only what is on screen.
    /// Lines nested by group, or drawn as now one view and now several, all have to be built at
    /// every change just to be counted: 300 workspaces took a quarter of a second each time.
    private struct Line: Identifiable {
        enum Kind {
            case header(SessionGroup, open: Bool)
            case session(Rows, Int, Look)
            case more(SessionGroup, shown: Int)
            case period(Period)
            /// A group open with nothing in it.
            case nothing
        }

        /// What a session's line says beside its title: nothing its group already says.
        enum Look {
            /// In a workspace's or a project's group.
            case titled
            /// In a machine's group: its place too.
            case placed
            /// In no group: its place, and whose machine once there are several.
            case flat
            /// The same where the machine goes without saying.
            case placedFlat
        }

        let id: String
        let kind: Kind
    }

    /// The drawer's list as it was when last out. Away, a long one is left as it was: it is off the
    /// screen, and comparing thousands of lines at each change costs as much there as on the page.
    private final class KeptLines {
        var lines: [Line] = []
        var grouping: GroupBy?
    }

    private static let keptFrom = 200

    private func current(_ make: () -> [Line]) -> [Line] {
        guard let wake else { return make() }
        if !wake.out, kept.lines.count > Self.keptFrom, kept.grouping == grouping { return kept.lines }
        kept.lines = make()
        kept.grouping = grouping
        return kept.lines
    }

    private struct LineView: View {
        let list: DrawerView
        let line: Line
        var body: some View { list.drawn(line) }
    }

    private struct SessionGroup: Identifiable {
        let id: String
        var workspace: Workspace?
        /// A computer's own group, or the computer a project group is on.
        var device: RemoteDevice?
        var project: RemoteProject?
        /// The group of this phone, in the device view.
        var isPhone = false
        let title: String
        var symbol = "folder"
        let rows: Rows
        /// Its rows say where each session is: a group by machine does not.
        var look = Line.Look.titled
    }

    private var remote: RemoteStore { app.remote }

    /// There is a computer to arrange the list by; an account with none on it yet is none.
    private var hasComputers: Bool { !remote.devices.isEmpty }

    /// Some session of the list is on a computer: only then does each say whose it is. Those of this
    /// phone alone are all its own agent's, which goes without saying.
    private var marks: Bool { !remote.active.isEmpty }

    /// The stored choice, as far as it applies: 按设备 only means something with computers.
    private var grouping: GroupBy { groupBy == .device && !hasComputers ? .workspace : groupBy }

    private var groups: [SessionGroup] { grouping == .device ? deviceGroups : placeGroups }

    /// One group per workspace in host order, then 「未分组」 when it has members; then each
    /// project on a computer, most recently used first. A project is a folder on one machine:
    /// two machines' projects of the same name stay two groups, each saying whose it is.
    private var placeGroups: [SessionGroup] {
        // The Bots' own sessions are already left out (`sessions(in:)`), so the Bot team's
        // workspace shows only the user's own conversations there: the team can be moved to
        // a workspace the user also works in. Left with none, it is no group of its own.
        let team = app.botTeam.teamWorkspaceId
        var result = app.workspaces.compactMap { workspace -> SessionGroup? in
            let rows = app.sessions(in: workspace)
            if workspace.id == team, rows.isEmpty { return nil }
            return SessionGroup(id: workspace.id, workspace: workspace, title: workspace.displayTitle, rows: .local(rows))
        }
        let loose = app.sessions(in: nil)
        if !loose.isEmpty { result.append(SessionGroup(id: Self.ungrouped, title: String(localized: "未分组"), rows: .local(loose))) }
        guard remote.signedIn else { return result }
        // Grouped once a change, not at every redraw: thousands of sessions on a few computers.
        let byProject = remote.byProject
        let projects = remote.projects.filter { byProject[$0.id] != nil }
            .sorted { (byProject[$0.id]?.first?.sortAt ?? .distantPast) > (byProject[$1.id]?.first?.sortAt ?? .distantPast) }
        for project in projects {
            result.append(SessionGroup(id: Self.groupId(project: project.id), device: remote.device(project.deviceId), project: project,
                                       title: project.name, rows: .remote(byProject[project.id] ?? [])))
        }
        for device in remote.devices {
            let rows = (byProject[""] ?? []).filter { $0.deviceId == device.id }
            if !rows.isEmpty {
                result.append(SessionGroup(id: Self.groupId(looseOn: device.id), device: device, title: String(localized: "未分组"), rows: .remote(rows)))
            }
        }
        return result
    }

    /// This phone (named for what it is: iPhone, iPhone Duo, iPad), then each computer of the account.
    private var deviceGroups: [SessionGroup] {
        let listed = remote.listed()
        return [SessionGroup(id: Self.groupId(device: ""), isPhone: true, title: ThisDevice.name, symbol: ThisDevice.symbol, rows: .local(timeRows), look: .placed)]
            + remote.devices.map { device in
                SessionGroup(id: Self.groupId(device: device.id), device: device, title: device.name, symbol: device.symbol,
                             rows: .remote(listed.filter { $0.deviceId == device.id }), look: .placed)
            }
    }

    private static func groupId(project: String) -> String { "remote-project:" + project }
    private static func groupId(looseOn device: String) -> String { "remote-loose:" + device }
    /// This phone's is the empty one.
    private static func groupId(device: String) -> String { "device:" + device }

    @ViewBuilder
    private var groupList: some View {
        let lines = current { groupLines }
        if lines.isEmpty { emptyRow("暂无会话") }
        ForEach(lines) { LineView(list: self, line: $0) }
    }

    private var groupLines: [Line] {
        let expansion = expansion
        var lines: [Line] = []
        for group in groups {
            let open = expansion[group.id] ?? true
            lines.append(Line(id: "header:" + group.id, kind: .header(group, open: open)))
            guard open else { continue }
            if group.rows.isEmpty {
                lines.append(Line(id: "nothing:" + group.id, kind: .nothing))
                continue
            }
            let shown = shownCount(group)
            for index in 0..<shown { lines.append(Line(id: group.rows.id(at: index), kind: .session(group.rows, index, group.look))) }
            if group.rows.count > Self.baseRows { lines.append(Line(id: "more:" + group.id, kind: .more(group, shown: shown))) }
        }
        return lines
    }

    /// A line as the list draws it: always one view, whatever is in it (see `Line`).
    private func drawn(_ line: Line) -> some View {
        var id: String?
        if case .session = line.kind { id = line.id }
        return HStack(spacing: 0) { content(of: line) }
            .listed(id: id, current: id != nil && id == marked, frames: rowFrames,
                    swipe: { swipeActions(line) }, menu: { menu(of: line) })
    }

    @ViewBuilder
    private func content(of line: Line) -> some View {
        switch line.kind {
        case .header(let group, let open): groupHeader(group, open: open)
        case .session(.local(let sessions), let index, let look):
            let session = sessions[index]
            rowContent(session, subtitle: look == .titled ? nil : placeLine(of: session), phoneTag: look == .flat && marks)
        case .session(.remote(let sessions), let index, let look):
            let session = sessions[index]
            remoteContent(session, machine: look == .flat, detail: look == .titled ? nil : remote.place(of: session))
        case .more(let group, let shown): moreRow(group, shown: shown)
        case .period(let period):
            Text(period.title)
                .foregroundStyle(Palette.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .groupLine()
                .accessibilityAddTraits(.isHeader)
        case .nothing:
            Text("暂无会话")
                .font(.footnote)
                .foregroundStyle(Palette.faint)
                .padding(.leading, titleEdge)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func swipeActions(_ line: Line) -> some View {
        switch line.kind {
        case .session(.local(let sessions), let index, _): swipeActions(sessions[index])
        case .session(.remote(let sessions), let index, _): swipeActions(sessions[index])
        default: EmptyView()
        }
    }

    @ViewBuilder
    private func menu(of line: Line) -> some View {
        switch line.kind {
        case .header(let group, _): menu(of: group)
        case .session(.local(let sessions), let index, _): menu(for: sessions[index])
        case .session(.remote(let sessions), let index, _): menu(for: sessions[index])
        default: EmptyView()
        }
    }

    /// A tap folds the group; holding it starts a session there or manages the workspace.
    private func groupHeader(_ group: SessionGroup, open: Bool) -> some View {
        let holdsCurrent = marked.map(group.rows.contains) ?? false
        let offline = group.device?.online == false
        return Button {
            Haptics.select()
            withAnimation(.snappy(duration: 0.2)) { setExpanded(group, !open) }
        } label: {
            HStack(spacing: 5) {
                // A project goes by its name alone; a machine also by what it is.
                if group.symbol != "folder" { Image(systemName: group.symbol).font(.caption.weight(.semibold)) }
                Text(group.title).lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Palette.faint)
                    .rotationEffect(.degrees(open ? 90 : 0))
                Spacer(minLength: 8)
                // A project says which computer it is on; a computer says when it is away.
                if let device = group.device {
                    if grouping == .device {
                        if offline { Text("离线").font(.caption).foregroundStyle(Palette.faint) }
                    } else {
                        MachineTag(name: device.name, symbol: device.symbol, dimmed: offline)
                    }
                }
            }
            // Folded over the conversation that is open: the name stands for it.
            .foregroundStyle(holdsCurrent && !open ? Palette.ink : offline ? Palette.faint : Palette.secondary)
            .groupLine()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(group.device.map { grouping == .device ? group.title : "\(group.title)，\($0.name)" } ?? group.title))
        .accessibilityValue(open ? Text("已展开") : Text("已收起"))
    }

    @ViewBuilder
    private func menu(of group: SessionGroup) -> some View {
        if let workspace = group.workspace {
            // New conversations stay out of the Bot team's workspace (see `MainView.workspace`).
            let team = workspace.id == app.botTeam.teamWorkspaceId
            if !team {
                Button { setExpanded(group, true); newConversation(workspace) } label: { Label("新会话", systemImage: "square.and.pencil") }
            }
            Button { app.renameRequest = RenameRequest(target: .workspace(workspace.id), initial: workspace.displayTitle) } label: { Label("重命名", systemImage: "pencil") }
            Button { copyToPasteboard(workspace.path); app.showToast(String(localized: "已复制"), tone: .success) } label: { Label("复制路径", systemImage: "doc.on.doc") }
            // The Bots work in it: the team's own settings move them elsewhere first.
            if !team {
                Button(role: .destructive) { removingWorkspace = workspace } label: { Label("删除工作区", systemImage: "trash") }
            }
        } else if let device = group.device {
            Button { app.remoteSessionRequest = RemoteSessionTarget(deviceId: device.id, projectId: group.project?.id) } label: {
                Label("新会话", systemImage: "square.and.pencil")
            }
            .disabled(!device.online)
            if let project = group.project {
                Button { copyToPasteboard(project.path); app.showToast(String(localized: "已复制"), tone: .success) } label: { Label("复制路径", systemImage: "doc.on.doc") }
            }
            Button { app.remoteRequest = UUID() } label: { Label("管理电脑", systemImage: "laptopcomputer.and.iphone") }
        } else if group.isPhone, let target = workspace ?? app.workspaces.first {
            Button { newConversation(target) } label: { Label("新会话", systemImage: "square.and.pencil") }
        }
    }

    /// 「展开其余 n 个会话」 twenty at a time (all when twenty or fewer remain), then 「收起」.
    private func moreRow(_ group: SessionGroup, shown: Int) -> some View {
        let hidden = group.rows.count - shown
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                if hidden > 0 {
                    watermark[group.id] = hidden <= Self.moreRows ? group.rows.count : shown + Self.moreRows
                } else {
                    watermark[group.id] = nil
                }
            }
        } label: {
            Text(hidden > 0 ? "展开其余 \(hidden) 个会话" : "收起")
                .font(.footnote)
                .foregroundStyle(Palette.secondary)
                .padding(.leading, titleEdge)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The base five, raised (up to fifty) to keep the current, running and waiting sessions in view.
    private func shownCount(_ group: SessionGroup) -> Int {
        if let explicit = watermark[group.id] { return min(explicit, group.rows.count) }
        var count = min(Self.baseRows, group.rows.count)
        for index in count..<max(count, min(group.rows.count, Self.autoMaxRows)) {
            let active: Bool = switch group.rows {
            case .local(let sessions): sessions[index].running || app.isWaiting(sessions[index].id)
            case .remote(let sessions): sessions[index].deviceOnline && (sessions[index].working || sessions[index].waiting)
            }
            if active || (selection != nil && group.rows.id(at: index) == selection) { count = index + 1 }
        }
        return count
    }

    private var expansion: [String: Bool] {
        (try? JSONDecoder().decode([String: Bool].self, from: Data(expansionJSON.utf8))) ?? [:]
    }

    /// Groups start open (the web opens only the current one; on a phone every
    /// workspace should be a glance away, and each shows five rows); a group the
    /// user closed stays closed, the current session's included, until they open it
    /// or switch to a session inside it (`revealSelection`).
    private func isExpanded(_ group: SessionGroup) -> Bool {
        expansion[group.id] ?? true
    }

    /// The session whose row is marked as the one open: `selection`, while it is on screen.
    /// The list still keeps it in view (`shownCount`, `revealSelection`) when it is not.
    private var marked: String? { selection }

    /// The group whose rows show the current session. A new conversation is blank and
    /// in none until its first message, when it shows up here.
    /// Asked at every redraw, so looked up, not searched for in the groups.
    private var selectionRowGroupId: String? {
        guard grouping != .time, let selection else { return nil }
        if let id = RemoteStore.sessionId(of: selection) {
            guard remote.signedIn, let session = remote.sessions[id], !session.archived, remote.device(session.deviceId) != nil else { return nil }
            if grouping == .device { return Self.groupId(device: session.deviceId) }
            return session.projectId.map { Self.groupId(project: $0) } ?? Self.groupId(looseOn: session.deviceId)
        }
        let workspace = app.workspace(of: selection)
        guard app.sessions(in: workspace).contains(where: { $0.id == selection }) else { return nil }
        return grouping == .device ? Self.groupId(device: "") : workspace?.id ?? Self.ungrouped
    }

    /// Opens the group of a session just switched to (a new conversation's is its
    /// workspace's), or of one that just showed up in a group, so it shows where it lives.
    private func revealSelection() {
        guard grouping != .time, let selection else { return }
        // A blank conversation is in no row yet: its place is its workspace, or this phone in the device view.
        let home = grouping == .device ? (RemoteStore.sessionId(of: selection) == nil ? "device:" : nil) : app.workspace(of: selection)?.id
        guard let id = selectionRowGroupId ?? home, let group = groups.first(where: { $0.id == id }), !isExpanded(group) else { return }
        setExpanded(group, true)
    }

    private func setExpanded(_ group: SessionGroup, _ open: Bool) {
        var next = expansion
        next[group.id] = open
        if !open { watermark[group.id] = nil }
        if let data = try? JSONEncoder().encode(next), let text = String(data: data, encoding: .utf8) { expansionJSON = text }
    }

    // MARK: Time list, archive and search

    @ViewBuilder
    private var timeList: some View {
        let lines = current { timeLines }
        if lines.isEmpty { emptyRow("暂无会话") }
        ForEach(lines) { LineView(list: self, line: $0) }
    }

    /// Every session, this phone's and the computers': pinned, then most recent, under the day or
    /// week it is from. Sorted by what decides the order alone (as `RemoteStore.ordered`).
    private var timeLines: [Line] {
        let local = Rows.local(timeRows), away = Rows.remote(remote.signedIn ? remote.listed() : [])
        var keys: [(pinned: Bool, date: Date, remote: Bool, index: Int)] = []
        keys.reserveCapacity(local.count + away.count)
        if case .local(let sessions) = local {
            let pinned = Set(app.pinned)
            for (index, session) in sessions.enumerated() { keys.append((pinned.contains(session.id), session.updatedAt, false, index)) }
        }
        if case .remote(let sessions) = away {
            for (index, session) in sessions.enumerated() { keys.append((session.pinned, session.sortAt, true, index)) }
        }
        keys.sort { $0.pinned != $1.pinned ? $0.pinned : $0.date > $1.date }

        let now = Date.now, calendar = Calendar.current
        let day = calendar.dateInterval(of: .day, for: now), week = calendar.dateInterval(of: .weekOfYear, for: now)
        func isIn(_ interval: DateInterval?, _ date: Date) -> Bool { interval.map { date >= $0.start && date < $0.end } ?? false }
        var periods: [Period: [Line]] = [:]
        for key in keys {
            let period: Period = key.pinned ? .pinned : isIn(day, key.date) ? .today : isIn(week, key.date) ? .week : .earlier
            let rows = key.remote ? away : local
            periods[period, default: []].append(Line(id: rows.id(at: key.index), kind: .session(rows, key.index, .flat)))
        }
        return Period.allCases.flatMap { period in
            periods[period].map { [Line(id: "period:\(period)", kind: .period(period))] + $0 } ?? []
        }
    }

    /// Every session of the list: pinned, then most recent.
    private var timeRows: [SessionSummary] {
        app.inListOrder(allSessions(includeArchived: false))
    }

    private func allSessions(includeArchived: Bool) -> [SessionSummary] {
        app.workspaces.flatMap { app.sessions(in: $0, includeArchived: includeArchived) }
            + app.sessions(in: nil, includeArchived: includeArchived)
    }

    private var archivedRows: [SessionSummary] {
        allSessions(includeArchived: true).filter { app.isArchived($0.id) }.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 设置 → 已归档会话: the archive alone, local and remote. Its rows do not open (they offer to come back),
    /// so nothing here selects or starts a conversation.
    static func archive() -> DrawerView {
        DrawerView(selection: nil, workspace: nil, rowFrames: DrawerRowFrames(),
                   select: { _ in }, newSession: {}, newConversation: { _ in }, openSchedules: {}, openCordis: {},
                   openSignIn: {}, style: .archived)
    }

    /// How many conversations are archived, here and on the user's computers.
    @MainActor static func archivedCount(_ app: AppModel) -> Int {
        let local = (app.workspaces.flatMap { app.sessions(in: $0, includeArchived: true) } + app.sessions(in: nil, includeArchived: true))
            .filter { app.isArchived($0.id) }.count
        return local + app.remote.listed(archived: true).count
    }

    private var archivedPage: some View {
        List {
            let rows = archivedRows
            let away = remote.listed(archived: true)
            if rows.isEmpty, away.isEmpty { emptyRow("暂无已归档会话") }
            ForEach(lines(.local(rows), .placedFlat)) { LineView(list: self, line: $0) }
            ForEach(lines(.remote(away), .flat)) { LineView(list: self, line: $0) }
        }
        .sessionList()
        .background(Palette.background)
        .navigationTitle("已归档会话")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Palette.background, for: .navigationBar)
        .toolbar {
            // Only this device's: a computer's conversations are its own to delete.
            let local = archivedRows.filter { !$0.running }
            if !local.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("全部永久删除", systemImage: "trash", role: .destructive) {
                            deleting = DeleteRequest(ids: local.map(\.id), title: nil)
                        }
                    } label: {
                        Label("更多", systemImage: "ellipsis")
                    }
                    .disabled(deleteRunning)
                }
            }
        }
        .permanentDeleteConfirmation(item: $deleting, title: { Text(deleteTitle($0)) }, detail: { _ in Text("删除后无法恢复。") }) { request in
            Task { await delete(request.ids) }
        }
    }

    private func lines(_ rows: Rows, _ look: Line.Look) -> [Line] {
        (0..<rows.count).map { Line(id: rows.id(at: $0), kind: .session(rows, $0, look)) }
    }

    /// Archived conversations to delete for good; `title` names the one when there is one.
    struct DeleteRequest: Identifiable {
        let id = UUID()
        let ids: [String]
        let title: String?
    }

    private func deleteTitle(_ request: DeleteRequest) -> String {
        if let title = request.title { return String(localized: "永久删除「\(title)」？") }
        return String(localized: "永久删除全部 \(request.ids.count) 个已归档会话？")
    }

    /// Delete for good, then say how it went: what was left and why.
    private func delete(_ ids: [String]) async {
        deleteRunning = true
        defer { deleteRunning = false }
        Haptics.firm()
        let deletion = SessionDeletion(app: app)
        do {
            let own = try await deletion.ownArchived(ids)
            let outcome = try await deletion.delete(own)
            let teams = ids.count - own.count
            if let failure = outcome.failed.values.first {
                app.showToast(failure, tone: .warning)
            } else if !outcome.running.isEmpty {
                app.showToast(String(localized: "\(outcome.running.count) 个会话还在运行，没有删除"), tone: .warning)
            } else if teams > 0 {
                app.showToast(String(localized: "\(teams) 个会话属于 Bot，没有删除"), tone: .warning)
            } else {
                Haptics.success()
                app.showToast(outcome.deleted.count == 1 ? String(localized: "已永久删除") : String(localized: "已永久删除 \(outcome.deleted.count) 个会话"), tone: .success)
            }
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }

    private func emptyRow(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.subheadline).foregroundStyle(Palette.secondary).padding(.horizontal, 12).plainRow()
    }

    /// The workspace under a row's title; with a single workspace it would say the same thing on every row.
    private func placeLine(of session: SessionSummary) -> String? {
        app.workspaces.count > 1 ? place(of: session) : nil
    }

    private func place(of session: SessionSummary) -> String {
        app.workspace(of: session.id)?.displayTitle ?? String(localized: "未分组")
    }

    /// Title or workspace-name matches first (newest first), then content hits from `session/search`,
    /// at most twenty. Archived sessions count, after the others: search is how one finds anything.
    private var searchMatches: [SessionSummary] {
        let query = search.trimmingCharacters(in: .whitespaces)
        let pool = allSessions(includeArchived: true)
        let local = pool
            .filter { app.title(of: $0.id).localizedCaseInsensitiveContains(query) || (app.workspace(of: $0.id)?.displayTitle.localizedCaseInsensitiveContains(query) ?? false) }
            .sorted { $0.updatedAt > $1.updatedAt }
        let localIds = Set(local.map(\.id))
        let remote = pool.filter { remoteHits[$0.id] != nil && !localIds.contains($0.id) }
        let matches = local + remote
        let ordered = matches.filter { !app.isArchived($0.id) } + matches.filter { app.isArchived($0.id) }
        return Array(ordered.prefix(Self.searchLimit))
    }

    /// Sessions on the computers whose title, project, machine or agent says the query; live ones first.
    private var remoteMatches: [RemoteSession] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard remote.signedIn, !query.isEmpty else { return [] }
        let hits = (remote.listed() + remote.listed(archived: true)).filter { session in
            [session.displayTitle, remote.place(of: session), remote.deviceName(of: session), session.agentTag]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
        return Array(hits.prefix(Self.searchLimit))
    }

    @ViewBuilder
    private var searchResults: some View {
        let away = remoteMatches
        let matches = searchMatches
        ForEach(matches) { session in
            row(session, subtitle: place(of: session) + (remoteHits[session.id].map { " · \($0)" } ?? ""))
        }
        ForEach(away) { session in
            remoteRow(session, machine: true, detail: remote.place(of: session))
        }
        if searching {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在搜索会话历史…").font(.footnote).foregroundStyle(Palette.secondary)
            }
            .padding(.horizontal, 12)
            .plainRow()
        } else if matches.isEmpty, away.isEmpty {
            emptyRow("无匹配会话")
        } else if remoteMore || matches.count >= Self.searchLimit {
            Text("仅显示前 \(Self.searchLimit) 条，请缩小范围").font(.footnote).foregroundStyle(Palette.faint).padding(.horizontal, 12).plainRow()
        }
    }

    /// Message-content search, 250 ms after typing stops; a newer query cancels this one.
    private func searchRemote() async {
        remoteHits = [:]
        remoteMore = false
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { searching = false; return }
        searching = true
        defer { if !Task.isCancelled { searching = false } }
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled,
              let value = try? await app.client.call("session/search", ["request": ["query": .string(query)]]),
              !Task.isCancelled else { return }
        var hits: [String: String] = [:]
        for item in value["items"].array {
            if let id = item["sessionId"].string { hits[id] = item["snippet"].string ?? "" }
        }
        remoteHits = hits
        remoteMore = value["hasMore"].bool ?? false
    }

    // MARK: Rows

    /// What a session is at, by the web's status order: waiting, running, subagents
    /// running, an unread completion; an idle row with an active task shows a clock.
    @ViewBuilder
    private func status(_ session: SessionSummary) -> some View {
        if app.isWaiting(session.id) {
            StatusDot(state: .waiting)
        } else if session.running {
            StatusDot(state: .running)
        } else if app.runningSubagentCount(of: session.id) > 0 {
            StatusDot(state: .running)
                .accessibilityLabel(Text("\(app.runningSubagentCount(of: session.id)) 个子智能体运行中"))
        } else if app.completionUnread.contains(session.id) {
            Circle().fill(Palette.ink).frame(width: 7, height: 7).accessibilityLabel(Text("已完成"))
        } else if !app.activeSchedules(of: session.id).isEmpty {
            Image(systemName: "clock").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.faint)
                .accessibilityLabel(Text("有定时任务"))
        }
    }

    /// At work, or done and not looked at yet: said in the time's place. What waits for the person
    /// says so in words there.
    private func hasStatus(_ session: SessionSummary) -> Bool {
        guard app.pendingLabel(of: session.id) == nil else { return false }
        return app.isWaiting(session.id) || session.running || app.runningSubagentCount(of: session.id) > 0 || app.completionUnread.contains(session.id)
    }

    /// The titles of the drawer are a size down, as everything in it is.
    private var titleFont: Font { style == .sidebar ? .subheadline : .callout }
    /// Where a row's title starts: past the agent's mark when rows have one.
    private var titleEdge: CGFloat { marks ? SessionMark.edge + (style == .sidebar ? 34 : SessionMark.width + SessionMark.spacing) : SessionMark.edge }
    /// Of the mark: in the drawer the titles are in line with the names of the rows above them.
    private var markColumn: CGFloat { titleEdge - SessionMark.edge - SessionMark.spacing }

    /// A session: title (and the small line under it), then what it is at or the relative time.
    /// An archived row does not open, as on the web: it offers to come back instead.
    private func row(_ session: SessionSummary, subtitle: String?) -> some View {
        rowContent(session, subtitle: subtitle)
            .listed(id: session.id, current: session.id == marked, frames: rowFrames,
                    swipe: { swipeActions(session) }, menu: { menu(for: session) })
    }

    private func rowContent(_ session: SessionSummary, subtitle: String? = nil, phoneTag: Bool = false) -> some View {
        let current = session.id == marked
        let archived = app.isArchived(session.id)
        let twoLine = subtitle != nil || phoneTag
        // Beside sessions on computers every row says whose it is, this phone's own agent too.
        let marks = self.marks
        return Button {
            if archived { app.open(session: session.id) } else { open(session.id) }
        } label: {
            HStack(alignment: twoLine ? .top : .center, spacing: SessionMark.spacing) {
                if marks { SessionMark(agent: "dsh", twoLine: twoLine).frame(width: markColumn) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(app.title(of: session.id))
                        .font(titleFont)
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                    if twoLine {
                        HStack(spacing: 8) {
                            if phoneTag { MachineTag(name: ThisDevice.name, symbol: ThisDevice.symbol) }
                            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1) }
                        }
                    }
                }
                Spacer(minLength: 4)
                HStack(spacing: 8) {
                    if app.isPinned(session.id) && !archived {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Palette.faint)
                    }
                    if archived {
                        Image(systemName: "archivebox").font(.caption).foregroundStyle(Palette.faint)
                    } else if hasStatus(session) {
                        status(session)
                    } else if let pending = app.pendingLabel(of: session.id) {
                        Text(pending)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Palette.waiting)
                    } else {
                        status(session)
                        RowTime(date: session.updatedAt)
                    }
                }
                .modifier(LevelWithTitle(twoLine: twoLine))
            }
            .padding(.leading, SessionMark.edge)
            .padding(.trailing, 12)
            .padding(.vertical, twoLine ? 8 : 3)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .opacity(archived ? 0.55 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    /// All on a left swipe, as in the Bot list: a right swipe is the one that opens the sidebar.
    @ViewBuilder
    private func swipeActions(_ session: SessionSummary) -> some View {
        let archived = app.isArchived(session.id)
        if style == .archived, archived, !session.running {
            // No destructive role: the list would take the row out at once and not put it back
            // when the confirmation is cancelled.
            Button {
                deleting = DeleteRequest(ids: [session.id], title: app.title(of: session.id))
            } label: {
                Label("删除", systemImage: "trash")
            }
            .tint(Palette.swipeDestructive)
        }
        Button {
            Haptics.tap()
            Task { if archived { await app.unarchive(session.id) } else { await app.archive(session.id) } }
        } label: {
            Label(archived ? "取消归档" : "归档", systemImage: archived ? "tray.and.arrow.up" : "archivebox")
        }
        .tint(archived ? Palette.swipe : Palette.secondary)
        if !archived {
            pinButton(app.isPinned(session.id)) { Task { await app.setPinned(session.id, !app.isPinned(session.id)) } }
        }
    }

    private func pinButton(_ pinned: Bool, toggle: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            toggle()
        } label: {
            Label(pinned ? "取消置顶" : "置顶", systemImage: pinned ? "pin.slash" : "pin")
        }
        .tint(Palette.swipeBeside)
    }

    // MARK: Sessions on a computer

    /// The sign-in the server ended: one line at the top of the list, leading back to it.
    private var remoteExpiredRow: some View {
        Button { app.remoteRequest = UUID() } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Palette.waiting)
                Text("远程控制的登录已失效").foregroundStyle(Palette.ink)
                Spacer(minLength: 4)
                Text("重新登录").foregroundStyle(Palette.secondary)
            }
            .font(.footnote)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .plainRow()
    }

    /// A session on a computer, in the shape of a local row: the same marks, the agent on the
    /// small line and, where the list does not already say it, its machine as a tag. One whose
    /// computer is away is dimmed: it opens, but only to its history.
    private func remoteRow(_ session: RemoteSession, machine: Bool, detail: String?) -> some View {
        let id = RemoteStore.selection(session.id)
        return remoteContent(session, machine: machine, detail: detail)
            .listed(id: id, current: id == marked, frames: rowFrames,
                    swipe: { swipeActions(session) }, menu: { menu(for: session) })
    }

    private func remoteContent(_ session: RemoteSession, machine: Bool = false, detail: String?) -> some View {
        let id = RemoteStore.selection(session.id)
        let current = id == marked
        return Button {
            if session.archived {
                app.showToast(String(localized: "取消归档后才能查看"), tone: .warning, actions: [
                    Toast.Action(label: String(localized: "取消归档")) { remoteChange { await remote.setArchived(session.id, false) } },
                ])
            } else {
                open(id)
            }
        } label: {
            RemoteRowLabel(session: session, machine: machine ? remote.device(session.deviceId) : nil, detail: detail, titleFont: titleFont, markColumn: markColumn,
                           asks: remote.requests[session.id]?.isApproval == false).equatable()
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
        .accessibilityValue(session.deviceOnline ? Text("") : Text("电脑离线"))
    }

    @ViewBuilder
    private func swipeActions(_ session: RemoteSession) -> some View {
        Button {
            Haptics.tap()
            remoteChange { await remote.setArchived(session.id, !session.archived) }
        } label: {
            Label(session.archived ? "取消归档" : "归档", systemImage: session.archived ? "tray.and.arrow.up" : "archivebox")
        }
        .tint(session.archived ? Palette.swipe : Palette.secondary)
        if !session.archived {
            pinButton(session.pinned) { remoteChange { await remote.setPinned(session.id, !session.pinned) } }
        }
    }

    @ViewBuilder
    private func menu(for session: RemoteSession) -> some View {
        let id = RemoteStore.selection(session.id)
        if let openInWindow, !session.archived {
            Button { openInWindow(id) } label: { Label("在新窗口中打开", systemImage: "macwindow.badge.plus") }
        }
        if !session.archived {
            Button { remoteChange { await remote.setPinned(session.id, !session.pinned) } } label: {
                Label(session.pinned ? "取消置顶" : "置顶会话", systemImage: session.pinned ? "pin.slash" : "pin")
            }
        }
        Button { app.renameRequest = RenameRequest(target: .session(id), initial: session.title ?? "") } label: { Label("重命名", systemImage: "pencil") }
        Button { remoteChange { await remote.setArchived(session.id, !session.archived) } } label: {
            Label(session.archived ? "取消归档" : "归档会话", systemImage: session.archived ? "tray.and.arrow.up" : "archivebox")
        }
        Button { copyToPasteboard(session.id); app.showToast(String(localized: "已复制"), tone: .success) } label: { Label("复制会话 ID", systemImage: "doc.on.doc") }
    }

    /// A change to a remote session; what the server refuses shows as a toast.
    private func remoteChange(_ work: @escaping () async -> String?) {
        Task {
            if let failure = await work() { app.showToast(failure, tone: .warning) }
        }
    }

    /// 刚刚 / N分钟 / N小时 / N天 / N个月 / N年 (docs/webui/shell.md A §4.3).
    static func relative(_ date: Date, now: Date = .now) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        let minutes = Int(seconds / 60), hours = minutes / 60, days = hours / 24
        // A long list draws one of these on every row, and looking the words up each time shows in
        // the scrolling: there are only a few dozen of them, kept once read.
        let (unit, count) = minutes < 1 ? (0, 0) : hours < 1 ? (1, minutes) : days < 1 ? (2, hours) : days < 30 ? (3, days) : days < 365 ? (4, days / 30) : (5, days / 365)
        let key = unit * 1_000_000 + count
        if let said = relativeWords.withLock({ $0[key] }) { return said }
        let said = switch unit {
        case 0: String(localized: "刚刚")
        case 1: String(localized: "\(count)分钟")
        case 2: String(localized: "\(count)小时")
        case 3: String(localized: "\(count)天")
        case 4: String(localized: "\(count)个月")
        default: String(localized: "\(count)年")
        }
        relativeWords.withLock { $0[key] = said }
        return said
    }

    /// `relative`'s words, by unit and count. A change of language restarts the app.
    private static let relativeWords = OSAllocatedUnfairLock<[Int: String]>(initialState: [:])

    /// The web row menu, in its order: pin, rename, fork, archive, copy the id; 删除会话 beside archive.
    @ViewBuilder
    private func menu(for session: SessionSummary) -> some View {
        let archived = app.isArchived(session.id)
        if let openInWindow {
            Button { openInWindow(session.id) } label: { Label("在新窗口中打开", systemImage: "macwindow.badge.plus") }
        }
        if !archived {
            Button {
                Task { await app.setPinned(session.id, !app.isPinned(session.id)) }
            } label: { Label(app.isPinned(session.id) ? "取消置顶" : "置顶会话", systemImage: app.isPinned(session.id) ? "pin.slash" : "pin") }
        }
        Button { app.renameRequest = RenameRequest(target: .session(session.id), initial: app.durableTitle(of: session.id) ?? "") } label: { Label("重命名", systemImage: "pencil") }
        Button {
            Task { await app.fork(session: session.id, from: .menu) }
        } label: { Label("分叉会话", systemImage: "arrow.triangle.branch") }
        Button {
            Task { if archived { await app.unarchive(session.id) } else { await app.archive(session.id) } }
        } label: { Label(archived ? "取消归档" : "归档会话", systemImage: archived ? "tray.and.arrow.up" : "archivebox") }
        if !archived {
            // For good, after the same sheet as 已归档会话's 永久删除 (`ShellDialogs`).
            Button(role: .destructive) {
                app.deleteRequest = SessionDeleteRequest(sessionId: session.id, title: app.title(of: session.id))
            } label: { Label("删除会话", systemImage: "trash") }
            .disabled(session.running)
        }
        Button { app.copySessionId(session.id) } label: { Label("复制会话 ID", systemImage: "doc.on.doc") }
        if style == .archived, archived, !session.running {
            Divider()
            Button(role: .destructive) {
                deleting = DeleteRequest(ids: [session.id], title: app.title(of: session.id))
            } label: { Label("永久删除", systemImage: "trash") }
        }
    }
}

/// Whose machine a session or a project is on: small and grey, it is not what a list is read for.
struct MachineTag: View {
    let name: String
    let symbol: String
    var dimmed = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 10, weight: .medium))
            Text(name).font(.caption).lineLimit(1)
        }
        .foregroundStyle(dimmed ? Palette.faint : Palette.secondary)
        .accessibilityElement(children: .combine)
    }
}

/// The way out of the search page on iPad from iOS 26: there the system puts the field in the
/// bar, and it has no ✕ of its own to leave by as the phone's has (before iOS 26 it has 取消).
struct SearchPageClose: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass
    let action: () -> Void

    func body(content: Content) -> some View {
        content.toolbar {
            if #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .pad, sizeClass == .regular {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: action) { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭")
                }
            }
        }
    }
}

/// Whose session a row is: the agent's own mark, ahead of the title.
private struct SessionMark: View {
    static let spacing: CGFloat = 10
    static let width: CGFloat = 16
    /// Where every line of the list starts: a group's name, a mark, a title with none.
    static let edge: CGFloat = 12
    let agent: String
    let twoLine: Bool
    @ScaledMetric(relativeTo: .callout) private var size = Self.width

    var body: some View {
        RemoteAgentMark(type: agent, size: size)
            .foregroundStyle(Palette.secondary.opacity(0.75))
            .modifier(LevelWithTitle(twoLine: twoLine))
    }
}

/// In a row of two lines, level with the title rather than with the two together.
private struct LevelWithTitle: ViewModifier {
    let twoLine: Bool
    @ScaledMetric(relativeTo: .callout) private var line: CGFloat = 21
    func body(content: Content) -> some View { content.frame(height: twoLine ? line : nil) }
}

/// When a session last moved, at the end of its row.
private struct RowTime: View {
    let date: Date
    var body: some View {
        Text(DrawerView.relative(date)).font(.caption.monospacedDigit()).foregroundStyle(Palette.faint).fixedSize()
    }
}

/// What a remote session's row shows. Compared by value: the list is told of every push from
/// the server, and a row whose session did not change is not drawn again.
private struct RemoteRowLabel: View, Equatable {
    let session: RemoteSession
    /// The machine to name on the row; nil where the group above already does.
    let machine: RemoteDevice?
    /// Where it is, as far as the group above does not say; nil for a row of one line.
    let detail: String?
    let titleFont: Font
    let markColumn: CGFloat
    /// What it waits for is known to be an answer, not a go-ahead.
    let asks: Bool

    var body: some View {
        let live = session.deviceOnline && !session.archived
        let twoLine = machine != nil || detail != nil
        HStack(alignment: twoLine ? .top : .center, spacing: SessionMark.spacing) {
            SessionMark(agent: session.agentType, twoLine: twoLine).frame(width: markColumn)
            VStack(alignment: .leading, spacing: 4) {
                Text(session.displayTitle).font(titleFont).foregroundStyle(Palette.ink).lineLimit(1)
                if twoLine {
                    HStack(spacing: 8) {
                        if let machine { MachineTag(name: machine.name, symbol: machine.symbol, dimmed: !machine.online) }
                        if let detail { Text(detail).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1) }
                    }
                }
            }
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                if session.pinned, !session.archived {
                    Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Palette.faint)
                }
                if session.archived {
                    Image(systemName: "archivebox").font(.caption).foregroundStyle(Palette.faint)
                } else if live, session.waiting {
                    Text(asks ? "等你回答" : "等你允许").font(.caption.weight(.medium)).foregroundStyle(Palette.waiting)
                } else if live, session.working {
                    StatusDot(state: .running)
                } else if live, session.hasUnread {
                    Circle().fill(Palette.ink).frame(width: 7, height: 7).accessibilityLabel(Text("已完成"))
                } else {
                    RowTime(date: session.sortAt)
                }
            }
            .modifier(LevelWithTitle(twoLine: twoLine))
        }
        .padding(.leading, SessionMark.edge)
        .padding(.trailing, 12)
        .padding(.vertical, twoLine ? 8 : 3)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .opacity(live ? 1 : 0.55)
        .contentShape(Rectangle())
    }
}

/// Whether the drawer is out, or on its way: its list is brought up to date as it sets off.
@MainActor @Observable
final class DrawerWake { var out = false }

/// Where the drawer's session rows are in the window: a horizontal swipe
/// that starts on one belongs to the row, anywhere else in the drawer it closes it.
/// Only heights count, since a list cell spans the drawer past the row's insets.
/// A plain reference: rows report while scrolling, nothing redraws for it.
@MainActor
final class DrawerRowFrames {
    private var frames: [String: CGRect] = [:]
    /// Rows on screen. Frames stay when a row leaves: a row back from behind
    /// a pushed page has not moved, so it does not report again.
    private var shown: Set<String> = []

    func set(_ frame: CGRect, of id: String) { frames[id] = frame }
    func setShown(_ id: String, _ isShown: Bool) { if isShown { shown.insert(id) } else { shown.remove(id) } }
    func hasRow(atY y: CGFloat) -> Bool {
        shown.contains { id in frames[id].map { $0.minY...$0.maxY ~= y } ?? false }
    }
}

private extension View {
    /// The drawer's bars over its list. From iOS 26 they are the system's bars, and the list
    /// softens under them at both edges; before, a fade to the page colour does it.
    @ViewBuilder
    func floatingBars(top: some View, bottom: some View) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .top, spacing: 0) { top }
                .safeAreaBar(edge: .bottom, spacing: 0) { bottom }
                .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        } else {
            safeAreaInset(edge: .top, spacing: 0) {
                top.background {
                    LinearGradient(colors: [Palette.background, Palette.background.opacity(0)], startPoint: .center, endPoint: .bottom)
                        .ignoresSafeArea(edges: .top)
                        .allowsHitTesting(false)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottom.background {
                    LinearGradient(colors: [Palette.background.opacity(0), Palette.background], startPoint: .top, endPoint: .center)
                        .ignoresSafeArea(edges: .bottom)
                        .allowsHitTesting(false)
                }
            }
        }
    }


    /// The name over a group of sessions: small, with room above it, so that the titles are what
    /// stands out and where one group ends is plain.
    func groupLine() -> some View {
        font(.footnote.weight(.semibold))
            .padding(.horizontal, SessionMark.edge)
            .padding(.bottom, 6)
            .frame(minHeight: 46, alignment: .bottom)
    }

    /// A list row with no fill, separator or selection inset (headers, notes).
    func plainRow() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    /// The drawer's list look, on the main list and the archive.
    func sessionList() -> some View {
        listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 44)
            .scrollDismissesKeyboard(.immediately)
    }

    /// A row of the list: what a swipe and a long press on it offer, and its ground. `id` is the
    /// session's; a line that is none (a group's name) has nothing to swipe.
    func listed(id: String?, current: Bool, frames: DrawerRowFrames,
                @ViewBuilder swipe: () -> some View, @ViewBuilder menu: () -> some View) -> some View {
        // Nothing on a right swipe, which opens the drawer. No full swipe: a long leftward one is how
        // the drawer closes, and must not archive.
        swipeActions(edge: .trailing, allowsFullSwipe: false, content: swipe)
            .contextMenu(menuItems: menu)
            .reportsFrame(id, to: frames)
            // Outermost: below the frame report the list no longer sees them.
            .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
            .listRowSeparator(.hidden)
            .listRowBackground(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(current ? Palette.bubble : .clear)
                    .padding(.horizontal, 8)
            )
    }

    func reportsFrame(_ id: String?, to frames: DrawerRowFrames) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { if let id { frames.set($0, of: id) } }
            .onAppear { if let id { frames.setShown(id, true) } }
            .onDisappear { if let id { frames.setShown(id, false) } }
    }
}

extension View {
    /// From iOS 26 the search field sits at the bottom, by the keyboard, as the system's own apps have it.
    @ViewBuilder
    func searchFieldAtBottom() -> some View {
        if #available(iOS 26.0, *) {
            toolbar { DefaultToolbarItem(kind: .search, placement: .bottomBar) }
        } else {
            self
        }
    }

    /// A sheet's search. From iOS 26 an iPhone puts it at the bottom, by the keyboard. Anywhere
    /// else it sits in the bar, held open as the other sheets' searches are: left to fold away
    /// with the scroll, the list opened partway through the fold and drew the field faded (on an
    /// iPad) or blank, with no magnifier or prompt (on an iPhone before iOS 26), until tapped.
    @ViewBuilder
    func searchableDrawn(text: Binding<String>, prompt: LocalizedStringKey) -> some View {
        if #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .phone {
            searchable(text: text, prompt: prompt)
        } else {
            searchable(text: text, placement: .navigationBarDrawer(displayMode: .always), prompt: prompt)
        }
    }
}

/// The 新会话 buttons' icon, a spinner in its place while a new conversation is on its way
/// (`AppModel.startingSession`): a busy engine shows as a wait, not as a tap that did nothing.
struct NewSessionIcon: View {
    let starting: Bool

    var body: some View {
        // The icon keeps its room, so the bar does not shift as they swap.
        ZStack {
            Image(systemName: "square.and.pencil").opacity(starting ? 0 : 1)
            if starting { ProgressView().controlSize(.small) }
        }
    }
}
