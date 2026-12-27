import SafariServices
import SwiftUI

/// 远程控制: before anything is connected, what it is and how to connect; after, the computers.
/// It is a page of 探索 and the sheet other places open.
struct RemoteControlPage: View {
    @Environment(AppModel.self) private var app
    @State private var connecting: RemoteConnecting?

    var body: some View { statsBody.statsPage("remote") }

    private var statsBody: some View {
        // The sheet hangs on the stack, not on what is in it: connecting the first computer swaps
        // one page for the other, and a sheet that hung on the page would lose who closes it.
        ZStack {
            if app.remote.signedIn { RemoteComputersList(connecting: $connecting) } else { RemoteWelcomePage(connecting: $connecting) }
        }
        .navigationTitle("远程控制")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $connecting) { $0.sheet }
        .onChange(of: connecting) { _, way in if let way { RemoteStats.record("connect.start", ["way": .string(way.rawValue)]) } }
        #if DEBUG
        // Opens the scanner with the text it is to have read (`RemoteScanSheet`).
        .onAppear { if RemoteScanSheet.held != nil, !Self.scanned { Self.scanned = true; connecting = .scan } }
        #endif
    }

    #if DEBUG
    private static var scanned = false
    #endif
}

/// The ways to connect, each a sheet of its own.
enum RemoteConnecting: String, Identifiable {
    case scan, cloud, server, address, share
    var id: String { rawValue }

    @ViewBuilder var sheet: some View {
        switch self {
        case .scan: RemoteScanSheet()
        case .cloud: RemoteSignInSheet(cloud: true)
        case .server: RemoteSignInSheet(cloud: false)
        case .address: RemoteAddressSheet()
        case .share: RemoteShareAcceptSheet()
        }
    }
}

/// What remote control does, what it needs on the computer, and the ways to connect.
private struct RemoteWelcomePage: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL
    @Binding var connecting: RemoteConnecting?

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 34)).foregroundStyle(Palette.ink)
                    Text("在手机上管电脑里的智能体").font(.title3.weight(.semibold))
                    Text("电脑上的 Codex、Claude Code 和 DeepSeek Harness 在干什么，这里都能看到：跟进进度、接着聊、回应审批和提问、随时打断。")
                        .font(.subheadline)
                        .foregroundStyle(Palette.secondary)
                        .lineSpacing(2)
                }
                .padding(.vertical, 6)
                RemoteSignInNote()
            }
            .groupedRow()

            Section {
                RemoteStepRow(number: 1, title: "在电脑上安装 Agents Anywhere 3 并登录", detail: "要 3.0 或更新的版本，2.0 连不上，装着 2.0 的请先升级。它是开源的桌面应用，负责把电脑上的智能体接过来。") {
                    // What step 1 installs: its download sits in the step, not as a row after step 3.
                    Button {
                        RemoteExit.download.count(from: "welcome-step")
                        openURL(RemoteStore.Links.download)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.circle")
                            Text("下载 Agents Anywhere")
                        }
                    }
                    .buttonStyle(.capsule(.secondary, height: 34, fill: false))
                    .padding(.top, 6)
                }
                RemoteStepRow(number: 2, title: "点它侧边栏里的「手机连接」", detail: "电脑上会显示一个二维码。")
                RemoteStepRow(number: 3, title: "回到这里扫码", detail: "在电脑上确认后就连上了。")
            } header: {
                Text("怎么连接")
            }
            .groupedRow()

            Section {
                Button { Haptics.tap(); connecting = .scan } label: {
                    Label("扫码连接", systemImage: "qrcode.viewfinder").font(.callout.weight(.semibold)).foregroundStyle(Palette.ink)
                }
                row("在浏览器里登录账号", "person.crop.circle", .cloud)
                row("登录自己部署的服务器", "server.rack", .server)
                row("不用账号，直接连接电脑", "wifi", .address)
            } footer: {
                Text("远程控制通过开源项目 Agents Anywhere 实现。会话保存在你的电脑上，服务器只负责登录和转发，不保存会话内容；电脑开了端到端加密或者直接连接时，服务器也看不到内容。本机的会话不受影响，也不会上传。")
            }
            .groupedRow()

            RemoteHostRow()

            Section {
                RemoteLinkRow(title: "Agents Anywhere 官网", icon: "globe", exit: .site, from: "welcome")
                RemoteLinkRow(title: "开源仓库", icon: "chevron.left.forwardslash.chevron.right", exit: .repository, from: "welcome")
                RemoteLinkRow(title: "Agents Anywhere 的 iOS App", icon: "arrow.up.forward.app", exit: .app, from: "welcome")
            }
            .groupedRow()
        }
        .groupedList()
    }

    private func row(_ title: LocalizedStringKey, _ icon: String, _ way: RemoteConnecting) -> some View {
        Button { connecting = way } label: { Label(title, systemImage: icon).foregroundStyle(Palette.ink) }
    }
}

/// Why a sign-in of before no longer holds.
struct RemoteSignInNote: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if app.remote.outdated {
            Label("Agents Anywhere 升级到了 3.0，和 2.0 不通用，以前的账号要重新注册。请把电脑上的也升级到 3.0，再重新连接一次。", systemImage: "arrow.up.circle")
                .font(.subheadline).foregroundStyle(Palette.ink)
        } else if app.remote.expired {
            Label("登录已失效，请重新登录。", systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(Palette.waiting)
        }
    }
}

extension View {
    /// A short sheet that comes up over another of remote control's: half the height to begin with,
    /// but whole on iPad, where a half one hangs across the lower edge of the sheet below.
    func remoteDetents() -> some View {
        presentationDetents(UIDevice.current.userInterfaceIdiom == .pad ? [.large] : [.medium, .large])
    }
}

struct RemoteLinkRow: View {
    let title: LocalizedStringKey
    let icon: String
    let exit: RemoteExit
    /// The page the row is on, for the statistics.
    let from: String
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            guard let url = exit.url else { return }
            exit.count(from: from)
            openURL(url)
        } label: {
            HStack {
                Label(title, systemImage: icon).foregroundStyle(Palette.ink)
                Spacer()
                Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(Palette.faint)
            }
        }
    }
}

/// Signing in to a server: the official one opens in the browser at once; one of the user's own is
/// asked first how its accounts sign in, with an email and password or in the browser.
private struct RemoteSignInSheet: View {
    let cloud: Bool
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var email = ""
    @State private var password = ""
    @State private var step = Step.address
    @State private var busy = false
    @State private var failure: String?
    @State private var page: SFSafariViewController?
    @FocusState private var field: Field?

    private enum Field { case address, email, password }
    private enum Step: Hashable {
        case address
        case password(URL)
        case browser(RemoteBrowserLogin)
    }

    var body: some View {
        NavigationStack {
            Group {
                if case .browser(let login) = step { waiting(login) } else if cloud { opening } else { form }
            }
            .navigationTitle("登录 Agents Anywhere")
            .navigationBarTitleDisplayMode(.inline)
            .steadyBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                if !cloud, !inBrowser {
                    ToolbarItem(placement: .confirmationAction) {
                        if busy { ProgressView() } else { Button(step == .address ? "继续" : "登录", action: submit).disabled(!canSubmit) }
                    }
                }
            }
        }
        .inkTint()
        .remoteDetents()
        .task { if cloud { await start(RemoteStore.Links.cloud) } else { field = .address } }
        .task(id: step) { if case .browser(let login) = step { await wait(for: login) } }
        .onDisappear { InAppSafari.close(page) }
    }

    private var inBrowser: Bool { if case .browser = step { true } else { false } }

    private var canSubmit: Bool {
        if step == .address { return RemoteClient.serverURL(from: address) != nil }
        return !email.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
    }

    private var form: some View {
        List {
            Section {
                TextField("服务器地址", text: $address)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .focused($field, equals: .address)
                    .disabled(step != .address || busy)
                    .onSubmit { if canSubmit, !busy { submit() } }
                if step != .address {
                    TextField("邮箱", text: $email)
                        .keyboardType(.emailAddress)
                        .textContentType(.username)
                        .focused($field, equals: .email)
                        .onSubmit { field = .password }
                    SecureField("密码", text: $password)
                        .textContentType(.password)
                        .focused($field, equals: .password)
                        .onSubmit { if canSubmit, !busy { submit() } }
                }
            } footer: {
                if let failure { Text(failure).foregroundStyle(Palette.removed) } else if step == .address {
                    Text("填你自己部署的 Agents Anywhere 3 服务器的地址。")
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .groupedRow()
        }
        .groupedList()
    }

    private var opening: some View {
        VStack(spacing: 14) {
            if let failure {
                Text("打不开登录页面").font(.headline)
                Text(failure).font(.subheadline).foregroundStyle(Palette.secondary).multilineTextAlignment(.center)
                Button("重试") { Task { await start(RemoteStore.Links.cloud) } }.buttonStyle(.capsule(.outline, height: 44, fill: false))
            } else {
                ProgressView().controlSize(.large)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.background)
    }

    private func waiting(_ login: RemoteBrowserLogin) -> some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            if let failure {
                Text("没有登录成功").font(.title3.weight(.semibold))
                Text(failure).font(.subheadline).foregroundStyle(Palette.secondary).multilineTextAlignment(.center)
            } else {
                ProgressView().controlSize(.large)
                Text("请在网页里登录并允许").font(.title3.weight(.semibold))
                Text(login.userCode).font(.title2.monospaced().weight(.semibold)).foregroundStyle(Palette.ink)
                Text("网页上的代码和这里一样就点允许，这里会自动完成。").font(.subheadline).foregroundStyle(Palette.secondary).multilineTextAlignment(.center)
            }
            Spacer(minLength: 0)
            Button(failure == nil ? "打开登录页面" : "重新开始") {
                if failure == nil { visit(login.page) } else { Task { await start(login.server) } }
            }
            .buttonStyle(.capsule(.outline, height: 44, fill: false))
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.background)
    }

    private func submit() {
        guard !busy else { return }
        switch step {
        case .address:
            guard let url = RemoteClient.serverURL(from: address) else { return }
            Task { await start(url) }
        case .password(let server):
            failure = nil
            busy = true
            Task {
                defer { busy = false }
                do {
                    try await app.remote.signIn(server: server, email: email, password: password)
                    finish()
                } catch { report(error) }
            }
        case .browser: return
        }
    }

    /// Asks the server how its accounts sign in, and goes there.
    private func start(_ address: URL) async {
        failure = nil
        busy = true
        defer { busy = false }
        do {
            let config = try await RemoteClient.resolve(address)
            guard config.browser else {
                step = .password(config.server)
                field = .email
                return
            }
            let login = try await RemoteClient(server: config.server).startBrowserLogin(name: RemoteIdentity.label)
            field = nil
            step = .browser(login)
            visit(login.page)
        } catch { report(error) }
    }

    private func visit(_ address: URL) {
        RemoteExit.login.count(from: way)
        page = InAppSafari.open(address)
    }

    private var way: String { cloud ? "cloud" : "server" }

    private func wait(for login: RemoteBrowserLogin) async {
        do {
            try await app.remote.signIn(login)
            guard !Task.isCancelled else { return }
            InAppSafari.close(page)
            finish()
        } catch {
            guard !Task.isCancelled else { return }
            InAppSafari.close(page)
            report(error)
        }
    }

    private func finish() {
        RemoteStats.record("signin", ["way": .string(way)])
        Haptics.success()
        dismiss()
    }

    private func report(_ error: Error) {
        let problem = RemoteError(error)
        guard problem.kind != .cancelled else { return }
        RemoteStats.ended("signin", error, ["way": .string(way)])
        Haptics.error()
        failure = problem.message
    }
}
