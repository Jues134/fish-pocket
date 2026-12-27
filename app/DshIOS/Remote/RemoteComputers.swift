import SwiftUI

/// How a computer is reached and how things stand with it, in words.
@MainActor
enum RemoteDeviceText {
    static func route(_ device: RemoteDevice) -> String {
        let way = switch device.link {
        case .account: String(localized: "经账号的服务器")
        case .direct: String(localized: "直接连接")
        case .through(let host): String(localized: "经「\(host)」转接")
        }
        return device.encrypted ? String(localized: "\(way) · 端到端加密") : way
    }

    static func status(_ device: RemoteDevice) -> String {
        if device.encryptionOff { return String(localized: "端到端加密被关掉了") }
        if device.needsPairing, device.online { return String(localized: "在线 · 还没有配对") }
        if device.online { return String(localized: "在线") }
        return device.lastSeen.map { String(localized: "离线 · 上次在线 \(TimelineFormat.clock($0))") } ?? String(localized: "离线")
    }
}

/// A row that does something, in ink like its neighbours, and dimmed while it cannot: a colour of
/// its own keeps the system from showing that.
struct RemoteActionLabel: View {
    let title: LocalizedStringKey
    let icon: String
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Label(title, systemImage: icon).foregroundStyle(Palette.ink).opacity(enabled ? 1 : 0.35)
    }
}

/// The computers this phone reaches, the account they are on, and the ways to add one.
struct RemoteComputersList: View {
    @Environment(AppModel.self) private var app
    @Binding var connecting: RemoteConnecting?
    @State private var pairing: RemoteDevice?
    @State private var signingOut = false

    private var remote: RemoteStore { app.remote }

    var body: some View {
        List {
            if remote.outdated || remote.expired {
                Section {
                    RemoteSignInNote()
                    Button { connecting = .scan } label: { Label("重新登录", systemImage: "qrcode.viewfinder").foregroundStyle(Palette.ink) }
                }
                .groupedRow()
            }
            if let account = remote.account { accountSection(account) }

            Section {
                if remote.devices.isEmpty {
                    Text(remote.loaded ? "这个账号下还没有电脑。在电脑上安装 Agents Anywhere 3 并登录同一个账号，它会自动出现在这里。" : "正在读取…")
                        .font(.subheadline)
                        .foregroundStyle(Palette.secondary)
                }
                ForEach(remote.devices) { device in
                    NavigationLink { RemoteComputerPage(deviceId: device.id) } label: { row(device) }
                    if device.online, device.needsPairing {
                        Button { Haptics.tap(); pairing = device } label: { Label("和「\(device.name)」配对", systemImage: "lock.iphone").foregroundStyle(Palette.ink) }
                    }
                }
            } header: {
                Text("电脑")
            }
            .groupedRow()

            Section {
                Button { app.remoteSessionRequest = RemoteSessionTarget() } label: {
                    RemoteActionLabel(title: "在电脑上新建会话", icon: "square.and.pencil")
                }
                .disabled(!remote.devices.contains(where: \.usable))
                NavigationLink { RemoteOrchesPage() } label: { RemoteActionLabel(title: "编排", icon: "point.3.connected.trianglepath.dotted") }
                if remote.account != nil {
                    if remote.driveOffered { NavigationLink { RemoteDrivePage() } label: { RemoteActionLabel(title: "云盘", icon: "externaldrive") } }
                    NavigationLink { RemoteServicesPage(deviceId: nil) } label: { RemoteActionLabel(title: "模型服务", icon: "cpu") }
                }
            }
            .groupedRow()

            RemoteHostRow()

            Section {
                Button { connecting = .scan } label: { Label("扫码连接", systemImage: "qrcode.viewfinder").foregroundStyle(Palette.ink) }
                Button { connecting = .address } label: { Label("直接连接电脑", systemImage: "wifi").foregroundStyle(Palette.ink) }
                if remote.account == nil {
                    Button { connecting = .cloud } label: { Label("登录 Agents Anywhere 账号", systemImage: "person.crop.circle").foregroundStyle(Palette.ink) }
                    Button { connecting = .server } label: { Label("登录自己部署的服务器", systemImage: "server.rack").foregroundStyle(Palette.ink) }
                } else {
                    Button { connecting = .share } label: { Label("接受别人的共享", systemImage: "person.2").foregroundStyle(Palette.ink) }
                }
            } header: {
                Text("添加电脑")
            } footer: {
                Text("电脑上的 Agents Anywhere 要 3.0 或更新的版本，2.0 连不上，请先升级。同一个账号下的电脑会自动出现。在同一个网络里，也可以不用账号直接连接。")
            }
            .groupedRow()

            Section {
                RemoteLinkRow(title: "下载 Agents Anywhere 桌面应用", icon: "arrow.down.circle", exit: .download, from: "computers")
                RemoteLinkRow(title: "Agents Anywhere 的 iOS App", icon: "arrow.up.forward.app", exit: .app, from: "computers")
                RemoteLinkRow(title: "开源仓库", icon: "chevron.left.forwardslash.chevron.right", exit: .repository, from: "computers")
            } footer: {
                Text("远程控制通过开源项目 Agents Anywhere 实现。会话保存在电脑上，服务器不保存会话内容。")
            }
            .groupedRow()

            if remote.account != nil {
                Section {
                    Button(role: .destructive) { signingOut = true } label: { Text("退出登录") }
                        // On the button, not the list: on iPad the dialog is a popover that points at what it is attached to.
                        .confirmationDialog("退出 Agents Anywhere？", isPresented: $signingOut, titleVisibility: .visible) {
                            Button("退出登录", role: .destructive) { remote.signOut() }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("账号里的电脑和它们的会话不再显示在这里，加密的电脑下次要重新配对。直接连接的电脑保留，电脑上的一切保持原样。")
                        }
                }
                .groupedRow()
            }
        }
        .groupedList()
        .refreshable { await remote.refresh() }
        .sheet(item: $pairing) { RemotePairingSheet(device: $0) }
    }

    private func accountSection(_ account: RemoteCredentials) -> some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle").font(.title2).foregroundStyle(Palette.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.name).font(.callout.weight(.medium)).foregroundStyle(Palette.ink)
                    Text(account.server.host ?? "").font(.caption).foregroundStyle(Palette.secondary)
                }
                Spacer(minLength: 8)
                if !remote.connected {
                    Text(remote.loaded ? "未连接" : "连接中").font(.caption).foregroundStyle(Palette.waiting)
                }
            }
            if let problem = remote.problem, !remote.connected {
                Label(problem, systemImage: "wifi.exclamationmark").font(.footnote).foregroundStyle(Palette.secondary)
            }
        }
        .groupedRow()
    }

    private func row(_ device: RemoteDevice) -> some View {
        let count = remote.listed().count { $0.deviceId == device.id }
        return HStack(spacing: 12) {
            Image(systemName: device.symbol).font(.title3).foregroundStyle(device.online ? Palette.ink : Palette.faint).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.name).font(.callout.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1)
                    if device.encrypted { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(Palette.secondary).accessibilityLabel("端到端加密") }
                    if let mark = mark(device) { Text(mark).font(.caption2).foregroundStyle(Palette.secondary).lineLimit(1) }
                }
                HStack(spacing: 6) {
                    if device.usable { StatusDot(state: .running) } else if device.online || device.encryptionOff { StatusDot(state: .waiting) }
                    Text(count > 0 ? String(localized: "\(RemoteDeviceText.status(device)) · \(count) 个会话") : RemoteDeviceText.status(device))
                        .font(.caption).foregroundStyle(Palette.secondary)
                }
                if let trouble = remote.troubles[device.id] {
                    Text(trouble).font(.caption).foregroundStyle(Palette.waiting).lineLimit(2)
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// Where it differs from an ordinary computer of the account.
    private func mark(_ device: RemoteDevice) -> String? {
        if let owner = device.owner { return String(localized: "\(owner) 共享") }
        return switch device.link {
        case .account: nil
        case .direct: String(localized: "直连")
        case .through(let host): String(localized: "经 \(host)")
        }
    }
}

/// A computer's settings, behind the button on its page: how it is connected, its model services,
/// sharing it, its name, and removing it.
struct RemoteComputerSettingsPage: View {
    let deviceId: String
    @Environment(AppModel.self) private var app
    @State private var renaming = false
    @State private var name = ""
    @State private var removing = false
    @State private var accepting = false
    @State private var sheet: Sheet?
    @State private var address: RemoteEndpoint?
    @State private var gone = false


    private enum Sheet: Identifiable {
        case pairing(RemoteDevice), address
        var id: String {
            switch self {
            case .pairing: "pairing"
            case .address: "address"
            }
        }
    }

    private var remote: RemoteStore { app.remote }

    var body: some View {
        List {
            if let device = remote.device(deviceId) {
                about(device)
                services(device)
                changes(device)
            }
        }
        .groupedList()
        .navigationTitle("电脑设置")
        .navigationBarTitleDisplayMode(.inline)
        .steadyBar()
        .refreshable { await remote.refresh() }
        .task(id: remote.device(deviceId)?.usable) {
            guard remote.device(deviceId)?.usable == true else { return }
            address = await remote.links.address(of: deviceId)
        }
        .onChange(of: remote.device(deviceId) == nil) { _, isGone in if isGone { gone = true } }
        .dismisses(when: gone)
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .pairing(let device): RemotePairingSheet(device: device)
            case .address: RemoteAddressSheet()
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
    }

    @ViewBuilder
    private func about(_ device: RemoteDevice) -> some View {
        Section {
            LabeledContent("状态") {
                HStack(spacing: 6) {
                    if device.usable { StatusDot(state: .running) }
                    Text(RemoteDeviceText.status(device))
                }
            }
            LabeledContent("连接", value: RemoteDeviceText.route(device))
            if device.link == .direct, let address { LabeledContent("地址", value: address.label) }
            if let owner = device.owner { LabeledContent("共享者", value: owner) }
            if let version = device.version, !version.isEmpty { LabeledContent("Agents Anywhere 版本", value: version) }
            if let trouble = remote.troubles[deviceId] {
                Label(trouble, systemImage: "wifi.exclamationmark").font(.footnote).foregroundStyle(Palette.secondary)
                if device.link == .direct { Button("重新连接或配对") { sheet = .address }.foregroundStyle(Palette.ink) }
            }
        }
        .groupedRow()

        if device.encryptionOff {
            Section {
                Button("不加密也继续连接") { accepting = true }
                    .foregroundStyle(Palette.ink)
                    .confirmationDialog("不加密也继续连接？", isPresented: $accepting, titleVisibility: .visible) {
                        Button("继续连接") { remote.acceptUnencrypted(deviceId) }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("之后经过服务器的内容不再端到端加密。只有你自己在电脑上关掉了加密时才这样做。")
                    }
            } footer: {
                Text("这台电脑以前用端到端加密和这部手机配对，现在服务器说它没有加密。如果不是你在电脑上关掉的，不要继续。")
            }
            .groupedRow()
        } else if device.needsPairing {
            Section {
                Button { Haptics.tap(); sheet = .pairing(device) } label: { RemoteActionLabel(title: "和这部手机配对", icon: "lock.iphone") }
                    .disabled(!device.online)
            } footer: {
                Text("这台电脑开了端到端加密，内容只有电脑和配对过的设备能看到，服务器也看不到。配对一次就行。")
            }
            .groupedRow()
        }
    }

    @ViewBuilder
    private func services(_ device: RemoteDevice) -> some View {
        if device.owner == nil {
            Section {
                NavigationLink { RemoteServicesPage(deviceId: deviceId) } label: { RemoteActionLabel(title: "模型服务", icon: "cpu") }
                    .disabled(!device.usable)
            } footer: {
                Text("智能体可以用的模型服务，存在这台电脑上。")
            }
            .groupedRow()
        }
    }

    @ViewBuilder
    private func changes(_ device: RemoteDevice) -> some View {
        Section {
            if device.owner == nil, device.link == .account {
                NavigationLink { RemoteSharePage(deviceId: deviceId) } label: { RemoteActionLabel(title: "共享给别人", icon: "person.2") }
            }
            if device.owner == nil {
                Button { name = device.name; renaming = true } label: { RemoteActionLabel(title: "重命名", icon: "pencil") }
                    .disabled(device.link != .account && !device.usable)
            }
            if removable(device) {
                Button(role: .destructive) { removing = true } label: { Text(device.owner == nil ? "移除电脑" : "退出共享") }
                    .confirmationDialog(Text("移除「\(device.name)」？"), isPresented: $removing, titleVisibility: .visible) {
                        Button(device.owner == nil ? "移除电脑" : "退出共享", role: .destructive) {
                            Task { if let failure = await remote.remove(device: deviceId) { app.showToast(failure, tone: .warning) } }
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text(consequence(device))
                    }
            }
        } footer: {
            if case .through(let host) = device.link { Text("这台电脑是经「\(host)」连上的，要移除请在那台电脑上操作。") }
        }
        .groupedRow()
    }

    private func removable(_ device: RemoteDevice) -> Bool { if case .through = device.link { false } else { true } }

    private func consequence(_ device: RemoteDevice) -> LocalizedStringKey {
        if device.owner != nil { return "这台电脑不再显示在这里，要再用得请对方重新共享。" }
        if device.link == .direct { return "这部手机不再连接它，它的会话不再显示。电脑上的一切保持原样，要再用重新连接一次就行。" }
        return "这台电脑会从账号里移除，它的会话不再显示。电脑上的文件和智能体自己的记录不受影响；要再用得在电脑上重新登录。"
    }
}
