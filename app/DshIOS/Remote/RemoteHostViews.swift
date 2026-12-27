import SwiftUI

/// The way to 让电脑控制这台设备 from the remote control page, with how it stands.
struct RemoteHostRow: View {
    @State private var host = RemoteHost.shared

    var body: some View {
        Section {
            NavigationLink { RemoteHostPage() } label: {
                HStack(spacing: 8) {
                    RemoteActionLabel(title: "让电脑控制这台设备", icon: "iphone.radiowaves.left.and.right")
                    Spacer(minLength: 8)
                    Text(RemoteHostText.short(host)).font(.subheadline).foregroundStyle(Palette.secondary).lineLimit(1)
                }
            }
        }
        .groupedRow()
    }
}

@MainActor
enum RemoteHostText {
    /// In a word, beside a row.
    static func short(_ host: RemoteHost) -> String {
        guard host.record?.on == true else { return String(localized: "未开启") }
        if host.paused || host.resting { return String(localized: "已暂停") }
        return switch host.status {
        case .online: String(localized: "在线")
        case .off, .connecting: String(localized: "连接中")
        case .waiting, .stopped: String(localized: "连不上")
        }
    }

    /// Why it is not connected.
    static func reason(_ host: RemoteHost) -> String? {
        if host.paused { return String(localized: "未成年人模式下已暂停，监护人输入密码后可以重新打开。") }
        if host.resting { return String(localized: "未成年人模式下现在不能使用，可以用的时候会自动连上。") }
        guard let trouble = host.trouble else { return nil }
        return switch trouble {
        case .offline: String(localized: "暂时连不到服务器，恢复后会自动连上。")
        case .server: String(localized: "服务器暂时没有回应，会自动重试。")
        case .strange: String(localized: "现在的网络连不到服务器，会自动重试。")
        case .incompatible: String(localized: "暂时连不上，可能要更新 App。")
        case .internal: host.status == .stopped ? String(localized: "出了点问题，已经停下。关掉再打开试试。") : String(localized: "出了点问题，正在重试。")
        case .signedOut: nil
        }
    }
}

/// 让电脑控制这台设备: the switch, how it stands, the computers let in, and taking the phone off the account.
struct RemoteHostPage: View {
    @Environment(AppModel.self) private var app
    @State private var host = RemoteHost.shared
    @State private var connecting: RemoteConnecting?
    @State private var naming = false
    @State private var name = ""
    @State private var removing = false

    private var remote: RemoteStore { app.remote }

    var body: some View {
        List {
            if remote.account == nil, host.record == nil { signIn } else { control }
            if host.record != nil {
                computers
                phone
            }
        }
        .groupedList()
        .navigationTitle("让电脑控制这台设备")
        .navigationBarTitleDisplayMode(.inline)
        .statsPage("remote-host")
        .sheet(item: $connecting) { $0.sheet }
        .alert("在电脑上的名字", isPresented: $naming) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let next = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !next.isEmpty else { return }
                Task { if let failure = await host.rename(String(next.prefix(60)), with: remote) { app.showToast(failure, tone: .warning) } }
            }
            .alertActionDisabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    /// It goes through the user's own account of Agents Anywhere, which has to be there first.
    private var signIn: some View {
        Section {
            Button { connecting = .scan } label: { Label("扫码连接", systemImage: "qrcode.viewfinder").foregroundStyle(Palette.ink) }
            Button { connecting = .cloud } label: { Label("登录 Agents Anywhere 账号", systemImage: "person.crop.circle").foregroundStyle(Palette.ink) }
            Button { connecting = .server } label: { Label("登录自己部署的服务器", systemImage: "server.rack").foregroundStyle(Palette.ink) }
        } header: {
            Text("先登录账号")
        } footer: {
            Text("这台设备和电脑登录同一个 Agents Anywhere 账号，电脑上才看得到它。")
        }
        .groupedRow()
    }

    private var control: some View {
        Section {
            HStack {
                Text("让电脑控制这台设备").foregroundStyle(Palette.ink).accessibilityHidden(true)
                Spacer(minLength: 12)
                if host.busy { ProgressView() } else { AppSwitch(isOn: Binding(get: { host.on }, set: turn), label: Text("让电脑控制这台设备")) }
            }
            if host.takenOff {
                Label("这台设备已经从账号里移除，重新打开就会再加进去。", systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(Palette.secondary)
            } else if host.record?.on == true {
                LabeledContent("状态") {
                    HStack(spacing: 6) {
                        StatusDot(state: host.online ? .running : .waiting)
                        Text(RemoteHostText.short(host))
                    }
                }
                if let reason = RemoteHostText.reason(host) {
                    Label(reason, systemImage: "wifi.exclamationmark").font(.footnote).foregroundStyle(Palette.secondary)
                }
            }
        } footer: {
            Text("在电脑上的 Agents Anywhere 里查看和操作这台设备的会话，内容端到端加密。App 被系统挂起后，电脑上会显示离线。")
        }
        .groupedRow()
    }

    private func turn(_ on: Bool) {
        Haptics.tap()
        guard on else { host.turnOff(); return }
        Task { if let failure = await host.turnOn(with: remote) { app.showToast(failure, tone: .warning) } }
    }

    private var computers: some View {
        Section {
            if host.computers.isEmpty {
                Text("在电脑上的 Agents Anywhere 里选这台设备，点配对，再到这里确认。").font(.subheadline).foregroundStyle(Palette.secondary)
            }
            ForEach(host.computers) { computer in
                HStack(spacing: 12) {
                    Image(systemName: computer.platform == "ios" ? "iphone" : "laptopcomputer").font(.title3).foregroundStyle(Palette.ink).frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(computer.label).font(.callout.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1)
                        HStack(spacing: 6) {
                            if host.connected.contains(computer.key) { StatusDot(state: .running) }
                            Text(line(computer)).font(.caption).foregroundStyle(Palette.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    Menu {
                        Button("移除", systemImage: "trash", role: .destructive) { host.revoke(computer) }
                    } label: {
                        Image(systemName: "ellipsis").foregroundStyle(Palette.secondary).frame(width: 32, height: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多")
                }
                .padding(.vertical, 2)
                .swipeActions { Button("移除") { host.revoke(computer) }.tint(Palette.swipeDestructive) }
            }
        } header: {
            Text("可以控制的电脑")
        } footer: {
            if !host.computers.isEmpty { Text("移除后立即断开，再连接要重新配对。") }
        }
        .groupedRow()
    }

    private func line(_ computer: RemoteHost.Computer) -> String {
        if host.connected.contains(computer.key) { return String(localized: "正在使用") }
        guard let date = RemoteTime.date(.string(computer.pairedAt)) else { return String(localized: "已配对") }
        return String(localized: "\(date.formatted(date: .abbreviated, time: .omitted)) 配对")
    }

    private var phone: some View {
        Section {
            Button { name = host.record?.name ?? ""; naming = true } label: {
                LabeledContent { Text(host.record?.name ?? "") } label: { Text("在电脑上的名字").foregroundStyle(Palette.ink) }
            }
            .disabled(remote.account == nil)
            Button(role: .destructive) { removing = true } label: { Text("从账号里移除这台设备") }
                .confirmationDialog("从账号里移除这台设备？", isPresented: $removing, titleVisibility: .visible) {
                    Button("移除", role: .destructive) {
                        Task { if let failure = await host.remove(with: remote) { app.showToast(failure, tone: .warning) } }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("电脑上不再显示这台设备，配对过的电脑要重新配对。这里的会话不受影响。")
                }
        } footer: {
            Text("它占账号的一个设备名额。Bot 和群聊不会出现在电脑上。")
        }
        .groupedRow()
    }
}

/// A computer asks to be let in: said wherever the user is in the app, as the call comes from
/// the computer they sit at. First whether to go on at all, then whether both screens show the same
/// code. Put away, it is a no.
struct RemoteHostPairingSheet: View {
    @State private var host = RemoteHost.shared
    @State private var answering = false
    fileprivate let shown: Shown

    @MainActor
    final class Shown {
        weak var controller: UIViewController?
        /// Put away by the app, the pairing being over: nothing is left to answer.
        var over = false
    }

    @MainActor private static var current: Shown?

    static func present() {
        guard current?.controller == nil, let top = CallCenter.shared.presentedPage ?? Wellbeing.topController() else { return }
        let shown = Shown()
        let controller = UIHostingController(rootView: RemoteHostPairingSheet(shown: shown).inkTint())
        controller.view.backgroundColor = UIColor(Palette.background)
        controller.modalPresentationStyle = .formSheet
        controller.sheetPresentationController?.detents = [.medium(), .large()]
        controller.sheetPresentationController?.preferredCornerRadius = 36
        shown.controller = controller
        current = shown
        Haptics.tap()
        top.present(controller, animated: true)
    }

    static func dismiss() {
        guard let shown = current else { return }
        current = nil
        shown.over = true
        shown.controller?.dismiss(animated: true)
    }

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            if let pairing = host.pairing { step(pairing) }
            Spacer(minLength: 0)
            if let pairing = host.pairing { actions(pairing) }
        }
        .padding(EdgeInsets(top: 24, leading: 24, bottom: 16, trailing: 24))
        .frame(maxWidth: 480, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
        .background(Palette.background)
        .animation(.default, value: host.pairing)
        .onDisappear {
            guard !shown.over, let pairing = host.pairing else { return }
            Task { _ = await host.answer(pairing, "reject") }
        }
    }

    @ViewBuilder
    private func step(_ pairing: RemoteHost.Pairing) -> some View {
        switch pairing.step {
        case .asked:
            Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 40)).foregroundStyle(Palette.ink)
            title("允许「\(pairing.label)」控制这台设备吗？")
            note("允许后，它能看到并操作这里的会话。不是你自己的设备，就不要允许。")
        case .waiting:
            ProgressView().controlSize(.large)
            title("正在和「\(pairing.label)」核对")
            note("两边会显示同一个安全码。")
        case .compare:
            title("安全码和电脑上的一样吗？")
            RemoteSafetyCode(text: pairing.code ?? "")
            note("两边的安全码一模一样，才说明中间没有别人。不一样就不要继续。")
        }
    }

    @ViewBuilder
    private func actions(_ pairing: RemoteHost.Pairing) -> some View {
        HStack(spacing: 10) {
            switch pairing.step {
            case .asked:
                Button("不允许") { answer(pairing, "reject") }.buttonStyle(.capsule(.secondary))
                Button("允许") { answer(pairing, "allow") }.buttonStyle(.capsule())
            case .waiting:
                Button("取消") { answer(pairing, "reject") }.buttonStyle(.capsule(.secondary))
            case .compare:
                Button("不一样") { answer(pairing, "reject") }.buttonStyle(.capsule(.secondary))
                Button("安全码一致") { answer(pairing, "approve") }.buttonStyle(.capsule())
            }
        }
        .disabled(answering)
    }

    private func answer(_ pairing: RemoteHost.Pairing, _ decision: String) {
        answering = true
        Haptics.tap()
        Task {
            let done = await host.answer(pairing, decision)
            answering = false
            if done, decision == "approve" { Haptics.success() } else if !done { Haptics.error() }
        }
    }

    private func title(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.title3.weight(.semibold)).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.subheadline).foregroundStyle(Palette.secondary).multilineTextAlignment(.center).lineSpacing(2)
    }
}
