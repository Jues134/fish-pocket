import SwiftUI

/// Whether a computer's agents can work with the account's others: the `orches` command is there
/// to call, and the agents have the skill that tells them how.
struct RemoteOrchesStatus: Hashable {
    struct Target: Identifiable, Hashable {
        let id: String
        let name: String
        /// The agent it is for is on this computer.
        let detected: Bool
        let installed: Bool
        let current: Bool
    }

    /// Only the command-line program runs there, not the desktop app: it signs in for this computer
    /// alone, and `orches login` is what opens the account's others to it.
    var commandLine: Bool
    var canInstall: Bool
    var installed: Bool
    var managed: Bool
    var current: Bool
    /// A command of that name is there that is not Agents Anywhere's, and stays as it is.
    var taken: String?
    var needsNewShell: Bool
    var targets: [Target]

    init(_ json: JSON) {
        commandLine = json["host_kind"].string == "cli"
        canInstall = json["can_install_cli"].bool ?? false
        installed = json["cli_installed"].bool ?? false
        managed = json["cli_managed"].bool ?? false
        current = json["cli_up_to_date"].bool ?? false
        taken = ["orches_command", "anywhere_cli_command"].lazy.map { json[$0] }.first { $0["conflict"].bool == true }.flatMap { $0["path"].string ?? $0["external_path"].string }
        needsNewShell = json["needs_shell_restart"].bool ?? false
        targets = json["skill_targets"].array.compactMap { target in
            target["id"].string.map {
                Target(id: $0, name: $0 == "agents" ? String(localized: "其他支持技能的智能体") : Self.name(target["label"].string ?? $0), detected: target["detected"].bool ?? false, installed: target["installed"].bool ?? false, current: target["up_to_date"].bool ?? false)
            }
        }
    }

    /// 「Claude Code (~/.claude/skills)」 without where its skills are kept.
    private static func name(_ label: String) -> String {
        label.firstIndex(of: "(").map { label[..<$0].trimmingCharacters(in: .whitespaces) } ?? label
    }

    /// The agents that are here and were not told yet, or were told by an older version.
    var waiting: [Target] { targets.filter { ($0.detected && !$0.installed) || ($0.installed && !$0.current) } }
    var needsCommand: Bool { !installed || (managed && !current) }
    var ready: Bool { installed && (current || !managed) && targets.contains(where: \.installed) && waiting.isEmpty }
}

/// Puts `orches` and its skill on a computer, or takes them off, and says how that stands.
@MainActor
@Observable
final class RemoteOrchesSetup {
    enum State: Hashable {
        case reading, offline
        case known(RemoteOrchesStatus)
        /// Its Agents Anywhere is too old to know of it.
        case unsupported
        case failed(String)
    }

    private(set) var states: [String: State] = [:]
    private(set) var working: Set<String> = []
    private(set) var problems: [String: String] = [:]

    /// The computers it can be put on: the user's own, not ones shared with them.
    static func computers(_ store: RemoteStore) -> [RemoteDevice] { store.devices.filter { $0.owner == nil } }

    func read(_ device: RemoteDevice, store: RemoteStore) async {
        guard device.usable else { states[device.id] = .offline; return }
        if states[device.id] == nil || states[device.id] == .offline { states[device.id] = .reading }
        do {
            states[device.id] = .known(RemoteOrchesStatus(try await store.links.call(device.id, RemoteService.device, "get_orches_setup_status")))
            if !working.contains(device.id) { problems[device.id] = nil }
        } catch {
            let problem = RemoteError(error)
            guard problem.kind != .cancelled else { return }
            states[device.id] = problem.code == "method_not_found" ? .unsupported : .failed(problem.message)
        }
    }

    func install(_ id: String, store: RemoteStore) async {
        guard !working.contains(id), case .known(let status)? = states[id] else { return }
        working.insert(id)
        problems[id] = nil
        defer { working.remove(id) }
        do {
            if status.needsCommand {
                guard status.canInstall else { throw RemoteError(kind: .rejected, message: String(localized: "这台电脑上装不了编排命令。请把电脑上的 Agents Anywhere 更新到最新版本再试。")) }
                try take(await store.links.call(id, RemoteService.device, "install_orches_cli", timeout: .seconds(90)), for: id)
            }
            try take(await store.links.call(id, RemoteService.device, "install_orches_skills", timeout: .seconds(90)), for: id)
            RemoteStats.record("orches.install")
        } catch {
            RemoteStats.ended("orches.install", error)
            let problem = RemoteError(error)
            if problem.kind != .cancelled { problems[id] = problem.message }
        }
    }

    func uninstall(_ id: String, store: RemoteStore) async {
        guard working.insert(id).inserted else { return }
        problems[id] = nil
        defer { working.remove(id) }
        do {
            try take(await store.links.call(id, RemoteService.device, "uninstall_orches_cli", timeout: .seconds(60)), for: id)
            RemoteStats.record("orches.uninstall")
        } catch {
            let problem = RemoteError(error)
            if problem.kind != .cancelled { problems[id] = problem.message }
        }
    }

    private func take(_ value: JSON, for id: String) throws {
        if !value["status"].isNull { states[id] = .known(RemoteOrchesStatus(value["status"])) }
        if value["ok"].bool == false {
            throw RemoteError(kind: .rejected, message: value["error"].string ?? String(localized: "没有装上，请稍后再试"))
        }
    }
}

/// 编排: agents that hand work to each other, on one computer or across them. What it is good for,
/// what each computer needs for it, and where to start: an `@` in a message.
struct RemoteOrchesPage: View {
    @Environment(AppModel.self) private var app
    @State private var setup = RemoteOrchesSetup()

    private var devices: [RemoteDevice] { RemoteOrchesSetup.computers(app.remote) }
    private var waiting: [RemoteDevice] {
        devices.filter { if case .known(let status)? = setup.states[$0.id] { !status.ready && (status.canInstall && status.taken == nil || !status.needsCommand) } else { false } }
    }

    private struct Use: Identifiable {
        let symbol: String
        let title: LocalizedStringKey
        let detail: LocalizedStringKey
        let example: LocalizedStringKey
        var id: String { symbol }
    }

    private static let uses = [
        Use(symbol: "arrow.right.arrow.left", title: "接着另一个会话干", detail: "让智能体读完别的会话里做过什么，从那里接着做，不用你复述。", example: "「看一下 @修复登录 做到哪了，把剩下的做完」"),
        Use(symbol: "point.3.connected.trianglepath.dotted", title: "派活给别的智能体", detail: "一个智能体可以在别的电脑上开新会话，交代任务，等结果回来。", example: "「让 @Codex · 工作室 在那台电脑上跑一遍测试，把失败的告诉我」"),
        Use(symbol: "checkmark.bubble", title: "互相检查", detail: "写完以后请另一个智能体挑毛病，再改，来回几轮。", example: "「写完请 @Claude Code 审一遍，有道理的都改掉」"),
        Use(symbol: "folder.badge.gearshape", title: "用别的电脑上的文件", detail: "直接读另一台电脑里的文件和项目，不用先拷过来。", example: "「对照 @设计稿 那台电脑里的说明改这里」"),
    ]

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "point.3.filled.connected.trianglepath.dotted").font(.system(size: 34)).foregroundStyle(Palette.ink)
                    Text("让智能体互相配合").font(.title3.weight(.semibold))
                    Text("发消息时打 @，选一个会话、项目、智能体、电脑或文件，智能体就能找到它、读它、给它派活，跨电脑也行。")
                        .font(.subheadline).foregroundStyle(Palette.secondary).lineSpacing(2)
                }
                .padding(.vertical, 6)
            }
            .groupedRow()

            Section {
                if devices.isEmpty { Text("还没有连接电脑。").foregroundStyle(Palette.secondary) }
                ForEach(devices) { device in RemoteOrchesRow(device: device, setup: setup) }
                if waiting.count > 1 {
                    Button { Task { await installAll() } } label: { RemoteActionLabel(title: "全部安装", icon: "square.and.arrow.down.on.square") }
                        .disabled(!setup.working.isEmpty)
                }
            } header: { Text("在电脑上安装") } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("会在电脑上装一个叫 orches 的命令，并告诉电脑上的智能体怎么用它。装过的电脑之间可以互相配合，端到端加密的电脑只能配合它自己上面的会话和文件。")
                    if devices.contains(where: { if case .known(let status)? = setup.states[$0.id] { status.commandLine } else { false } }) {
                        Text("电脑上只装了命令行版、没有桌面应用时，要配合别的电脑，先在那台电脑的终端里运行一次 `orches login`。")
                    }
                }
            }
            .groupedRow()

            Section("可以用来") {
                ForEach(Self.uses) { use in
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: use.symbol).font(.title3).foregroundStyle(Palette.ink).frame(width: 28)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(use.title).font(.callout.weight(.medium)).foregroundStyle(Palette.ink)
                            Text(use.detail).font(.subheadline).foregroundStyle(Palette.secondary)
                            Text(use.example).font(.footnote).foregroundStyle(Palette.ink).fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(Palette.control, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .padding(.top, 2)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .groupedRow()

            Section {
                Button {
                    RemoteStats.record("orches.try")
                    app.remoteSessionRequest = RemoteSessionTarget()
                } label: { RemoteActionLabel(title: "新建会话试试", icon: "square.and.pencil") }
                    .disabled(!app.remote.devices.contains(where: \.usable))
            } footer: {
                Text("智能体派出去的活在别的会话里进行，会照常出现在会话列表里，也会照常用掉对应账号或模型的额度。")
            }
            .groupedRow()
        }
        .groupedList()
        .navigationTitle("编排")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: devices.map { "\($0.id)\($0.usable)" }) { await readAll() }
        .refreshable { await readAll() }
        .statsPage("remote-orches")
    }

    private func readAll() async {
        let store = app.remote, setup = setup
        await withTaskGroup(of: Void.self) { group in
            for device in devices { group.addTask { await setup.read(device, store: store) } }
        }
    }

    private func installAll() async {
        for device in waiting { await setup.install(device.id, store: app.remote) }
    }
}

/// One computer's line: how it stands, and the one thing to do about it.
private struct RemoteOrchesRow: View {
    let device: RemoteDevice
    let setup: RemoteOrchesSetup
    @Environment(AppModel.self) private var app
    @State private var removing = false

    var body: some View {
        let state = setup.states[device.id] ?? .reading
        HStack(spacing: 12) {
            Image(systemName: device.symbol).font(.title3).foregroundStyle(device.usable ? Palette.ink : Palette.faint).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name).font(.callout.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1)
                Text(setup.problems[device.id] ?? note(state)).font(.caption)
                    .foregroundStyle(setup.problems[device.id] == nil ? Palette.secondary : Palette.removed)
            }
            Spacer(minLength: 8)
            if setup.working.contains(device.id) { ProgressView() } else if case .known(let status) = state {
                if status.ready {
                    Menu {
                        Button { Task { await setup.install(device.id, store: app.remote) } } label: { Label("重新安装", systemImage: "arrow.clockwise") }
                        if status.managed { Button(role: .destructive) { removing = true } label: { Label("卸载", systemImage: "trash") } }
                    } label: { Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(Palette.ink).hitTarget(36) }
                        .accessibilityLabel("已安装，更多操作")
                } else if status.taken == nil ? status.canInstall || !status.needsCommand : !status.needsCommand {
                    Button(status.installed ? "更新" : "安装") { Haptics.tap(); Task { await setup.install(device.id, store: app.remote) } }
                        .buttonStyle(.capsule(.secondary, height: 34, fill: false))
                }
            }
        }
        .padding(.vertical, 4)
        .confirmationDialog(Text("从「\(device.name)」卸载？"), isPresented: $removing, titleVisibility: .visible) {
            Button("卸载", role: .destructive) { Task { await setup.uninstall(device.id, store: app.remote) } }
            Button("取消", role: .cancel) {}
        } message: { Text("这台电脑上的智能体就不能再访问别的会话和电脑。电脑上的会话和文件不受影响。") }
    }

    static func refused(_ path: String) -> String {
        String(localized: "电脑上的这个位置已经有同名的命令，不会去覆盖它：\(path)。在电脑上移走它再安装。")
    }

    private func note(_ state: RemoteOrchesSetup.State) -> String {
        switch state {
        case .reading: return String(localized: "正在读取…")
        case .offline: return RemoteDeviceText.status(device)
        case .unsupported: return String(localized: "电脑上的 Agents Anywhere 版本较旧，请先更新它")
        case .failed(let message): return message
        case .known(let status):
            if let taken = status.taken, status.needsCommand { return Self.refused(taken) }
            let names = status.targets.filter(\.installed).map(\.name)
            if status.ready {
                let said = String(localized: "可以用了：\(names.formatted(.list(type: .and)))")
                return status.needsNewShell ? said + String(localized: "。已经开着的终端要重开一个才认得") : said
            }
            if status.needsCommand, !status.canInstall { return String(localized: "这台电脑上装不了，请先更新电脑上的 Agents Anywhere") }
            if status.installed, !status.waiting.isEmpty { return String(localized: "还没给它们装上：\(status.waiting.map(\.name).formatted(.list(type: .and)))") }
            return status.installed ? String(localized: "有新版本") : String(localized: "还没有安装")
        }
    }
}
