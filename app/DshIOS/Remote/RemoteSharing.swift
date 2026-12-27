import SwiftUI

/// Who else may use one of the account's computers: the people it is shared with, the invitations
/// still open, and a new one.
struct RemoteSharePage: View {
    let deviceId: String
    @Environment(AppModel.self) private var app
    @State private var members: [Member] = []
    @State private var invites: [Invite] = []
    @State private var loaded = false
    @State private var failure: String?
    @State private var email = ""
    @State private var hours = 24
    @State private var uses = 1
    @State private var working = false
    @State private var leaving: Member?

    private struct Member: Identifiable, Hashable {
        let id: String
        let name: String
        let email: String
        let connected: Bool

        init?(_ json: JSON) {
            guard let id = json["share_id"].string else { return nil }
            self.id = id
            email = json["guest_email"].string ?? ""
            let given = json["guest_display_name"].string ?? ""
            name = given.isEmpty ? (email.isEmpty ? String(localized: "其他人") : email) : given
            connected = json["connected"].bool ?? false
        }
    }

    private struct Invite: Identifiable, Hashable {
        let id: String
        let email: String?
        let most: Int
        let used: Int
        let expires: Date?

        init?(_ json: JSON) {
            guard let id = json["invite_id"].string else { return nil }
            self.id = id
            email = json["invitee_email"].string
            most = json["max_uses"].int ?? 1
            used = json["use_count"].int ?? 0
            expires = RemoteTime.date(json["expires_at"])
        }
    }

    private var base: String { "/devices/\(RemoteClient.escaped(deviceId))/shares" }
    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            if let failure { Section { Label(failure, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(Palette.ink) }.groupedRow() }
            if !members.isEmpty {
                Section("正在共享给") {
                    ForEach(members) { member in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(member.name).foregroundStyle(Palette.ink)
                                if !member.email.isEmpty, member.email != member.name { Text(member.email).font(.caption).foregroundStyle(Palette.secondary) }
                            }
                            Spacer(minLength: 8)
                            if member.connected { StatusDot(state: .running); Text("在用").font(.caption).foregroundStyle(Palette.secondary) }
                            Button("停止共享") { leaving = member }.font(.subheadline).foregroundStyle(Palette.removed).buttonStyle(.borderless)
                                .confirmationDialog(Text("不再共享给「\(member.name)」？"), isPresented: Binding(get: { leaving == member }, set: { if !$0 { leaving = nil } }), titleVisibility: .visible) {
                                    Button("停止共享", role: .destructive) { Task { await drop("\(base)/\(RemoteClient.escaped(member.id))") } }
                                    Button("取消", role: .cancel) {}
                                } message: { Text("对方马上就不能再用这台电脑。") }
                        }
                    }
                }
                .groupedRow()
            }
            if !invites.isEmpty {
                Section("还没用完的邀请") {
                    ForEach(invites) { invite in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(invite.email ?? String(localized: "拿到链接的人")).foregroundStyle(Palette.ink)
                                Text(note(invite)).font(.caption).foregroundStyle(Palette.secondary)
                            }
                            Spacer(minLength: 8)
                            Button("作废") { Task { await drop("\(base)/invites/\(RemoteClient.escaped(invite.id))") } }
                                .font(.subheadline).foregroundStyle(Palette.removed).buttonStyle(.borderless)
                        }
                    }
                }
                .groupedRow()
            }
            Section {
                TextField("对方的邮箱（可以不填）", text: $email)
                    .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                Picker("有效期", selection: $hours) {
                    Text("1 小时").tag(1)
                    Text("1 天").tag(24)
                    Text("3 天").tag(72)
                    Text("7 天").tag(168)
                    Text("30 天").tag(720)
                }
                .pickerValueTint()
                if address.isEmpty {
                    Stepper(value: $uses, in: 1...20) { LabeledContent("可以用的人数") { Text(verbatim: "\(uses)").monospacedDigit() } }
                }
                Button { Task { await invite() } } label: { RemoteActionLabel(title: "生成邀请链接", icon: "person.badge.plus") }
                    .disabled(working || (!address.isEmpty && !address.contains("@")))
            } header: { Text("邀请别人") } footer: {
                Text("对方用自己的 Agents Anywhere 账号接受后，可以用这台电脑上的智能体、看文件、开终端，和你坐在电脑前一样。只邀请你信任的人。填了邮箱就只有那个账号能接受。")
            }
            .groupedRow()
        }
        .groupedList()
        .overlay { if !loaded, failure == nil { ProgressView() } }
        .navigationTitle("共享电脑")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .statsPage("remote-share")
    }

    private func note(_ invite: Invite) -> String {
        let until = invite.expires.map { String(localized: "\($0.formatted(.relative(presentation: .named)))到期") }
        return [until, invite.most > 1 ? String(localized: "已有 \(invite.used)/\(invite.most) 人接受") : nil].compactMap { $0 }.joined(separator: " · ")
    }

    private func load() async {
        guard let client = app.remote.client else { failure = RemoteError.signedOut.message; return }
        do {
            let value = try await client.get(base)
            members = value["shares"].array.compactMap(Member.init)
            invites = value["invites"].array.compactMap(Invite.init)
            failure = nil
            loaded = true
        } catch { report(error) }
    }

    private func invite() async {
        guard let client = app.remote.client else { return }
        working = true
        defer { working = false }
        do {
            var body: [String: JSON] = ["expires_in_hours": .number(Double(hours)), "max_uses": .number(Double(address.isEmpty ? uses : 1))]
            if !address.isEmpty { body["invitee_email"] = .string(address) }
            let value = try await client.post(base + "/invites", .object(body))
            guard let link = value["share_url"].string.flatMap(URL.init(string:)) else { throw RemoteError.unreadable }
            RemoteStats.record("share.invite")
            email = ""
            await load()
            presentShareSheet([link])
        } catch {
            RemoteStats.ended("share.invite", error)
            report(error)
        }
    }

    private func drop(_ path: String) async {
        guard let client = app.remote.client else { return }
        do { try await client.delete(path); await load() } catch { report(error) }
    }

    private func report(_ error: Error) {
        let problem = RemoteError(error)
        if problem.kind != .cancelled { failure = problem.message }
    }
}

/// An invitation to someone else's computer: its link, pasted or scanned, carries the token.
struct RemoteShareInvite: Hashable, Identifiable {
    let token: String
    var id: String { token }
    /// The server it was made on; an invitation is good on that one only.
    let host: String?

    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parts = URLComponents(string: text), let token = parts.queryItems?.first(where: { $0.name == "token" })?.value, !token.isEmpty, parts.path.contains("share") {
            self.token = token
            host = parts.host
        } else if text.wholeMatch(of: /[A-Za-z0-9_\-]{20,200}/) != nil {
            token = text
            host = nil
        } else { return nil }
    }
}

/// Accepting an invitation: whose computer it is, then yes or no.
struct RemoteShareAcceptSheet: View {
    var invite: RemoteShareInvite?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var offer: Offer?
    @State private var working = false
    @State private var failure: String?

    private struct Offer: Hashable {
        let token: String
        let device: String
        let owner: String
        let online: Bool
        let pairs: Bool
        let accepted: Bool
    }

    var body: some View {
        NavigationStack {
            List {
                if let offer {
                    Section {
                        LabeledContent("电脑", value: offer.device)
                        if !offer.owner.isEmpty { LabeledContent("共享者", value: offer.owner) }
                        LabeledContent("状态", value: offer.online ? String(localized: "在线") : String(localized: "离线"))
                    } footer: {
                        if let failure { Text(failure).foregroundStyle(Palette.removed) } else if offer.pairs {
                            Text("这台电脑开了端到端加密，接受后还要和这部手机配对，让对方在电脑上确认。")
                        } else { Text("接受后，你可以用这台电脑上的智能体、看文件、开终端。") }
                    }
                    .groupedRow()
                } else {
                    Section {
                        TextField("邀请链接", text: $text, axis: .vertical).lineLimit(1...4)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    } footer: {
                        if let failure { Text(failure).foregroundStyle(Palette.removed) } else { Text("把别人发给你的邀请链接粘贴到这里。也可以在「扫码连接」里扫邀请链接的二维码。") }
                    }
                    .groupedRow()
                }
            }
            .groupedList()
            .navigationTitle("接受共享")
            .navigationBarTitleDisplayMode(.inline)
            .steadyBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { ProgressView() } else if offer != nil {
                        Button("接受") { Task { await accept() } }
                    } else {
                        Button("继续") { if let invite = RemoteShareInvite(text) { Task { await read(invite) } } else { failure = String(localized: "这不是邀请链接。") } }
                            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .inkTint()
        .remoteDetents()
        .task { if let invite { await read(invite) } }
    }

    private func read(_ invite: RemoteShareInvite) async {
        guard let client = app.remote.client, let server = app.remote.account?.server.host() else {
            failure = String(localized: "先登录自己的 Agents Anywhere 账号，再接受共享。")
            return
        }
        // The cloud's pages and its API may have names of their own; another server's invitation it does not know.
        if let host = invite.host, host != server, !(host.hasSuffix("agents-anywhere.com") && server.hasSuffix("agents-anywhere.com")) {
            failure = String(localized: "这个邀请来自另一台服务器（\(host)），要先登录那台服务器上的账号。")
            return
        }
        working = true
        defer { working = false }
        do {
            let value = try await client.get("/shares/invites/" + RemoteClient.escaped(invite.token))
            failure = nil
            offer = Offer(token: invite.token, device: value["device_name"].string ?? "", owner: value["owner_display_name"].string ?? "",
                          online: value["device_presence"].string == "online", pairs: value["requires_host_pairing"].bool ?? false, accepted: value["already_accepted"].bool ?? false)
        } catch { report(error) }
    }

    private func accept() async {
        guard let offer, let client = app.remote.client else { return }
        working = true
        defer { working = false }
        do {
            if !offer.accepted { _ = try await client.post("/shares/invites/\(RemoteClient.escaped(offer.token))/accept") }
            RemoteStats.record("share.accept")
            Haptics.success()
            await app.remote.refresh()
            dismiss()
        } catch {
            RemoteStats.ended("share.accept", error)
            report(error)
        }
    }

    private func report(_ error: Error) {
        let problem = RemoteError(error)
        guard problem.kind != .cancelled else { return }
        Haptics.error()
        failure = problem.kind == .notFound ? String(localized: "这个邀请已经失效或用完了，请对方重新发一个。") : problem.message
    }
}
