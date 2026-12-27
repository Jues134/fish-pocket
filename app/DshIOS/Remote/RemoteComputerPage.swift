import SwiftUI

/// One computer, laid out as Agents Anywhere's own app lays it out: its name and how it is,
/// then 概览 (its agents, projects and latest sessions), 对话, 终端, 文件与 Git, 预览 and 日志.
/// How it is connected, sharing, renaming and removing it are behind the settings button.
struct RemoteComputerPage: View {
    let deviceId: String
    /// A session opened from here: what presented the page goes first.
    var opened: (() -> Void)?
    @Environment(AppModel.self) private var app
    @State private var tab = Tab.overview
    @State private var desk: RemoteAgentDesk
    @State private var previews: RemotePreviewDesk
    @State private var host: String?
    @State private var sheet: Sheet?
    @State private var gone = false
    @State private var renaming = false
    @State private var name = ""
    /// The project 对话 is narrowed to.
    @State private var projectFilter: String?
    @State private var query = ""
    @State private var allProjects = false
    @State private var showUninstalled = false
    /// The agent whose switch, restart or update is going on.
    @State private var working: String?
    @State private var renamingProject: RemoteProject?
    @State private var projectName = ""
    /// Counts the sheets closed: a terminal or a page opened in one is in the lists after.
    @State private var sheetsClosed = 0

    init(deviceId: String, opened: (() -> Void)? = nil) {
        self.deviceId = deviceId
        self.opened = opened
        _desk = State(initialValue: RemoteAgentDesk(deviceId: deviceId))
        _previews = State(initialValue: RemotePreviewDesk(deviceId: deviceId))
    }

    enum Tab: Hashable { case overview, conversations, terminals, files, previews, logs }

    private enum Sheet: Identifiable {
        case settings, pairing(RemoteDevice), files(String), git(String), terminal(cwd: String?, id: String?, fresh: Bool)
        case preview, addAgent, addFolder
        var id: String {
            switch self {
            case .settings: "settings"
            case .pairing: "pairing"
            case .files(let path): "files:\(path)"
            case .git(let path): "git:\(path)"
            case .terminal(let cwd, let id, let fresh): "terminal:\(cwd ?? ""):\(id ?? ""):\(fresh)"
            case .preview: "preview"
            case .addAgent: "add-agent"
            case .addFolder: "add-folder"
            }
        }
    }

    private static let projectsShown = 6
    private static let recentShown = 5

    private var remote: RemoteStore { app.remote }
    private var device: RemoteDevice? { remote.device(deviceId) }
    private var shared: Bool { device?.owner != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let device {
                    header(device)
                    if device.needsPairing {
                        unpaired(device)
                    } else {
                        if device.encryptionOff { encryptionOff }
                        tabs(device).padding(.top, 22)
                        content(device).padding(.top, 22)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 40)
            .readableWidth()
        }
        .background(Palette.background)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .steadyBar()
        .refreshable { await refresh() }
        .task(id: device?.usable) {
            guard device?.usable == true else { return }
            await remote.loadAgents(on: deviceId)
            await readHost()
        }
        .task(id: device?.usable) {
            guard device?.usable == true else { return }
            await desk.follow()
        }
        .task(id: device?.usable) {
            guard device?.usable == true else { return }
            await desk.checkUpdates()
        }
        .onChange(of: device == nil) { _, isGone in if isGone { gone = true } }
        .dismisses(when: gone)
        .sheet(item: $sheet, onDismiss: { sheetsClosed += 1 }) { sheet in
            switch sheet {
            case .settings: SheetStack { RemoteComputerSettingsPage(deviceId: deviceId) }.sheetNotices()
            case .pairing(let device): RemotePairingSheet(device: device)
            case .files(let path): RemoteFilesSheet(deviceId: deviceId, root: path).sheetNotices()
            case .git(let path): RemoteGitSheet(deviceId: deviceId, cwd: path).sheetNotices()
            case .terminal(let cwd, let id, let fresh): RemoteTerminalSheet(deviceId: deviceId, cwd: cwd, terminalId: id, fresh: fresh).sheetNotices()
            case .preview: RemotePreviewSheet(deviceId: deviceId)
            case .addAgent: RemoteCustomAgentSheet(desk: desk)
            case .addFolder:
                RemoteFolderPicker(deviceId: deviceId, start: "~") { path in Task { await addFolder(path) } }.sheetNotices()
            }
        }
        .alert("重命名电脑", isPresented: $renaming) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("重命名") {
                let next = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !next.isEmpty else { return }
                Task { if let failure = await remote.rename(device: deviceId, to: next) { app.showToast(failure, tone: .warning) } }
            }
            .alertActionDisabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("重命名项目", isPresented: Binding(get: { renamingProject != nil }, set: { if !$0 { renamingProject = nil } }), presenting: renamingProject) { project in
            TextField("名称", text: $projectName)
            Button("取消", role: .cancel) {}
            Button("重命名") {
                let next = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !next.isEmpty else { return }
                Task { if let failure = await remote.update(project: project, name: next) { app.showToast(failure, tone: .warning) } }
            }
            .alertActionDisabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .statsPage("remote-computer")
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button { newSession(in: nil) } label: { Image(systemName: "plus") }
                .disabled(device?.usable != true)
                .accessibilityLabel("新建会话")
            Button { sheet = .settings } label: { Image(systemName: "slider.horizontal.3") }
                .accessibilityLabel("电脑设置")
        }
    }

    // MARK: The top

    private func header(_ device: RemoteDevice) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Button {
                    name = device.name
                    renaming = true
                } label: {
                    Text(device.name).font(.title2.weight(.bold)).foregroundStyle(Palette.ink).lineLimit(1).minimumScaleFactor(0.7)
                }
                .buttonStyle(.plain)
                .disabled(device.owner != nil || !device.usable)
                .accessibilityHint(device.owner == nil ? Text("点按可重命名") : Text(""))
                if device.encrypted {
                    Button {
                        if device.needsPairing { sheet = .pairing(device) } else { sheet = .settings }
                    } label: {
                        Image(systemName: device.needsPairing ? "lock.open" : "lock").font(.subheadline).foregroundStyle(Palette.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(device.needsPairing ? Text("还没有配对") : Text("端到端加密"))
                }
                if let owner = device.owner {
                    Label(owner, systemImage: "person.2").font(.caption.weight(.medium)).foregroundStyle(Palette.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Palette.control, in: Capsule())
                        .accessibilityLabel(Text("\(owner) 共享的"))
                }
            }
            HStack(spacing: 6) {
                Circle().fill(dotColor(device)).frame(width: 7, height: 7)
                Text(stateText(device))
                if device.encrypted {
                    Text(verbatim: "·")
                    Text(device.needsPairing ? "还没有配对" : "端到端加密")
                }
            }
            .font(.footnote)
            .foregroundStyle(Palette.secondary)
            if let host { Text(host).font(.footnote).foregroundStyle(Palette.secondary).lineLimit(1) }
            if let trouble = remote.troubles[deviceId] {
                Label(trouble, systemImage: "wifi.exclamationmark").font(.footnote).foregroundStyle(Palette.secondary)
            }
        }
        .padding(.top, 4)
    }

    private func dotColor(_ device: RemoteDevice) -> Color {
        if !device.online { return Palette.faint }
        return remote.troubles[deviceId] != nil ? Palette.waiting : Palette.running
    }

    private func stateText(_ device: RemoteDevice) -> String {
        if !device.online { return RemoteDeviceText.status(device) }
        return remote.troubles[deviceId] != nil ? String(localized: "连接有问题") : String(localized: "在线")
    }

    private func unpaired(_ device: RemoteDevice) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "lock").font(.system(size: 30, weight: .light)).foregroundStyle(Palette.secondary)
            Text("还没有配对").font(.headline).foregroundStyle(Palette.ink).padding(.top, 6)
            Text("这台电脑开了端到端加密，内容只有电脑和配对过的设备能看到，服务器也看不到。配对一次就行。")
                .font(.subheadline).foregroundStyle(Palette.secondary).multilineTextAlignment(.center)
            Button("和这部手机配对") { Haptics.tap(); sheet = .pairing(device) }
                .buttonStyle(.capsule(height: 44))
                .disabled(!device.online)
                .padding(.top, 8)
            if !device.online { Text("电脑离线，上线后才能配对。").font(.caption).foregroundStyle(Palette.secondary) }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    private var encryptionOff: some View {
        Button { sheet = .settings } label: {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.lock").foregroundStyle(Palette.waiting)
                Text("这台电脑以前用端到端加密和这部手机配对，现在服务器说它没有加密。去确认一下。")
                    .font(.footnote).foregroundStyle(Palette.ink).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Palette.faint)
            }
            .padding(14)
            .background(Palette.waiting.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.top, 16)
    }

    // MARK: Tabs

    private func shownTabs(_ device: RemoteDevice) -> [(Tab, LocalizedStringKey)] {
        var tabs: [(Tab, LocalizedStringKey)] = [(.overview, "概览"), (.conversations, "对话"), (.terminals, "终端"), (.files, "文件与 Git")]
        // Pages pass through the account's server; a computer reached at its own address has none.
        if device.link == .account { tabs.append((.previews, "预览")) }
        if device.owner == nil { tabs.append((.logs, "日志")) }
        return tabs
    }

    private func tabs(_ device: RemoteDevice) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(shownTabs(device), id: \.0) { item, title in
                    Button {
                        guard tab != item else { return }
                        Haptics.select()
                        tab = item
                    } label: {
                        Text(title)
                            .font(.subheadline.weight(tab == item ? .semibold : .regular))
                            .foregroundStyle(tab == item ? Palette.ink : Palette.secondary)
                            .padding(.horizontal, 14)
                            .frame(height: 34)
                            .background { if tab == item { Capsule().fill(Palette.control) } }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(tab == item ? .isSelected : [])
                }
            }
        }
        .scrollClipDisabled()
    }

    @ViewBuilder
    private func content(_ device: RemoteDevice) -> some View {
        switch tab {
        case .overview:
            VStack(alignment: .leading, spacing: 28) {
                agentsSection(device)
                projectsSection(device)
                recentSection(device)
            }
        case .conversations: conversations(device)
        case .terminals: RemoteTerminalsPanel(deviceId: deviceId, usable: device.usable, reload: sheetsClosed) { id, fresh in sheet = .terminal(cwd: nil, id: id, fresh: fresh) }
        case .files: files(device)
        case .previews: RemotePreviewsPanel(desk: previews, usable: device.usable, reload: sheetsClosed) { sheet = .preview }
        case .logs: RemoteLogsPanel(deviceId: deviceId, usable: device.usable)
        }
    }

    // MARK: 概览 · agents

    private func agentsSection(_ device: RemoteDevice) -> some View {
        let installed = desk.records.filter { $0.agent.installed || $0.custom }
        let missing = desk.records.filter { !$0.agent.installed && !$0.custom }
        return VStack(alignment: .leading, spacing: 4) {
            RemoteSectionLabel(title: "智能体") {
                HStack(spacing: 4) {
                    Button { Task { await refreshAgents() } } label: {
                        Label("刷新", systemImage: "arrow.clockwise").labelStyle(.titleAndIcon).font(.footnote)
                    }
                    .disabled(!device.usable)
                    if !shared {
                        Button { sheet = .addAgent } label: { Image(systemName: "plus").font(.footnote.weight(.medium)).frame(width: 36, height: 36, alignment: .trailing).contentShape(Rectangle()) }
                            .disabled(!device.usable || !desk.loaded)
                            .accessibilityLabel("添加自定义智能体")
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.ink)
            }
            if !desk.loaded {
                if let failure = desk.failure {
                    note(failure)
                } else if device.usable {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在读取…").font(.subheadline).foregroundStyle(Palette.secondary) }
                        .padding(.vertical, 8)
                } else {
                    note(String(localized: "电脑离线，上线后才能看到它的智能体。"))
                }
            } else if installed.isEmpty {
                note(String(localized: "这台电脑上还没有智能体。"))
            }
            ForEach(installed) { agentRow($0, device: device) }
            if !missing.isEmpty { uninstalled(missing) }
        }
    }

    private func agentRow(_ record: RemoteAgentRecord, device: RemoteDevice) -> some View {
        let agent = record.agent
        let update = desk.updates[agent.type]
        let busy = working == agent.type || record.job?.running == true
        return HStack(spacing: 12) {
            RemoteAgentMark(type: agent.type, size: 24).foregroundStyle(agent.enabled ? Palette.ink : Palette.faint)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(agent.name).font(.callout.weight(.medium)).foregroundStyle(agent.enabled ? Palette.ink : Palette.secondary).lineLimit(1)
                    if agent.installed, agent.enabled {
                        Circle().fill(agent.status == "error" ? Palette.removed : Palette.running).frame(width: 7, height: 7)
                    }
                }
                Text(agentLine(record)).font(.footnote).foregroundStyle(agent.status == "error" && agent.enabled ? Palette.removed : Palette.secondary).lineLimit(1)
            }
            // A few letters of the name stay, whatever else the row holds.
            .frame(minWidth: 60, alignment: .leading)
            Spacer(minLength: 4)
            if busy {
                ProgressView().controlSize(.small)
            } else if let update, update.available, update.can, !shared {
                Button { Task { await updateAgent(agent.type) } } label: {
                    // The whole of it where there is room; the version, then the mark alone, where there is not.
                    ViewThatFits(in: .horizontal) {
                        updateCapsule(Label(update.latest.map { String(localized: "更新至 \(Self.version($0))") } ?? String(localized: "更新"), systemImage: "arrow.up.circle"))
                        if let latest = update.latest { updateCapsule(Label(Self.version(latest), systemImage: "arrow.up.circle")) }
                        updateCapsule(Image(systemName: "arrow.up.circle"))
                    }
                }
                .buttonStyle(.plain)
                .disabled(!device.usable)
                // Offered the room before the name is: the version is the news.
                .layoutPriority(1)
                .accessibilityLabel(update.latest.map { Text("更新至 \(Self.version($0))") } ?? Text("更新"))
            }
            if agent.enabled, agent.installed, !shared {
                Button { Task { await act(agent.type, "restart", "agent.restart") } } label: {
                    Image(systemName: "arrow.clockwise").font(.subheadline).foregroundStyle(Palette.secondary).frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .disabled(!device.usable || busy)
                .accessibilityLabel(Text("重新启动 \(agent.name)"))
            }
            NavigationLink { RemoteAgentPage(desk: desk, type: agent.type) } label: {
                Image(systemName: "gearshape").font(.subheadline).foregroundStyle(Palette.secondary).frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("\(agent.name) 的设置"))
            if !shared {
                Toggle("", isOn: Binding(get: { agent.enabled }, set: { on in
                    Task { await act(agent.type, on ? "enable" : "disable", on ? "agent.enable" : "agent.disable") }
                }))
                .labelsHidden()
                .toggleStyle(.appSwitch)
                .disabled(!device.usable || busy)
                .accessibilityLabel(Text("启用 \(agent.name)"))
            }
        }
        .frame(minHeight: 54)
    }

    private func updateCapsule(_ label: some View) -> some View {
        label.font(.footnote).foregroundStyle(Palette.ink).lineLimit(1).fixedSize()
            .padding(.horizontal, 10).frame(height: 30)
            .background(Palette.control, in: Capsule())
    }

    /// `2.1.353` as `v2.1.353`; a version written otherwise as it is.
    static func version(_ raw: String) -> String { raw.first?.isNumber == true ? "v" + raw : raw }

    private func agentLine(_ record: RemoteAgentRecord) -> String {
        if let job = record.job, job.running { return job.said }
        let agent = record.agent
        if !agent.enabled { return String(localized: "已停用") }
        if agent.status == "error", let problem = agent.problem, !problem.isEmpty { return problem }
        return String(localized: "\(record.sessions) 个对话") + " · " + agent.statusText
    }

    private func uninstalled(_ missing: [RemoteAgentRecord]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                Haptics.select()
                withAnimation(.snappy(duration: 0.2)) { showUninstalled.toggle() }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Palette.secondary)
                        .rotationEffect(.degrees(showUninstalled ? 90 : 0))
                        .frame(width: 24)
                    Text("未安装 · \(missing.count)").font(.callout).foregroundStyle(Palette.secondary).lineLimit(1).fixedSize()
                    Spacer(minLength: 8)
                    if !showUninstalled {
                        // As many marks as there is room for.
                        ViewThatFits(in: .horizontal) {
                            ForEach([8, 6, 4, 2], id: \.self) { count in
                                HStack(spacing: 10) {
                                    ForEach(missing.prefix(count)) { RemoteAgentMark(type: $0.agent.type, size: 17).foregroundStyle(Palette.secondary) }
                                }
                            }
                        }
                    }
                }
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(showUninstalled ? Text("已展开") : Text("已收起"))
            if showUninstalled {
                ForEach(missing) { record in
                    NavigationLink { RemoteAgentPage(desk: desk, type: record.agent.type) } label: {
                        HStack(spacing: 12) {
                            RemoteAgentMark(type: record.agent.type, size: 24).foregroundStyle(Palette.secondary)
                            Text(record.agent.name).font(.callout).foregroundStyle(Palette.ink).lineLimit(1)
                            Spacer(minLength: 8)
                            if record.job?.running == true {
                                ProgressView().controlSize(.small)
                            } else if !shared {
                                Text("安装").font(.footnote).foregroundStyle(Palette.ink)
                                    .padding(.horizontal, 12).frame(height: 30)
                                    .background(Palette.control, in: Capsule())
                            }
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Palette.faint)
                        }
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: 概览 · projects

    /// The computer's projects as its list has them: pinned first, then those at work, then the most recently used.
    private func projectGroups() -> [(project: RemoteProject, sessions: [RemoteSession])] {
        let byProject = remote.byProject
        let groups = remote.projects.filter { $0.deviceId == deviceId }.compactMap { project -> (project: RemoteProject, sessions: [RemoteSession])? in
            let rows = byProject[project.id] ?? []
            guard !rows.isEmpty || project.pinned || project.manual else { return nil }
            return (project, rows)
        }
        func latest(_ group: (project: RemoteProject, sessions: [RemoteSession])) -> Date {
            max(group.sessions.map(\.sortAt).max() ?? .distantPast, group.project.manual ? group.project.updated ?? .distantPast : .distantPast)
        }
        return groups.sorted { a, b in
            if a.project.pinned != b.project.pinned { return a.project.pinned }
            let aBusy = a.sessions.contains { $0.status.busy }, bBusy = b.sessions.contains { $0.status.busy }
            if aBusy != bBusy { return aBusy }
            let aLatest = latest(a), bLatest = latest(b)
            if aLatest != bLatest { return aLatest > bLatest }
            return a.project.name.localizedStandardCompare(b.project.name) == .orderedAscending
        }
    }

    private func projectsSection(_ device: RemoteDevice) -> some View {
        let groups = projectGroups()
        let shown = allProjects ? groups : Array(groups.prefix(Self.projectsShown))
        return VStack(alignment: .leading, spacing: 8) {
            RemoteSectionLabel(title: "项目") {
                if !shared {
                    Button { sheet = .addFolder } label: {
                        Label("添加项目目录", systemImage: "folder.badge.plus").labelStyle(.titleAndIcon).font(.footnote)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.ink)
                    .disabled(!device.usable)
                }
            }
            if groups.isEmpty {
                note(String(localized: "还没有项目。在一个文件夹里开始会话，或者添加一个项目目录。"))
            }
            LazyVStack(spacing: 8) {
                ForEach(shown, id: \.project.id) { group in projectCard(group.project, count: group.sessions.count, device: device) }
            }
            if groups.count > Self.projectsShown {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { allProjects.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(allProjects ? "收起" : "显示全部 \(groups.count) 个")
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).rotationEffect(.degrees(allProjects ? -90 : 0))
                    }
                    .font(.footnote).foregroundStyle(Palette.secondary)
                    .frame(minHeight: 36)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func projectCard(_ project: RemoteProject, count: Int, device: RemoteDevice) -> some View {
        HStack(spacing: 4) {
            Button {
                Haptics.select()
                projectFilter = project.id
                tab = .conversations
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "folder").font(.callout).foregroundStyle(Palette.secondary).frame(width: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(project.name).font(.callout.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1)
                            if project.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Palette.secondary) }
                        }
                        Text(verbatim: "\(Self.tilde(project.path)) · \(String(localized: "\(count) 个对话"))")
                            .font(.footnote).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 14)
                .padding(.leading, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("查看这个项目的对话"))
            Button { newSession(in: project) } label: {
                Image(systemName: "plus").font(.callout.weight(.medium)).foregroundStyle(Palette.ink).frame(width: 40, height: 44)
            }
            .buttonStyle(.plain)
            .disabled(!device.usable)
            .accessibilityLabel(Text("在「\(project.name)」里新建会话"))
            projectMenu(project, device: device) {
                Image(systemName: "ellipsis").font(.callout.weight(.medium)).foregroundStyle(Palette.ink).frame(width: 40, height: 44)
            }
            .padding(.trailing, 6)
        }
        .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func projectMenu<Label: View>(_ project: RemoteProject, device: RemoteDevice, @ViewBuilder label: () -> Label) -> some View {
        Menu {
            Button { newSession(in: project) } label: { SwiftUI.Label("新建会话", systemImage: "square.and.pencil") }.disabled(!device.usable)
            Button { projectFilter = project.id; tab = .conversations } label: { SwiftUI.Label("查看对话", systemImage: "bubble.left.and.bubble.right") }
            Button { sheet = .files(project.path) } label: { SwiftUI.Label("浏览文件", systemImage: "folder") }.disabled(!device.usable)
            Button { sheet = .git(project.path) } label: { SwiftUI.Label("Git 改动", systemImage: "arrow.triangle.branch") }.disabled(!device.usable)
            Button { sheet = .terminal(cwd: project.path, id: nil, fresh: false) } label: { SwiftUI.Label("打开终端", systemImage: "apple.terminal") }.disabled(!device.usable)
            if !shared {
                Divider()
                Button {
                    projectName = project.name
                    renamingProject = project
                } label: { SwiftUI.Label("重命名", systemImage: "pencil") }
                .disabled(!device.usable)
                Button {
                    Task { if let failure = await remote.update(project: project, pinned: !project.pinned) { app.showToast(failure, tone: .warning) } }
                } label: { SwiftUI.Label(project.pinned ? "取消置顶" : "置顶", systemImage: project.pinned ? "pin.slash" : "pin") }
                .disabled(!device.usable)
            }
            Divider()
            Button {
                copyToPasteboard(project.path)
                app.showToast(String(localized: "已复制"), tone: .success)
            } label: { SwiftUI.Label("复制路径", systemImage: "doc.on.doc") }
        } label: { label() }
        .accessibilityLabel("更多")
    }

    // MARK: 概览 · latest

    private func recentSection(_ device: RemoteDevice) -> some View {
        let sessions = remote.listed().filter { $0.deviceId == deviceId }
        return VStack(alignment: .leading, spacing: 4) {
            RemoteSectionLabel(title: "最近") {
                if sessions.count > Self.recentShown {
                    Button { tab = .conversations } label: {
                        HStack(spacing: 4) {
                            Text("显示全部 \(sessions.count) 个")
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        }
                        .font(.footnote)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.secondary)
                }
            }
            if sessions.isEmpty { note(String(localized: "这台电脑上还没有对话。")) }
            ForEach(sessions.prefix(Self.recentShown)) { sessionRow($0, place: true) }
        }
    }

    // MARK: 对话

    private func conversations(_ device: RemoteDevice) -> some View {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ session: RemoteSession) -> Bool {
            words.isEmpty || session.displayTitle.localizedCaseInsensitiveContains(words) || session.agentTag.localizedCaseInsensitiveContains(words)
        }
        let groups = projectGroups().filter { projectFilter == nil || $0.project.id == projectFilter }
            .map { ($0.project, $0.sessions.filter(matches)) }
            .filter { !$0.1.isEmpty || (words.isEmpty && projectFilter != nil) }
        let loose = projectFilter == nil ? (remote.byProject[""] ?? []).filter { $0.deviceId == deviceId && matches($0) } : []
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Palette.secondary)
                    TextField("筛选对话", text: $query).font(.callout).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.faint) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除")
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(Palette.grouped, in: Capsule())
                if !shared {
                    Button { sheet = .addFolder } label: {
                        Image(systemName: "folder.badge.plus").font(.callout).foregroundStyle(Palette.ink).frame(width: 44, height: 44)
                            .background(Palette.grouped, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!device.usable)
                    .accessibilityLabel("添加项目目录")
                }
            }
            if let filter = projectFilter, let project = remote.project(filter) {
                Button { projectFilter = nil } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder")
                        Text(project.name).lineLimit(1)
                        Image(systemName: "xmark").font(.caption.weight(.semibold))
                    }
                    .font(.footnote).foregroundStyle(Palette.ink)
                    .padding(.horizontal, 12).frame(height: 32)
                    .overlay(Capsule().strokeBorder(Palette.stroke))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("只看「\(project.name)」，点按取消"))
            }
            if groups.isEmpty && loose.isEmpty {
                Text(remote.listed().contains { $0.deviceId == deviceId } ? "没有符合的对话。" : "这台电脑上还没有对话。")
                    .font(.subheadline).foregroundStyle(Palette.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 40)
            }
            // Drawn as they scroll into view: a project can hold hundreds.
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(groups, id: \.0.id) { project, sessions in
                    Section {
                        if sessions.isEmpty { note(String(localized: "这个项目里还没有对话。")) }
                        ForEach(sessions) { sessionRow($0, place: false) }
                    } header: {
                        HStack(spacing: 6) {
                            Image(systemName: "folder").font(.caption)
                            Text(project.name).font(.footnote.weight(.semibold)).lineLimit(1)
                            if project.pinned { Image(systemName: "pin.fill").font(.caption2) }
                            Text(verbatim: "\(Self.tilde(project.path)) · \(sessions.count)").font(.footnote).lineLimit(1).truncationMode(.middle).opacity(0.75)
                            Spacer(minLength: 4)
                            Button { newSession(in: project) } label: { Image(systemName: "plus").frame(width: 34, height: 34) }
                                .buttonStyle(.plain)
                                .disabled(!device.usable)
                                .accessibilityLabel(Text("在「\(project.name)」里新建会话"))
                            projectMenu(project, device: device) { Image(systemName: "ellipsis").frame(width: 34, height: 34) }
                        }
                        .foregroundStyle(Palette.secondary)
                        .padding(.top, 12)
                    }
                }
                if !loose.isEmpty {
                    Section {
                        ForEach(loose) { sessionRow($0, place: false) }
                    } header: {
                        Text(verbatim: "\(String(localized: "未分组")) · \(loose.count)").font(.footnote.weight(.semibold)).foregroundStyle(Palette.secondary)
                            .frame(minHeight: 34, alignment: .bottom)
                            .padding(.top, 12)
                    }
                }
            }
        }
    }

    private func sessionRow(_ session: RemoteSession, place: Bool) -> some View {
        Button {
            Haptics.tap()
            opened?()
            app.open(session: RemoteStore.selection(session.id))
        } label: {
            HStack(spacing: 12) {
                RemoteAgentMark(type: session.agentType, size: 18).foregroundStyle(Palette.secondary.opacity(0.75)).frame(width: 24)
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.displayTitle).font(.callout).foregroundStyle(Palette.ink).lineLimit(1)
                    Text(sessionLine(session, place: place)).font(.footnote).foregroundStyle(session.waiting ? Palette.waiting : Palette.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                if session.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Palette.faint) }
                if session.waiting {
                    StatusDot(state: .waiting)
                } else if session.working {
                    StatusDot(state: .running)
                } else if session.hasUnread {
                    Circle().fill(Palette.ink).frame(width: 7, height: 7).accessibilityLabel(Text("已完成"))
                }
            }
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Haptics.tap()
                Task { _ = await remote.setPinned(session.id, !session.pinned) }
            } label: { Label(session.pinned ? "取消置顶" : "置顶", systemImage: session.pinned ? "pin.slash" : "pin") }
            Button {
                Haptics.tap()
                Task { _ = await remote.setArchived(session.id, true) }
            } label: { Label("归档", systemImage: "archivebox") }
        }
    }

    private func sessionLine(_ session: RemoteSession, place: Bool) -> String {
        var parts: [String] = []
        if session.waiting { parts.append(String(localized: "等你处理")) } else if session.working { parts.append(String(localized: "运行中")) }
        parts.append(session.agentTag)
        if place { parts.append(remote.place(of: session)) }
        parts.append(DrawerView.relative(session.sortAt))
        return parts.joined(separator: " · ")
    }

    // MARK: 文件与 Git

    private func files(_ device: RemoteDevice) -> some View {
        let projects = projectGroups().map(\.project)
        return VStack(alignment: .leading, spacing: 8) {
            RemoteSectionLabel(title: "位置") { EmptyView() }
            folderCard(name: String(localized: "主目录"), path: "~", git: false, device: device)
            LazyVStack(spacing: 8) {
                ForEach(projects) { folderCard(name: $0.name, path: $0.path, git: true, device: device) }
            }
            Text("在项目里点 Git 可以看分支、改动和差异。改文件交给智能体。")
                .font(.footnote).foregroundStyle(Palette.secondary).padding(.top, 6)
        }
    }

    private func folderCard(name: String, path: String, git: Bool, device: RemoteDevice) -> some View {
        HStack(spacing: 4) {
            Button { sheet = .files(path) } label: {
                HStack(spacing: 12) {
                    Image(systemName: path == "~" ? "house" : "folder").font(.callout).foregroundStyle(Palette.secondary).frame(width: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).font(.callout.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1)
                        Text(verbatim: Self.tilde(path)).font(.footnote).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 14)
                .padding(.leading, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("浏览文件"))
            if git {
                Button { sheet = .git(path) } label: {
                    Label("Git", systemImage: "arrow.triangle.branch").labelStyle(.titleAndIcon).font(.footnote).foregroundStyle(Palette.ink)
                        .padding(.horizontal, 12).frame(height: 34)
                        .background(Palette.control, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 12)
            }
        }
        .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .disabled(!device.usable)
    }

    // MARK: Parts

    private func note(_ text: String) -> some View {
        Text(text).font(.subheadline).foregroundStyle(Palette.secondary).padding(.vertical, 8)
    }

    /// A path from the home folder as `~/…`.
    static func tilde(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts[0].isEmpty, parts[1] == "Users" || parts[1] == "home", !parts[2].isEmpty else { return path }
        return (["~"] + parts.dropFirst(3)).joined(separator: "/")
    }

    // MARK: Doing

    private func newSession(in project: RemoteProject?) {
        Haptics.tap()
        opened?()
        app.remoteSessionRequest = RemoteSessionTarget(deviceId: deviceId, projectId: project?.id)
    }

    private func refresh() async {
        await remote.refresh()
        await refreshAgents()
        if tab == .previews { await previews.load() }
    }

    private func refreshAgents() async {
        await desk.rescan()
        await desk.checkUpdates(force: true)
    }

    /// The computer's name for itself, its system and its processor.
    private func readHost() async {
        guard let info = try? await remote.links.call(deviceId, RemoteService.device, "info") else { return }
        let platform = info["platform"].string ?? device?.platform ?? ""
        let system = switch platform.lowercased() {
        case "darwin", "macos": "macOS"
        case "win32", "windows": "Windows"
        case "linux": "Linux"
        default: platform
        }
        // Another phone (`RemoteHost`): it can only call itself macOS there.
        guard device?.isPhone != true else { host = device?.platform; return }
        host = [info["hostname"].string, system, info["arch"].string].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
    }

    private func act(_ type: String, _ method: String, _ counted: String) async {
        guard working == nil else { return }
        working = type
        defer { working = nil }
        do {
            _ = try await desk.call(method, ["agent_id": .string(type)], again: method != "restart", timeout: .seconds(90))
            RemoteStats.record(counted, ["agent": RemoteStats.agent(type)])
            await remote.loadAgents(on: deviceId)
        } catch {
            RemoteStats.ended(counted, error, ["agent": RemoteStats.agent(type)])
            app.showToast(RemoteError(error).message, tone: .warning)
        }
    }

    private func updateAgent(_ type: String) async {
        guard working == nil else { return }
        working = type
        defer { working = nil }
        do {
            let value = try await desk.call("update", ["agent_id": .string(type)], again: false, timeout: .seconds(900))
            guard value["state"].string == "succeeded" else {
                throw RemoteError(kind: .rejected, message: value["error"].string ?? String(localized: "没有更新成功，请在电脑上更新"))
            }
            RemoteStats.record("agent.update", ["agent": RemoteStats.agent(type)])
            desk.clearUpdate(type)
            Haptics.success()
            await desk.checkUpdates(type, force: true)
        } catch {
            RemoteStats.ended("agent.update", error, ["agent": RemoteStats.agent(type)])
            app.showToast(RemoteError(error).message, tone: .warning)
        }
    }

    private func addFolder(_ path: String) async {
        do {
            _ = try await remote.project(on: deviceId, path: path)
            RemoteStats.record("project.add")
        } catch {
            RemoteStats.ended("project.add", error)
            app.showToast(RemoteError(error).message, tone: .warning)
        }
    }
}

/// A section's name on the computer's page, small and grey, with what can be done there at the end.
struct RemoteSectionLabel<Actions: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.footnote.weight(.semibold)).foregroundStyle(Palette.secondary)
            Spacer(minLength: 8)
            actions()
        }
        .frame(minHeight: 40)
    }
}

/// An agent's own mark (Agents Anywhere's), drawn in the text's colour; a generic one for an agent without.
struct RemoteAgentMark: View {
    let type: String
    var size: CGFloat = 22

    var body: some View {
        Group {
            if let asset = Self.asset(type) {
                Image(asset).renderingMode(.template).resizable().scaledToFit()
            } else {
                Image(systemName: "terminal").resizable().scaledToFit().padding(size * 0.08)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private static let marks: [String: String] = [
        "amp": "aa-AgentAmp", "antigravity": "aa-AgentAntigravity", "agy": "aa-AgentAntigravity", "auggie": "aa-AgentAuggie",
        "claude": "aa-AgentClaudeCode", "claudecode": "aa-AgentClaudeCode", "codebuddy": "aa-AgentCodebuddy", "cbc": "aa-AgentCodebuddy",
        "codex": "aa-AgentCodex", "copilot": "aa-AgentCopilot", "githubcopilot": "aa-AgentCopilot", "cursor": "aa-AgentCursor",
        "devin": "aa-AgentDevin", "dirac": "aa-AgentDirac", "droid": "aa-AgentDroid", "dsh": "aa-AgentDeepSeek", "deepseek": "aa-AgentDeepSeek",
        "deepseekharness": "aa-AgentDeepSeek", "goose": "aa-AgentGoose", "grok": "aa-AgentGrok", "junie": "aa-AgentJunie",
        "kilo": "aa-AgentKilo", "kimi": "aa-AgentKimi", "kimicode": "aa-AgentKimi", "minimax": "aa-AgentMinimax", "mcode": "aa-AgentMinimax",
        "omp": "aa-AgentOmp", "ohmypi": "aa-AgentOmp", "opencode": "aa-AgentOpencode", "pi": "aa-AgentPi", "qoder": "aa-AgentQoder",
        "qwen": "aa-AgentQwen", "qwencode": "aa-AgentQwen", "vibe": "aa-AgentVibe", "vtcode": "aa-AgentVtcode", "workbuddy": "aa-AgentWorkbuddy",
    ]

    static func asset(_ type: String) -> String? {
        let id = type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let compact = String(id.filter { !$0.isWhitespace && $0 != "_" && $0 != "-" })
        if let mark = marks[compact] { return mark }
        for (prefix, mark) in [("claude", "aa-AgentClaudeCode"), ("codex", "aa-AgentCodex"), ("codebuddy", "aa-AgentCodebuddy"), ("antigravity", "aa-AgentAntigravity"),
                               ("dsh", "aa-AgentDeepSeek"), ("minimax", "aa-AgentMinimax"), ("qoder", "aa-AgentQoder"), ("workbuddy", "aa-AgentWorkbuddy"), ("pi-", "aa-AgentPi")]
        where id.hasPrefix(prefix) { return mark }
        return nil
    }
}

// MARK: - 终端

/// The terminals open on the computer, to go on in one, or start another.
struct RemoteTerminalsPanel: View {
    let deviceId: String
    let usable: Bool
    /// Changes when the list may have: read again.
    var reload = 0
    /// A terminal to open (nil: a new one, when the flag says so).
    let open: (String?, Bool) -> Void
    @Environment(AppModel.self) private var app
    @State private var terminals: [Entry]?
    @State private var failure: String?

    private struct Entry: Identifiable, Hashable {
        let id: String
        let title: String
        let cwd: String
        let running: Bool
        let agent: Bool

        init?(_ json: JSON) {
            guard let id = json["id"].string else { return nil }
            self.id = id
            cwd = json["cwd"].string ?? ""
            let given = json["title"].string ?? ""
            title = given.isEmpty ? RemoteFileLinks.displayName(cwd) : given
            running = json["running"].bool ?? false
            agent = json["owner"].string == "agent"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RemoteSectionLabel(title: "终端") {
                Button { open(nil, true) } label: {
                    Label("新建终端", systemImage: "plus").labelStyle(.titleAndIcon).font(.footnote)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.ink)
                .disabled(!usable)
            }
            if let failure {
                Text(failure).font(.subheadline).foregroundStyle(Palette.secondary).padding(.vertical, 8)
            } else if let terminals {
                if terminals.isEmpty {
                    Text("电脑上没有打开的终端。").font(.subheadline).foregroundStyle(Palette.secondary).padding(.vertical, 8)
                }
                ForEach(terminals) { terminal in
                    Button { open(terminal.id, false) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "apple.terminal").font(.callout).foregroundStyle(Palette.secondary).frame(width: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(terminal.title).font(.callout.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1)
                                    if terminal.agent {
                                        Text("智能体").font(.caption2.weight(.medium)).foregroundStyle(Palette.secondary)
                                            .padding(.horizontal, 6).padding(.vertical, 2).background(Palette.control, in: Capsule())
                                    }
                                }
                                Text(verbatim: RemoteComputerPage.tilde(terminal.cwd)).font(.footnote).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            if terminal.running {
                                Circle().fill(Palette.running).frame(width: 7, height: 7).accessibilityLabel(Text("运行中"))
                            } else {
                                Text("已退出").font(.footnote).foregroundStyle(Palette.faint)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .disabled(!usable)
                }
            } else if usable {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 30)
            } else {
                Text("电脑离线，上线后才能用终端。").font(.subheadline).foregroundStyle(Palette.secondary).padding(.vertical, 8)
            }
        }
        // Each time the tab shows: those opened or closed meanwhile are in it.
        .task(id: "\(usable)-\(reload)") { await load() }
    }

    private func load() async {
        guard usable else { return }
        do {
            terminals = try await app.remote.links.call(deviceId, RemoteService.terminals, "list")["terminals"].array.compactMap(Entry.init)
            failure = nil
        } catch {
            let problem = RemoteError(error)
            if problem.kind != .cancelled { failure = problem.message }
        }
    }
}

// MARK: - 预览

/// The pages a computer serves, opened through the account's server: those open, and the ports
/// something listens on.
struct RemotePreviewsPanel: View {
    let desk: RemotePreviewDesk
    let usable: Bool
    var reload = 0
    /// The whole page, to type a port.
    let more: () -> Void
    @State private var sharing: RemotePreview?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failure = desk.failure {
                Label(failure, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(Palette.ink).padding(.vertical, 8)
            }
            if !desk.previews.isEmpty {
                RemoteSectionLabel(title: "正在预览") { EmptyView() }
                ForEach(desk.previews) { preview in
                    HStack(spacing: 4) {
                        Button { Task { await desk.visit(preview) } } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "macwindow").font(.callout).foregroundStyle(Palette.secondary).frame(width: 24)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(preview.name).font(.callout.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1)
                                    Text(desk.note(preview)).font(.footnote).foregroundStyle(preview.status == "error" ? Palette.removed : Palette.secondary).lineLimit(2)
                                }
                                Spacer(minLength: 0)
                                if desk.working == preview.id { ProgressView().controlSize(.small) }
                            }
                            .padding(.vertical, 14)
                            .padding(.leading, 16)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Menu {
                            RemotePreviewActions(preview: preview, desk: desk) { sharing = preview }
                        } label: {
                            Image(systemName: "ellipsis").font(.callout.weight(.medium)).foregroundStyle(Palette.ink).frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("更多")
                        .padding(.trailing, 6)
                    }
                    .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .disabled(desk.working != nil && desk.working != preview.id)
                }
            }
            RemoteSectionLabel(title: "电脑上的网页服务") {
                Button(action: more) { Label("其他端口", systemImage: "number").labelStyle(.titleAndIcon).font(.footnote) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.ink)
                    .disabled(!usable)
            }
            .padding(.top, desk.previews.isEmpty ? 0 : 18)
            if desk.ports != nil {
                ForEach(desk.free) { port in
                    Button { Task { await desk.open(port.number, host: port.host) } } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "network").font(.callout).foregroundStyle(Palette.secondary).frame(width: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: "\(port.number)").font(.callout.weight(.medium).monospacedDigit()).foregroundStyle(Palette.ink)
                                if let process = port.process, !process.isEmpty { Text(process).font(.footnote).foregroundStyle(Palette.secondary).lineLimit(1) }
                            }
                            Spacer(minLength: 8)
                            if desk.working == "\(port.number)" { ProgressView().controlSize(.small) } else { Text("打开").font(.footnote).foregroundStyle(Palette.ink) }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .disabled(desk.working != nil || !usable)
                }
                if desk.free.isEmpty {
                    Text(desk.previews.isEmpty ? "电脑上没有正在运行的网页服务。" : "没有别的网页服务了。").font(.subheadline).foregroundStyle(Palette.secondary).padding(.vertical, 8)
                }
            } else if desk.failure == nil, usable {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 30)
            }
            Text("电脑上正在运行的本地网页，比如智能体刚启动的开发服务器。点一下就能在手机上打开看。")
                .font(.footnote).foregroundStyle(Palette.secondary).padding(.top, 6)
        }
        .task(id: "\(usable)-\(reload)") { if usable { await desk.load() } }
        .previewSharing($sharing, desk: desk)
    }
}

// MARK: - 日志

/// What the computer's Agents Anywhere has been writing down, newest first, kept current.
struct RemoteLogsPanel: View {
    let deviceId: String
    let usable: Bool
    @Environment(AppModel.self) private var app
    @State private var entries: [Entry] = []
    @State private var loaded = false
    @State private var failure: String?
    @State private var level = "info"

    struct Entry: Identifiable, Hashable {
        let seq: Int
        let time: Date?
        let level: String
        let source: String
        let message: String
        var id: Int { seq }

        init?(_ json: JSON) {
            guard let seq = json["seq"].int else { return nil }
            self.seq = seq
            time = RemoteTime.date(json["ts"])
            level = json["level"].string ?? "info"
            source = json["source"].string ?? ""
            message = json["message"].string ?? ""
        }
    }

    private static let service = "aa.v3.Logs"
    private static let most = 500
    private static let levels: [(String, LocalizedStringKey)] = [("debug", "全部"), ("info", "信息及以上"), ("warn", "警告及以上"), ("error", "只看错误")]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            RemoteSectionLabel(title: "Agents Anywhere 的日志") {
                Menu {
                    Picker("级别", selection: $level) {
                        ForEach(Self.levels, id: \.0) { value, title in Text(title).tag(value) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(Self.levels.first { $0.0 == level }?.1 ?? "全部")
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }
                    .font(.subheadline).foregroundStyle(Palette.ink)
                }
            }
            if let failure {
                Text(failure).font(.subheadline).foregroundStyle(Palette.secondary).padding(.vertical, 8)
            } else if !loaded {
                if usable { ProgressView().frame(maxWidth: .infinity).padding(.vertical, 30) } else {
                    Text("电脑离线，上线后才能看日志。").font(.subheadline).foregroundStyle(Palette.secondary).padding(.vertical, 8)
                }
            } else if entries.isEmpty {
                Text("没有日志。").font(.subheadline).foregroundStyle(Palette.secondary).padding(.vertical, 8)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            if let time = entry.time {
                                Text(time.formatted(date: .omitted, time: .standard)).monospacedDigit()
                            }
                            Text(entry.level.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(color(entry.level))
                            if !entry.source.isEmpty { Text(entry.source).lineLimit(1) }
                        }
                        .font(.caption2)
                        .foregroundStyle(Palette.secondary)
                        Text(entry.message).font(.caption.monospaced()).foregroundStyle(Palette.ink).lineLimit(6).textSelection(.enabled)
                    }
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                }
            }
        }
        .task(id: "\(usable)-\(level)") { await follow() }
    }

    private func color(_ level: String) -> Color {
        switch level {
        case "error": Palette.removed
        case "warn": Palette.waiting
        default: Palette.secondary
        }
    }

    /// The latest page, then each new line as it is written, until the tab goes.
    private func follow() async {
        guard usable else { return }
        entries = []
        loaded = false
        failure = nil
        do {
            let page = try await app.remote.links.call(deviceId, Self.service, "list", ["limit": 200, "min_level": .string(level)])
            entries = page["entries"].array.compactMap(Entry.init).sorted { $0.seq > $1.seq }
            loaded = true
            var request: [String: JSON] = ["min_level": .string(level)]
            if let last = entries.first?.seq { request["after_seq"] = .number(Double(last)) } else { request["tail"] = 0 }
            for try await event in try await app.remote.links.stream(deviceId, Self.service, "watch", .object(request)) {
                guard let entry = Entry(event), !entries.contains(where: { $0.seq == entry.seq }) else { continue }
                entries.insert(entry, at: 0)
                if entries.count > Self.most { entries.removeLast(entries.count - Self.most) }
            }
        } catch {
            let problem = RemoteError(error)
            if problem.kind != .cancelled, !loaded { failure = problem.message }
        }
    }
}
