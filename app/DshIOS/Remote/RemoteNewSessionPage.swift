import SwiftUI

/// The page a conversation starts on, when it is to run on one of the user's computers: the same
/// page as on this phone (`ConversationView`'s blank one), with what a computer lets be chosen.
/// Which computer, which of its agents and in which folder under the headline, with how freely the
/// agent may act; its model in the bar; the rest behind ＋. Sent, the page goes on as the session.
struct RemoteNewSessionPage: View {
    @Bindable var start: RemoteNewSession
    /// This phone was picked: the same page there, the keyboard up if it is here.
    let onPhone: (_ typing: Bool) -> Void
    /// 聊天 was picked, which is on this phone: that page, with what is written here.
    let chat: (_ typing: Bool) -> Void
    /// The session made from here, to go on with.
    let opened: (String) -> Void
    /// No computer is left to start one on.
    let nowhere: () -> Void
    @Environment(AppModel.self) private var app
    /// The list's button beside it, where the system's cannot be counted on (`ConversationView`).
    @Environment(\.splitSidebar) private var splitSidebar
    /// The agent's picture grows with the words beside it, as the symbols of the other chips do.
    @ScaledMetric(relativeTo: .subheadline) private var markSize = 17.0
    @State private var keyboardUp = false
    /// 聊天 was tapped: said at once, while its conversation is being made.
    @State private var toChat = false
    @State private var sheet: Sheet?

    private enum Sheet: Identifiable {
        case model, options, projects, folders, agents, computer, pairing(RemoteDevice)
        var id: String {
            switch self {
            case .model: "model"
            case .options: "options"
            case .projects: "projects"
            case .folders: "folders"
            case .agents: "agents"
            case .computer: "computer"
            case .pairing: "pairing"
            }
        }
    }

    /// Projects the folder's menu holds; the others are one tap further, with a search.
    private static let projectsInMenu = 8

    private var remote: RemoteStore { app.remote }

    var body: some View {
        // Nothing to scroll yet, but it is what the conversation it turns into is: the bars and the
        // edges behave the same.
        ScrollView { Color.clear.frame(height: 1) }
            .scrollDisabled(true)
            .overlay { hero }
            .overlay { VoiceHoldOverlay(voice: start.voice) }
            .conversationDock {
                VStack(alignment: .leading, spacing: 8) {
                    if let failure = start.failure {
                        Text(failure).font(.footnote).foregroundStyle(Palette.removed)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 6)
                    }
                    RemoteComposer(model: start, openOptions: { sheet = .options })
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .readableWidth()
            }
            .conversationBackground()
            .modifier(ConversationWellbeing(sessionId: RemoteNewSession.selection, bot: false))
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .conversationBar()
            .toolbar(.visible, for: .navigationBar)
            .toolbar {
                if let toggle = splitSidebar.toggle {
                    ToolbarItem(placement: .topBarLeading) { DrawerButton(action: toggle) }
                }
                ToolbarItem(placement: .principal) { modelTitle }
            }
            .trackKeyboard($keyboardUp)
            .onAppear {
                // Made while the page was being built anew (iPhone Duo folding).
                if let id = start.created { opened(id) }
                guard start.takesKeyboard else { return }
                start.takesKeyboard = false
                // The input takes the place of the one that had it.
                DispatchQueue.main.async { start.requestKeyboard() }
            }
            .onChange(of: start.created) { _, id in if let id { opened(id) } }
            .onChange(of: remote.devices.map(\.id)) { if !start.follow() { nowhere() } }
            .onChange(of: remote.projects) { start.readProjects() }
            .task(id: "\(start.deviceId)/\(start.usable)") { await start.readAgents() }
            .task(id: start.context) { await start.prepare() }
            // Whether there is a 聊天 to switch to; no conversation of this phone may have been open yet.
            .task(id: AgentPresetCatalog.revision(app)) { await app.agentPresets.load(app: app) }
            // An agent may have been put on it, or got ready, meanwhile.
            .sheet(item: $sheet, onDismiss: { Task { await start.readAgents() } }) { page(for: $0) }
    }

    // MARK: Under the headline

    private var hero: some View {
        NewSessionHero(keyboardUp: keyboardUp) {
            if app.agentPresets.hasChat {
                ModeSegments(chat: toChat && app.startingSession) { chat in
                    guard chat else { return }
                    toChat = true
                    self.chat(keyboardUp)
                }
                .disabled(start.sending || app.startingSession)
                .padding(.top, 6)
            }
            NewSessionChips(spacing: 8) {
                NewSessionDeviceChip(current: start.device) { device in
                    if let device { start.pick(device: device.id) } else { onPhone(keyboardUp) }
                }
                if start.usable {
                    if !start.agents.isEmpty { agentChip }
                    folderChip
                    if let permission = start.permission { permissionChip(permission) }
                }
            }
            .frame(maxWidth: .infinity)
            .menuOrder(.fixed)
            .disabled(start.sending)
            .padding(.top, app.agentPresets.hasChat ? 0 : 6)
            if let notice { noticeView(notice) }
        }
    }

    private var agentChip: some View {
        Menu {
            ForEach(start.agents) { agent in
                NewSessionChoice(name: agent.name, detail: agent.ready ? nil : agent.statusText, on: agent.type == start.agentType) { start.pick(agent: agent.type) }
            }
        } label: {
            NewSessionChip(title: start.agent?.name ?? String(localized: "智能体")) { RemoteAgentMark(type: start.agentType, size: markSize) }
        }
        .accessibilityLabel(Text("智能体：\(start.agent?.name ?? "")"))
    }

    private var folderChip: some View {
        Menu {
            Section("项目") {
                let shown = start.projects.prefix(Self.projectsInMenu)
                ForEach(shown) { project in
                    // Two of the same name are told apart by where they are.
                    let twin = shown.contains { $0.name == project.name && $0.id != project.id }
                    NewSessionChoice(name: project.name, detail: twin ? RemoteComputerPage.tilde(project.path) : nil, on: project.path == start.folder) { start.pick(folder: project.path) }
                }
            }
            if start.projects.count > Self.projectsInMenu {
                Button { sheet = .projects } label: { Label("全部项目", systemImage: "list.bullet") }
            }
            Button { sheet = .folders } label: { Label("其他文件夹…", systemImage: "folder") }
        } label: {
            NewSessionChip(title: start.folderName ?? String(localized: "选择文件夹"), systemImage: "folder")
        }
        .accessibilityLabel(Text("项目：\(start.folderName ?? "")"))
    }

    /// What it may do by itself, said on the page: it is worth a look before it starts.
    private func permissionChip(_ permission: RemoteSelection) -> some View {
        let tone = permission.options.first { permission.chosen.contains($0.id) }?.tone
        let free = tone == "danger" || tone == "warning"
        return Menu {
            ForEach(permission.options) { option in
                NewSessionChoice(name: option.label, detail: option.detail, on: permission.chosen.contains(option.id)) { start.pick(permission, option.id) }
            }
        } label: {
            NewSessionChip(title: permission.current ?? permission.name) {
                Image(systemName: free ? "exclamationmark.shield" : "lock.shield")
                    .foregroundStyle(tone == "danger" ? Palette.removed : tone == "warning" ? Palette.waiting : Palette.secondary)
            }
        }
        .accessibilityLabel(Text("权限：\(permission.current ?? "")"))
    }

    /// Why nothing can start there, and what to do about it.
    private struct Notice {
        let text: String
        var action: (title: LocalizedStringKey, sheet: Sheet)?
    }

    private var notice: Notice? {
        guard let device = start.device else { return nil }
        if !device.online, remote.finding(device) { return nil }
        if !device.online { return Notice(text: String(localized: "这台电脑离线，开机并打开 Agents Anywhere 后才能新建会话。")) }
        if device.needsPairing { return Notice(text: String(localized: "这台电脑开了端到端加密，要先和这部手机配对"), action: ("配对", .pairing(device))) }
        if device.encryptionOff { return Notice(text: String(localized: "这台电脑的端到端加密被关掉了，确认后才能继续"), action: ("去确认", .computer)) }
        if start.noAgents { return Notice(text: String(localized: "这台电脑上还没有智能体。"), action: device.owner == nil ? ("管理智能体", .agents) : nil) }
        if let agent = start.agent, !agent.ready {
            return Notice(text: agent.problem ?? String(localized: "这个智能体还没有就绪。"), action: device.owner == nil ? ("管理智能体", .agents) : nil)
        }
        return nil
    }

    private func noticeView(_ notice: Notice) -> some View {
        VStack(spacing: 12) {
            Text(notice.text).font(.footnote).foregroundStyle(Palette.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let action = notice.action {
                Button(action.title) { Haptics.tap(); sheet = action.sheet }.buttonStyle(.capsule(height: 36, fill: false))
            }
        }
        .frame(maxWidth: 420)
    }

    // MARK: The bar

    /// The model where the local page has it: its name, then the agent and the level under it.
    @ViewBuilder
    private var modelTitle: some View {
        if let model = start.model, let name = model.current {
            let detail = [start.agent?.name, start.effort?.current].compactMap { $0 }.joined(separator: " · ")
            Button { Haptics.tap(); sheet = .model } label: {
                VStack(spacing: 1) {
                    HStack(spacing: 6) {
                        Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink)
                            .lineLimit(1).minimumScaleFactor(0.85).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(Palette.secondary)
                    }
                    if !detail.isEmpty { Text(detail).font(.caption2).foregroundStyle(Palette.secondary).lineLimit(1) }
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: 260)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(start.sending)
            .accessibilityLabel(Text("模型：\(name)") + Text(verbatim: detail.isEmpty ? "" : ", \(detail)"))
        } else {
            // Not asked yet, or an agent that leaves no choice of model.
            Text(start.agent?.name ?? String(localized: "新会话")).font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink).lineLimit(1)
        }
    }

    // MARK: Sheets

    @ViewBuilder
    private func page(for sheet: Sheet) -> some View {
        switch sheet {
        case .model: RemoteStartOptionsSheet(start: start, title: "模型", roles: ["model", "effort", "thought_level"])
        case .options: RemoteStartOptionsSheet(start: start, title: "模型与权限", roles: nil)
        case .projects: RemoteProjectPicker(start: start).sheetNotices()
        case .folders: RemoteFolderPicker(deviceId: start.deviceId, start: start.cwd ?? "~") { start.pick(folder: $0) }.sheetNotices()
        case .agents: SheetStack { RemoteAgentsPage(deviceId: start.deviceId) }.environment(\.systemLists, true).sheetNotices()
        case .computer: SheetStack { RemoteComputerPage(deviceId: start.deviceId) { self.sheet = nil } }.environment(\.systemLists, true).sheetNotices()
        case .pairing(let device): RemotePairingSheet(device: device)
        }
    }
}

/// What the agent lets be chosen before the session starts, or the part of it `roles` names.
private struct RemoteStartOptionsSheet: View {
    let start: RemoteNewSession
    let title: LocalizedStringKey
    let roles: Set<String>?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                RemoteSelectionSections(selections: start.selections.filter { roles?.contains($0.role) != false }) { start.pick($0, $1) }
            }
            .groupedList()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
        }
        .inkTint()
        .presentationDetents([.medium, .large])
    }
}

/// Every project of the computer, the ones worked in last first, to find one by its name or path.
private struct RemoteProjectPicker: View {
    let start: RemoteNewSession
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let shown = query.isEmpty ? start.projects : start.projects.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.path.localizedCaseInsensitiveContains(query)
        }
        NavigationStack {
            List {
                Section {
                    ForEach(shown) { project in
                        Button {
                            Haptics.select()
                            start.pick(folder: project.path)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(project.name).foregroundStyle(Palette.ink).lineLimit(1)
                                    Text(RemoteComputerPage.tilde(project.path)).font(.caption.monospaced()).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer(minLength: 8)
                                if project.path == start.folder { Image(systemName: "checkmark").font(.footnote.weight(.semibold)).foregroundStyle(Palette.ink) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(project.path == start.folder ? .isSelected : [])
                    }
                }
                .groupedRow()
            }
            .groupedList()
            .overlay { if shown.isEmpty, !query.isEmpty { ContentUnavailableView.search(text: query) } }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("项目")
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
        }
        .inkTint()
    }
}
