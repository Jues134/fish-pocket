import SwiftUI

/// The computer to pair with.
enum RemotePairingTarget: Hashable, Identifiable {
    /// One of the account's.
    case account(RemoteDevice)
    /// One found at its own address.
    case direct(RemoteDirectComputer, RemoteEndpoint)

    var id: String {
        switch self {
        case .account(let device): device.id
        case .direct(let computer, _): computer.id
        }
    }

    var name: String {
        switch self {
        case .account(let device): device.name
        case .direct(let computer, _): computer.name
        }
    }
}

/// The eight characters both screens show.
struct RemoteSafetyCode: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 38, weight: .semibold, design: .monospaced))
            .minimumScaleFactor(0.6)
            .lineLimit(1)
            .foregroundStyle(Palette.ink)
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
            .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding(.vertical, 6)
            // Read out character by character: it is compared with another screen.
            .accessibilityLabel(Text(text.map(String.init).joined(separator: " ")))
    }
}

/// Pairing this phone with an encrypted computer: someone at the computer allows it, then the
/// same eight characters have to show on both screens. Only a code that matches proves that
/// nobody, the server included, sits in between.
struct RemotePairingView: View {
    let target: RemotePairingTarget
    let done: () -> Void
    @Environment(AppModel.self) private var app
    @State private var step = Step.asking
    /// Counts the tries: each has a code of its own.
    @State private var attempt = 0

    private enum Step: Hashable {
        case asking, compare(RemotePairingOffer), finishing(RemotePairingOffer), failed(String)
    }

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            switch step {
            case .asking:
                ProgressView().controlSize(.large)
                title("请在电脑上允许配对")
                note("「\(target.name)」开了端到端加密。在电脑上的 Agents Anywhere 里会出现「\(RemoteIdentity.label)」的配对请求，点允许。")
            case .compare(let offer):
                title("安全码和电脑上的一样吗？")
                code(offer.code)
                note("两边的安全码一模一样，才说明中间没有别人。不一样就不要继续。")
            case .finishing(let offer):
                code(offer.code)
                ProgressView()
                title("请在电脑上也点确认")
                note("在电脑上点「安全码一致，允许连接」，这里会自动完成。")
            case .failed(let message):
                Image(systemName: "lock.slash").font(.system(size: 40)).foregroundStyle(Palette.secondary)
                title("没有配对成功")
                Text(message).font(.subheadline).foregroundStyle(Palette.secondary).multilineTextAlignment(.center).lineSpacing(2)
            }
            Spacer(minLength: 0)
            actions
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 8)
        .frame(maxWidth: 480, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
        .task(id: attempt) { await ask() }
        .task(id: step) { if case .finishing(let offer) = step { await finish(offer) } }
    }

    private func title(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.title3.weight(.semibold)).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.subheadline).foregroundStyle(Palette.secondary).multilineTextAlignment(.center).lineSpacing(2)
    }

    private func code(_ text: String) -> some View { RemoteSafetyCode(text: text) }

    @ViewBuilder
    private var actions: some View {
        switch step {
        case .asking, .finishing: Color.clear.frame(height: 52)
        case .compare(let offer):
            HStack(spacing: 10) {
                Button("不一样") {
                    Haptics.error()
                    step = .failed(String(localized: "安全码对不上，没有配对。请换一个网络再试；还是对不上，就不要用这台服务器连接。"))
                }
                .buttonStyle(.capsule(.secondary))
                Button("安全码一致") { Haptics.tap(); step = .finishing(offer) }.buttonStyle(.capsule())
            }
        case .failed:
            Button("重新配对") { step = .asking; attempt += 1 }.buttonStyle(.capsule())
        }
    }

    /// A computer of the account, or one at its own address.
    private var way: String { if case .account = target { "account" } else { "direct" } }

    private func ask() async {
        do {
            let offer = try await app.remote.requestPairing(target)
            guard !Task.isCancelled else { return }
            Haptics.success()
            step = .compare(offer)
        } catch { fail(error) }
    }

    private func finish(_ offer: RemotePairingOffer) async {
        do {
            try await app.remote.finishPairing(offer)
            RemoteStats.record("pair", ["way": .string(way)])
            guard !Task.isCancelled else { return }
            Haptics.success()
            app.showToast(String(localized: "已和「\(target.name)」配对"), tone: .success)
            done()
        } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        let problem = RemoteError(error)
        guard problem.kind != .cancelled, !Task.isCancelled else { return }
        RemoteStats.ended("pair", error, ["way": .string(way)])
        Haptics.error()
        step = .failed(problem.message)
    }
}

/// The pairing on its own, for a computer of the account.
struct RemotePairingSheet: View {
    let device: RemoteDevice
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            RemotePairingView(target: .account(device)) { dismiss() }
                .background(Palette.background)
                .navigationTitle("配对电脑")
                .navigationBarTitleDisplayMode(.inline)
                .closeButton(dismiss)
        }
        .inkTint()
    }
}

/// Connects a computer at its own address, with no account: the address typed in, or the link its
/// own page offers to copy. Then the two are paired.
struct RemoteAddressSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var busy = false
    /// The nearby computer being connected to.
    @State private var connecting: String?
    @State private var failure: String?
    @State private var found: Found?
    @FocusState private var typing: Bool
    @State private var nearby = RemoteNearby()

    private struct Found: Hashable { let computer: RemoteDirectComputer; let endpoint: RemoteEndpoint }

    private var entry: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { RemoteDirectCode(scanned: entry) != nil || RemoteEndpoint(typed: entry) != nil }

    var body: some View {
        NavigationStack {
            Group {
                if let found {
                    RemotePairingView(target: .direct(found.computer, found.endpoint)) { dismiss() }.background(Palette.background)
                } else { form }
            }
            .navigationTitle("直接连接电脑")
            .navigationBarTitleDisplayMode(.inline)
            .steadyBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                if found == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        if busy { ProgressView() } else { Button("连接", action: connect).disabled(!valid) }
                    }
                }
            }
        }
        .inkTint()
        .interactiveDismissDisabled(busy)
        .onAppear { nearby.start() }
        .onDisappear { nearby.stop() }
    }

    /// Those connected already are in the list of computers.
    private var offered: [RemoteNearby.Computer] {
        nearby.computers.filter { computer in !app.remote.directs.contains { $0.id == computer.deviceId } }
    }

    private var form: some View {
        List {
            Section {
                ForEach(offered) { computer in
                    Button { connect(computer) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: RemoteDevice.symbol(for: computer.platform ?? "")).font(.title3).foregroundStyle(Palette.ink).frame(width: 28)
                            Text(computer.name).foregroundStyle(Palette.ink).lineLimit(1)
                            Spacer(minLength: 8)
                            if connecting == computer.id { ProgressView() } else { Text("连接").font(.subheadline).foregroundStyle(Palette.secondary) }
                        }
                        .contentShape(Rectangle())
                    }
                    .disabled(busy)
                }
                if offered.isEmpty {
                    if nearby.denied {
                        Text("没有访问本地网络的权限。到系统设置里打开 Fish Pocket 的「本地网络」，或者在下面填地址。").font(.subheadline).foregroundStyle(Palette.secondary)
                    } else {
                        HStack(spacing: 10) { ProgressView().controlSize(.small); Text("正在找同一个网络里的电脑…").font(.subheadline).foregroundStyle(Palette.secondary) }
                    }
                }
            } header: { Text("附近的电脑") }
            .groupedRow()
            Section {
                TextField("电脑的地址", text: $address, prompt: Text(verbatim: "192.168.1.20"))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($typing)
                    .onSubmit { if valid, !busy { connect() } }
            } footer: {
                if let failure { Text(failure).foregroundStyle(Palette.removed) } else {
                    Text("填电脑的局域网地址或 Tailscale 地址，也可以粘贴电脑上复制的连接链接。端口不是 17420 时写在地址后面，用冒号隔开。")
                }
            }
            .groupedRow()
            Section {
                RemoteStepRow(number: 1, title: "在电脑上打开「设备设置 → 本地直连」", detail: "在 Agents Anywhere 里，需要 3.0 或更新的版本。")
                RemoteStepRow(number: 2, title: "打开「允许局域网连接」", detail: "下面会列出这台电脑的地址，还有一个二维码。")
                RemoteStepRow(number: 3, title: "在这里填地址，或者扫那个二维码", detail: "直接连接全程加密，不经过任何服务器，也不用登录。")
            } header: {
                Text("在电脑上")
            }
            .groupedRow()
        }
        .groupedList()
    }

    /// Found by itself: where it is comes from the system, and who it is from the code both screens show.
    private func connect(_ computer: RemoteNearby.Computer) {
        typing = false
        busy = true
        connecting = computer.id
        failure = nil
        Task {
            defer { busy = false; connecting = nil }
            do {
                guard let endpoint = await RemoteNearby.address(of: computer) else {
                    throw RemoteError(kind: .offline, message: String(localized: "连不上「\(computer.name)」，看看手机和它是不是在同一个网络里"))
                }
                let next = try await app.remote.find(endpoint)
                found = Found(computer: next.computer, endpoint: next.endpoint)
                RemoteStats.record("nearby")
            } catch {
                RemoteStats.ended("nearby", error)
                let problem = RemoteError(error)
                guard problem.kind != .cancelled else { return }
                Haptics.error()
                failure = problem.message
            }
        }
    }

    private func connect() {
        busy = true
        failure = nil
        Task {
            defer { busy = false }
            do {
                if let code = RemoteDirectCode(scanned: entry) {
                    guard let next = try await app.remote.connect(code) else {
                        Haptics.success()
                        dismiss()
                        return
                    }
                    found = Found(computer: next.computer, endpoint: next.endpoint)
                } else if let endpoint = RemoteEndpoint(typed: entry) {
                    let next = try await app.remote.find(endpoint)
                    found = Found(computer: next.computer, endpoint: next.endpoint)
                }
                typing = false
            } catch {
                let problem = RemoteError(error)
                guard problem.kind != .cancelled else { return }
                Haptics.error()
                failure = problem.message
            }
        }
    }
}

/// A numbered line of how something is set up.
struct RemoteStepRow<Action: View>: View {
    let number: Int
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    @ViewBuilder var action: Action

    init(number: Int, title: LocalizedStringKey, detail: LocalizedStringKey, @ViewBuilder action: () -> Action = { EmptyView() }) {
        self.number = number
        self.title = title
        self.detail = detail
        self.action = action()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: "\(number)").font(.footnote.weight(.semibold).monospacedDigit()).foregroundStyle(Palette.onInk)
                .frame(width: 22, height: 22).background(Palette.ink, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(Palette.ink)
                Text(detail).font(.footnote).foregroundStyle(Palette.secondary)
                action
            }
        }
        .padding(.vertical, 2)
        // Every step's separator starts at its number, whatever the step holds.
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }
}
