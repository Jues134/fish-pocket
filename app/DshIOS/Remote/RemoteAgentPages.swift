import SwiftUI

/// What the page of one agent shows beside what every list needs (`RemoteAgent`): how it is
/// installed, what is being installed, and what can be done with it.
struct RemoteAgentRecord: Identifiable, Hashable {
    struct Method: Identifiable, Hashable {
        let id: String
        let command: String
        let needs: String?
        let available: Bool
    }

    struct Job: Hashable {
        let running: Bool
        let failed: Bool
        let stage: String?
        let progress: Int?
        let problem: String?
        let output: String

        var said: String {
            switch stage {
            case "preparing", "probing_registry": String(localized: "正在准备…")
            case "bootstrapping_runtime": String(localized: "正在准备运行环境…")
            case "downloading": progress.map { String(localized: "正在下载 \($0)%") } ?? String(localized: "正在下载…")
            case "verifying": String(localized: "正在检查…")
            default: String(localized: "正在安装…")
            }
        }
    }

    let agent: RemoteAgent
    let custom: Bool
    let program: String?
    let missing: String?
    let version: String?
    let website: URL?
    /// The program has a sign-in command of its own.
    let hasLogin: Bool
    let methods: [Method]
    let job: Job?
    let canSignOut: Bool
    let restartNeeded: Bool
    let hasUsage: Bool
    let sessions: Int
    var id: String { agent.id }

    init?(_ json: JSON, on deviceId: String) {
        guard let agent = RemoteAgent(json, on: deviceId) else { return nil }
        self.agent = agent
        custom = json["kind"].string == "custom"
        program = json["program"].string
        missing = json["missing"].string
        version = json["version"].string
        website = json["website"].string.flatMap(URL.init(string:))
        hasLogin = !json["login"].array.isEmpty
        methods = json["install_methods"].array.compactMap { method in
            method["id"].string.map { Method(id: $0, command: method["command"].string ?? "", needs: method["needs"].string, available: method["available"].bool ?? false) }
        }
        let work = json["install_job"]
        job = work.isNull ? nil : Job(running: work["state"].string == "running", failed: work["state"].string == "failed", stage: work["stage"].string,
                                      progress: work["progress"].int, problem: work["error"].string, output: work["output"].string ?? "")
        canSignOut = json["can_sign_out"].bool ?? false
        restartNeeded = json["restart_required"].bool ?? false
        hasUsage = json["usage_supported"].bool ?? false
        sessions = json["session_count"].int ?? 0
    }
}

/// Every agent a computer knows of, followed live while a page is open: installing one goes on
/// over there, and says how far it is.
@MainActor
@Observable
final class RemoteAgentDesk {
    let deviceId: String
    private(set) var records: [RemoteAgentRecord] = []
    private(set) var loaded = false
    private(set) var updates: [String: Update] = [:]
    private(set) var failure: String?

    struct Update: Hashable {
        let available: Bool
        let can: Bool
        let latest: String?
        /// Another app on the computer updates it.
        let managed: Bool

        init(_ json: JSON) {
            available = json["update_available"].bool ?? false
            can = json["can_update"].bool ?? false
            latest = json["latest_version"].string
            managed = !json["update_managed_by"].isNull
        }
    }

    init(deviceId: String) { self.deviceId = deviceId }

    func record(_ type: String) -> RemoteAgentRecord? { records.first { $0.agent.type == type } }

    /// `again`: as in `RemoteLinks.call`. Not for what is done a second time when asked twice, such as
    /// installing.
    func call(_ method: String, _ request: JSON = [:], again: Bool = true, timeout: Duration = .seconds(30)) async throws -> JSON {
        try await RemoteStore.shared.links.call(deviceId, RemoteService.setup, method, request, again: again, timeout: timeout)
    }

    /// The agent as the computer has it now: whether a request took whose answer was lost on the way.
    func reread(_ type: String) async -> RemoteAgentRecord? {
        guard let value = try? await call("list") else { return nil }
        records = value["agents"].array.compactMap { RemoteAgentRecord($0, on: deviceId) }
        loaded = true
        return record(type)
    }

    /// Follows the computer's list until the page goes, or another one covers it: each page that
    /// shows something of it follows it by itself.
    func follow() async {
        while !Task.isCancelled {
            do {
                for try await event in try await RemoteStore.shared.links.stream(deviceId, RemoteService.setup, "watch") {
                    failure = nil
                    if !event["agents"].isNull {
                        records = event["agents"].array.compactMap { RemoteAgentRecord($0, on: deviceId) }
                        loaded = true
                    } else if let next = RemoteAgentRecord(event["agent"], on: deviceId) {
                        if let index = records.firstIndex(where: { $0.id == next.id }) { records[index] = next } else { records.append(next) }
                    }
                }
            } catch {
                let problem = RemoteError(error)
                if problem.kind == .cancelled { return }
                if !loaded { failure = problem.message }
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    func checkUpdates(_ type: String? = nil, force: Bool = false) async {
        var request: [String: JSON] = ["force": .bool(force)]
        if let type { request["agent_id"] = .string(type) }
        guard let value = try? await call("check_updates", .object(request), timeout: .seconds(60)) else { return }
        for update in value["updates"].array { if let id = update["agent_id"].string { updates[id] = Update(update) } }
    }

    func clearUpdate(_ type: String) { updates[type] = nil }

    /// Looks over the computer again, for what was installed there by hand.
    func rescan() async {
        guard let value = try? await call("refresh_scan", timeout: .seconds(60)) else { return }
        records = value["agents"].array.compactMap { RemoteAgentRecord($0, on: deviceId) }
        loaded = true
        await RemoteStore.shared.loadAgents(on: deviceId)
    }
}

/// The agents of one computer: those on it, those that can be put on it, and one's own.
struct RemoteAgentsPage: View {
    let deviceId: String
    @Environment(AppModel.self) private var app
    @State private var desk: RemoteAgentDesk
    @State private var adding = false

    init(deviceId: String) {
        self.deviceId = deviceId
        _desk = State(initialValue: RemoteAgentDesk(deviceId: deviceId))
    }

    private var shared: Bool { app.remote.device(deviceId)?.owner != nil }

    var body: some View {
        let installed = desk.records.filter { $0.agent.installed || $0.custom }, rest = desk.records.filter { !$0.agent.installed && !$0.custom }
        List {
            if !installed.isEmpty {
                Section("这台电脑上的") { ForEach(installed) { row($0) } }.groupedRow()
            }
            if !rest.isEmpty {
                Section {
                    ForEach(rest) { row($0) }
                } header: { Text("可以安装的") } footer: {
                    if shared { Text("这是别人共享的电脑，安装要由电脑的主人来做。") }
                }
                .groupedRow()
            }
            if desk.loaded, !shared {
                Section {
                    Button { adding = true } label: { RemoteActionLabel(title: "添加自定义智能体", icon: "plus") }
                } footer: { Text("任何支持 ACP 的命令行智能体都可以接进来。") }
                .groupedRow()
            }
        }
        .groupedList()
        .overlay {
            if !desk.loaded {
                if let failure = desk.failure { ContentUnavailableView("读不到智能体", systemImage: "exclamationmark.triangle", description: Text(failure)) } else { ProgressView() }
            }
        }
        .navigationTitle("智能体")
        .navigationBarTitleDisplayMode(.inline)
        .task { await desk.follow() }
        .task { await desk.checkUpdates() }
        .refreshable { await desk.rescan(); await desk.checkUpdates(force: true) }
        .sheet(isPresented: $adding) { RemoteCustomAgentSheet(desk: desk) }
        .statsPage("remote-agents")
    }

    private func row(_ record: RemoteAgentRecord) -> some View {
        NavigationLink { RemoteAgentPage(desk: desk, type: record.agent.type) } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.agent.name).foregroundStyle(Palette.ink)
                    if let version = record.version { Text(version).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1) }
                }
                Spacer(minLength: 8)
                if let job = record.job, job.running {
                    ProgressView().controlSize(.small)
                } else if desk.updates[record.agent.type]?.available == true {
                    Text("可更新").font(.subheadline).foregroundStyle(Palette.ink)
                } else if record.agent.installed {
                    Text(record.agent.statusText).font(.subheadline).foregroundStyle(record.agent.status == "error" ? Palette.removed : Palette.secondary)
                }
            }
        }
    }
}

/// One agent on one computer: on or off, its version, whose account it is on, how much of a
/// subscription is used, and the model service it talks to.
struct RemoteAgentPage: View {
    let desk: RemoteAgentDesk
    let type: String
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var working: String?
    @State private var failure: String?
    @State private var auth: Auth?
    @State private var methods: [SignInMethod] = []
    @State private var usage: Usage?
    @State private var config: RemoteAgentConfig?
    @State private var terminal: RemoteCommandLine?
    @State private var waiting: Waiting?
    @State private var keyed: SignInMethod?
    @State private var asking: Asking?

    private enum Asking: String, Identifiable { case signOut, remove, install; var id: Self { self } }

    struct SignInMethod: Identifiable, Hashable {
        struct Field: Identifiable, Hashable { let id: String; let label: String; let secret: Bool }
        let id: String
        let name: String
        let detail: String?
        let fields: [Field]
    }

    private struct Auth: Hashable {
        let state: String
        let account: String?
        let canSignIn: Bool
        let canSignOut: Bool
        init(_ json: JSON) {
            state = json["status"].string ?? "unknown"
            account = json["account_label"].string
            canSignIn = json["can_sign_in"].bool ?? false
            canSignOut = json["can_sign_out"].bool ?? false
        }
    }

    /// The sign-in goes on in a browser.
    private struct Waiting: Hashable { let url: URL?; let code: String?; let words: String? }

    private struct Usage: Hashable {
        struct Window: Hashable { let name: String; let used: Double; let resets: Date? }
        let state: String
        let plan: String?
        let windows: [Window]
        init?(_ json: JSON) {
            guard !json.isNull else { return nil }
            state = json["status"].string ?? ""
            plan = json["plan"].string
            windows = json["windows"].array.compactMap { window in
                window["name"].string.map { Window(name: $0, used: window["used_percent"].double ?? 0, resets: RemoteTime.date(window["resets_at"])) }
            }
        }
    }

    private var shared: Bool { app.remote.device(desk.deviceId)?.owner != nil }

    var body: some View {
        List {
            if let record = desk.record(type) {
                if let failure { Section { Label(failure, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(Palette.ink) }.groupedRow() }
                if record.agent.installed { state(record) } else { install(record) }
                if let job = record.job, job.running || job.failed { progress(job) }
                if record.agent.installed {
                    account(record)
                    if let usage { usageSection(usage) }
                    if let config, config.supported { service(config) }
                }
                about(record)
            }
        }
        .groupedList()
        .disabled(working != nil)
        .navigationTitle(desk.record(type)?.agent.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await desk.checkUpdates(type, force: true); await read(refresh: true) }
        // The list this was opened from stops following once it is covered.
        .task { await desk.follow() }
        .task(id: desk.record(type)?.agent.installed) { if desk.record(type)?.agent.installed == true { await read() } }
        .sheet(item: $terminal, onDismiss: { Task { await read() } }) { line in RemoteTerminalSheet(deviceId: desk.deviceId, cwd: nil, command: line).sheetNotices() }
        .sheet(item: $keyed) { method in
            RemoteSignInFieldsSheet(method: method) { input in await signIn(method, input: input) }
        }
        .statsPage("remote-agent")
    }

    // MARK: On this computer

    @ViewBuilder
    private func state(_ record: RemoteAgentRecord) -> some View {
        let update = desk.updates[type]
        Section {
            Toggle("启用", isOn: Binding(get: { record.agent.enabled }, set: { on in Task { await act(on ? "enable" : "disable", on ? "agent.enable" : "agent.disable") } }))
                .disabled(shared)
            LabeledContent("状态") {
                HStack(spacing: 6) {
                    if working != nil { ProgressView().controlSize(.small) }
                    Text(record.agent.statusText).foregroundStyle(record.agent.status == "error" ? Palette.removed : Palette.secondary)
                }
            }
            if let problem = record.agent.problem, !problem.isEmpty, record.agent.status == "error" { Text(problem).font(.footnote).foregroundStyle(Palette.secondary).textSelection(.enabled) }
            if let version = record.version { LabeledContent("版本", value: version) }
            if let update, update.available {
                if update.can, !shared {
                    Button { Task { await self.update() } } label: { RemoteActionLabel(title: update.latest.map { "更新到 \($0)" } ?? "更新", icon: "arrow.down.circle") }
                } else if update.managed {
                    Text("有新版本，在电脑上的官方应用里更新。").font(.footnote).foregroundStyle(Palette.secondary)
                }
            }
            if record.agent.enabled {
                Button { Task { await act("restart", "agent.restart") } } label: { RemoteActionLabel(title: "重新启动", icon: "arrow.clockwise") }
            }
        } footer: {
            if record.restartNeeded { Text("改过的设置要重新启动它才生效。") } else if !record.agent.enabled { Text("停用后它的会话不再列出来，重新启用就回来，电脑上的记录不受影响。") }
        }
        .groupedRow()
    }

    @ViewBuilder
    private func install(_ record: RemoteAgentRecord) -> some View {
        let ways = record.methods.filter(\.available)
        Section {
            if record.job?.running != true, !record.custom {
                if let first = ways.first, !shared {
                    Button { asking = .install } label: { RemoteActionLabel(title: "安装到这台电脑", icon: "square.and.arrow.down") }
                        .confirmationDialog(Text("在「\(app.remote.device(desk.deviceId)?.name ?? "")」上安装 \(record.agent.name)？"), isPresented: Binding(get: { asking == .install }, set: { if !$0 { asking = nil } }), titleVisibility: .visible) {
                            Button("安装") { Task { await install(first) } }
                            ForEach(ways.dropFirst()) { way in Button("用 \(way.id) 安装") { Task { await install(way) } } }
                            Button("取消", role: .cancel) {}
                        } message: { Text("会在电脑上运行：\(first.command)") }
                } else if !shared {
                    Text(record.methods.first?.needs.map { "这台电脑上要先有 \($0) 才能安装。" } ?? "这个智能体不能在这里安装。").font(.subheadline).foregroundStyle(Palette.secondary)
                }
            }
            if record.custom, let missing = record.missing { Text("电脑上找不到它的命令：\(missing)").font(.subheadline).foregroundStyle(Palette.secondary) }
        } footer: {
            if shared { Text("这是别人共享的电脑，安装要由电脑的主人来做。") }
        }
        .groupedRow()
    }

    private func progress(_ job: RemoteAgentRecord.Job) -> some View {
        Section {
            if job.running {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) { ProgressView().controlSize(.small); Text(job.said).foregroundStyle(Palette.ink) }
                    if let progress = job.progress, job.stage == "downloading" { ProgressView(value: Double(progress), total: 100).tint(Palette.ink) }
                }
            } else {
                Label(job.problem ?? String(localized: "没有装上"), systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(Palette.ink)
                if !job.output.isEmpty {
                    DisclosureGroup("安装记录") { Text(job.output.suffix(4000)).font(.caption.monospaced()).foregroundStyle(Palette.secondary).textSelection(.enabled) }
                }
            }
        } footer: { if job.running { Text("安装在电脑上进行，离开这一页也会继续。") } }
        .groupedRow()
    }

    @ViewBuilder
    private func account(_ record: RemoteAgentRecord) -> some View {
        if auth != nil || !methods.isEmpty || record.hasLogin {
            Section {
                if let auth {
                    LabeledContent("账号") {
                        Text(auth.account ?? (auth.state == "authenticated" ? String(localized: "已登录") : auth.state == "unauthenticated" ? String(localized: "没有登录") : String(localized: "不清楚"))).lineLimit(1).truncationMode(.middle)
                    }
                }
                if let waiting {
                    if let code = waiting.code { LabeledContent("代码") { Text(code).font(.body.monospaced().weight(.semibold)).textSelection(.enabled) } }
                    if let words = waiting.words, !words.isEmpty { Text(words).font(.footnote).foregroundStyle(Palette.secondary) }
                    if let url = waiting.url { Button { visit(url) } label: { RemoteActionLabel(title: "打开登录页面", icon: "safari") } }
                    HStack(spacing: 10) { ProgressView().controlSize(.small); Text("等你在网页里完成登录…").foregroundStyle(Palette.secondary) }
                    Button("取消登录") { Task { _ = try? await desk.call("cancel_sign_in", ["agent_id": .string(type)]); self.waiting = nil } }.foregroundStyle(Palette.ink)
                } else if auth?.state != "authenticated" {
                    ForEach(offered(record)) { method in
                        Button { if method.fields.isEmpty { Task { await signIn(method, input: nil) } } else { keyed = method } } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(method.name).foregroundStyle(Palette.ink)
                                if let detail = method.detail, !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(Palette.secondary) }
                            }
                        }
                    }
                }
                if auth?.state == "authenticated", record.canSignOut || auth?.canSignOut == true, !shared {
                    Button(role: .destructive) { asking = .signOut } label: { Text("退出登录") }
                        .confirmationDialog(Text("退出 \(record.agent.name) 的登录？"), isPresented: Binding(get: { asking == .signOut }, set: { if !$0 { asking = nil } }), titleVisibility: .visible) {
                            Button("退出登录", role: .destructive) { Task { await act("sign_out", "agent.signout"); await read() } }
                            Button("取消", role: .cancel) {}
                        } message: { Text("这台电脑上用它的地方都会退出，正在进行的会话会停下来。") }
                }
            } header: { Text("账号") }
            .groupedRow()
        }
    }

    private func offered(_ record: RemoteAgentRecord) -> [SignInMethod] {
        // The program's own command comes first: it is how it is signed in to on the computer itself.
        (record.hasLogin ? [SignInMethod(id: "aa:program", name: String(localized: "登录 \(record.agent.name)"), detail: String(localized: "在电脑的终端里运行它自己的登录"), fields: [])] : []) + methods
    }

    private func usageSection(_ usage: Usage) -> some View {
        Section {
            if let plan = usage.plan, !plan.isEmpty { LabeledContent("套餐", value: plan) }
            ForEach(usage.windows, id: \.self) { window in
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent(window.name) { Text("已用 \(Int(window.used.rounded()))%").monospacedDigit() }
                    ProgressView(value: min(100, max(0, window.used)), total: 100).tint(window.used > 85 ? Palette.waiting : Palette.ink)
                    if let resets = window.resets { Text("\(resets.formatted(.relative(presentation: .named)))重置").font(.caption).foregroundStyle(Palette.secondary) }
                }
            }
            if usage.windows.isEmpty { Text(usage.state == "signed_out" || usage.state == "expired" ? "登录后才能看到用量。" : "暂时读不到用量。").font(.subheadline).foregroundStyle(Palette.secondary) }
        } header: { Text("订阅用量") }
        .groupedRow()
    }

    private func service(_ config: RemoteAgentConfig) -> some View {
        Section {
            NavigationLink { RemoteAgentServicePage(deviceId: desk.deviceId, type: type) { await read() } } label: {
                LabeledContent("模型服务", value: config.summary)
            }
            .disabled(shared)
        } footer: { Text("它默认用自己的账号，也可以换成你自己的模型服务。") }
        .groupedRow()
    }

    private func about(_ record: RemoteAgentRecord) -> some View {
        Section {
            if let website = record.website {
                Button {
                    RemoteExit.agentSite.count(from: "agent", ["agent": RemoteStats.agent(type)])
                    openURL(website)
                } label: {
                    HStack { RemoteActionLabel(title: "官网", icon: "globe"); Spacer(); Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(Palette.faint) }
                }
            }
            if let program = record.program { VStack(alignment: .leading, spacing: 4) { Text("程序").foregroundStyle(Palette.ink); Text(program).font(.caption.monospaced()).foregroundStyle(Palette.secondary).textSelection(.enabled) } }
            if record.custom, !shared {
                Button(role: .destructive) { asking = .remove } label: { Text("移除这个智能体") }
                    .confirmationDialog(Text("移除「\(record.agent.name)」？"), isPresented: Binding(get: { asking == .remove }, set: { if !$0 { asking = nil } }), titleVisibility: .visible) {
                        Button("移除", role: .destructive) { Task { if await act("remove_custom", "agent.remove") { dismiss() } } }
                        Button("取消", role: .cancel) {}
                    } message: { Text("它的设置和会话列表会从这台电脑的 Agents Anywhere 里删掉，程序本身留着。") }
            }
        }
        .groupedRow()
    }

    // MARK: What is done

    /// Reads what is only asked for: whose account, how much is used, which model service.
    private func read(refresh: Bool = false) async {
        guard let record = desk.record(type), record.agent.installed else { return }
        async let account = try? desk.call("auth_status", ["agent_id": .string(type)], timeout: .seconds(45))
        async let service = try? desk.call("list_agent_configs", ["agent_ids": [.string(type)]])
        // It answers once the agent is running, so one that is off is not started for it.
        async let ways = record.agent.ready ? try? RemoteStore.shared.links.call(desk.deviceId, RemoteService.agents, "get_agents") : nil
        if let value = await account { auth = Auth(value); if auth?.state == "authenticated" { waiting = nil } }
        if let value = await service { config = value["configs"].array.compactMap(RemoteAgentConfig.init).first }
        if let value = await ways { methods = Self.methods(value["agents"].array.first { $0["id"].string == type } ?? .null, program: record.hasLogin) }
        if record.hasUsage, !shared, let value = try? await desk.call("subscription_usage", ["agent_id": .string(type), "refresh": .bool(refresh)], timeout: .seconds(45)) { usage = Usage(value["usage"]) }
    }

    private static func methods(_ agent: JSON, program: Bool) -> [SignInMethod] {
        agent["auth"]["methods"].array.compactMap { method in
            guard let id = method["id"].string else { return nil }
            if program, method["kind"].string == "external_cli" || id == "terminal-login" { return nil }
            return SignInMethod(id: id, name: method["label"].string ?? id, detail: method["description"].string, fields: method["fields"].array.compactMap { field in
                (field["id"].string ?? field["name"].string).map { .init(id: $0, label: field["label"].string ?? $0, secret: field["secret"].bool ?? true) }
            })
        }
    }

    @discardableResult
    private func act(_ method: String, _ counted: String) async -> Bool {
        guard working == nil else { return false }
        working = method
        failure = nil
        defer { working = nil }
        do {
            // How it stands after comes with the list that is followed, which may say more than this answer by now.
            _ = try await desk.call(method, ["agent_id": .string(type)], again: method != "restart", timeout: .seconds(90))
            RemoteStats.record(counted, ["agent": RemoteStats.agent(type)])
            await app.remote.loadAgents(on: desk.deviceId)
            return true
        } catch {
            RemoteStats.ended(counted, error, ["agent": RemoteStats.agent(type)])
            report(error)
            return false
        }
    }

    private func install(_ way: RemoteAgentRecord.Method) async {
        failure = nil
        do {
            // It answers when it is done, which can take minutes; how far it is comes with the list.
            let value = try await desk.call("install", ["agent_id": .string(type), "method": .string(way.id)], again: false, timeout: .seconds(900))
            guard value["state"].string == "succeeded" else {
                RemoteStats.record("agent.install.failed", ["agent": RemoteStats.agent(type)])
                return
            }
            RemoteStats.record("agent.install", ["agent": RemoteStats.agent(type)])
            Haptics.success()
            await app.remote.loadAgents(on: desk.deviceId)
        } catch {
            let problem = RemoteError(error)
            // Already going on, started here before or on the computer: the page shows how far it is.
            if problem.code == "install_in_progress" { return }
            // The connection went, not the installing: that goes on over there, or is done by now.
            if !problem.definite, let record = await desk.reread(type), record.agent.installed || record.job?.running == true {
                await app.remote.loadAgents(on: desk.deviceId)
                return
            }
            RemoteStats.ended("agent.install", error, ["agent": RemoteStats.agent(type)])
            report(error)
        }
    }

    private func update() async {
        working = "update"
        failure = nil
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
            report(error)
        }
    }

    private func signIn(_ method: SignInMethod, input: [String: String]?) async {
        failure = nil
        waiting = nil
        working = "sign_in"
        defer { working = nil }
        do {
            var request: [String: JSON] = ["agent_id": .string(type), "method_id": .string(method.id)]
            if let input { request["input"] = .object(input.mapValues { .string($0) }) }
            let value = try await desk.call("sign_in", .object(request), again: false, timeout: .seconds(300))
            RemoteStats.record("agent.signin", ["agent": RemoteStats.agent(type), "how": .string(value["status"].string ?? "")])
            switch value["status"].string {
            case "terminal":
                let line = value["terminal"]
                guard let command = line["command"].string else { throw RemoteError.unreadable }
                terminal = RemoteCommandLine(command: command, arguments: line["args"].array.compactMap(\.string), title: String(localized: "登录 \(desk.record(type)?.agent.name ?? "")"))
            case "pending_external":
                let next = Waiting(url: value["url"].string.flatMap(URL.init(string:)), code: value["user_code"].string, words: value["instructions"].string)
                waiting = next
                if let url = next.url { visit(url) }
                Task { await watchSignIn() }
            default:
                Haptics.success()
                await read()
            }
        } catch {
            RemoteStats.ended("agent.signin", error, ["agent": RemoteStats.agent(type)])
            report(error)
        }
    }

    private func visit(_ url: URL) {
        RemoteExit.agentLogin.count(from: "agent", ["agent": RemoteStats.agent(type)])
        InAppSafari.open(url)
    }

    /// Asks every few seconds whether the sign-in in the browser went through.
    private func watchSignIn() async {
        for _ in 0..<90 {
            try? await Task.sleep(for: .seconds(4))
            guard waiting != nil, !Task.isCancelled else { return }
            if let value = try? await desk.call("auth_status", ["agent_id": .string(type)]), value["status"].string == "authenticated" {
                Haptics.success()
                auth = Auth(value)
                waiting = nil
                await read()
                return
            }
        }
        waiting = nil
    }

    private func report(_ error: Error) {
        let problem = RemoteError(error)
        if problem.kind != .cancelled { failure = problem.message }
    }
}

/// What an agent asks for to be signed in with, such as a key. It goes to the computer, which hands
/// it to the agent; nothing of it is kept here.
private struct RemoteSignInFieldsSheet: View {
    let method: RemoteAgentPage.SignInMethod
    let submit: ([String: String]) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(method.fields) { field in
                        let value = Binding(get: { values[field.id] ?? "" }, set: { values[field.id] = $0 })
                        Group { if field.secret { SecureField(field.label, text: value) } else { TextField(field.label, text: value) } }
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                } footer: { Text("填的内容只交给电脑上的智能体，这里不保存。") }
                .groupedRow()
            }
            .groupedList()
            .navigationTitle(method.name)
            .navigationBarTitleDisplayMode(.inline)
            .steadyBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("登录") { let values = values; dismiss(); Task { await submit(values) } }
                        .disabled(method.fields.contains { (values[$0.id] ?? "").isEmpty })
                }
            }
        }
        .inkTint()
        .remoteDetents()
        .task { _ = await RemoteServiceNotice.confirmOrLeave(dismiss) }
    }
}

/// An agent of the user's own: a command on the computer that speaks ACP.
struct RemoteCustomAgentSheet: View {
    let desk: RemoteAgentDesk
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var command = ""
    @State private var native = false
    @State private var working = false
    @State private var failure: String?

    private var words: [String] { RemoteCommandLine.split(command) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("名字", text: $name)
                    TextField("命令", text: $command, prompt: Text(verbatim: "my-agent --acp"))
                        .font(.body.monospaced()).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Picker("协议", selection: $native) { Text(verbatim: "ACP").tag(false); Text(verbatim: "AAP").tag(true) }.pickerValueTint()
                } footer: {
                    if let failure { Text(failure).foregroundStyle(Palette.removed) } else { Text("命令在电脑上运行，要写电脑上能找到的程序。大多数智能体用 ACP，不确定就不用改。") }
                }
                .groupedRow()
            }
            .groupedList()
            .navigationTitle("自定义智能体")
            .navigationBarTitleDisplayMode(.inline)
            .steadyBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { ProgressView() } else { Button("添加") { Task { await add() } }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || words.isEmpty) }
                }
            }
        }
        .inkTint()
        .remoteDetents()
    }

    private func add() async {
        working = true
        defer { working = false }
        // An id the list does not have yet, from the name where it has letters to make one of.
        let plain = name.lowercased().replacing(/[^a-z0-9]+/, with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        var id = plain.isEmpty ? "agent" : String(plain.prefix(32)), number = 2
        while desk.record(id) != nil { id = "\(plain.isEmpty ? "agent" : String(plain.prefix(28)))-\(number)"; number += 1 }
        do {
            do {
                _ = try await desk.call("add_custom", [
                    "agent_id": .string(id), "name": .string(name.trimmingCharacters(in: .whitespaces)), "protocol": native ? "aap" : "acp",
                    "command": .string(words[0]), "args": .array(words.dropFirst().map { .string($0) }), "enabled": true,
                ], again: false, timeout: .seconds(60))
            } catch where !RemoteError(error).definite {
                // The answer was lost on the way. No agent had this id before, so one that has it now is this one.
                guard await desk.reread(id) != nil else { throw error }
            }
            RemoteStats.record("agent.custom")
            await app.remote.loadAgents(on: desk.deviceId)
            dismiss()
        } catch {
            RemoteStats.ended("agent.custom", error)
            failure = RemoteError(error).message
        }
    }
}
