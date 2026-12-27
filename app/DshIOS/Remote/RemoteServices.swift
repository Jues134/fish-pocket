import SwiftUI

/// Reading and writing the records: the account's over its server, a computer's on the computer.
extension RemoteModelService {
    /// One of the account's; nil for a deleted one, which stays in the list as a mark.
    init?(account json: JSON) {
        guard let id = json["id"].string, json["deleted"].bool != true else { return nil }
        self.id = id
        place = .account
        locked = json["encrypted"].bool ?? false
        name = json["name"].string ?? (locked ? String(localized: "加密的模型服务") : id)
        key = json["api_key"].string ?? ""
        hasKey = json["has_key"].bool ?? !key.isEmpty
        mode = json["model_mode"].string ?? "manual"
        updated = json["updated_at"].double.map { Date(timeIntervalSince1970: $0 / 1000) }
        endpoints = json["endpoints"].array.compactMap(Self.endpoint)
        // A record of the first form has one address and plain names of models.
        if endpoints.isEmpty, let address = json["base_url"].string, let format = json["api_format"].string.flatMap(RemoteModelFormat.init(rawValue:)) {
            endpoints = [Endpoint(format: format, address: address)]
        }
        models = json["model_entries"].array.compactMap(Self.model)
        if models.isEmpty { models = json["models"].array.compactMap(\.string).map { Model(id: $0) } }
    }

    init?(computer json: JSON, on deviceId: String) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        place = .computer(deviceId)
        name = json["name"].string ?? id
        key = ""
        hasKey = json["has_key"].bool ?? false
        preview = json["key_preview"].string
        endpoints = json["endpoints"].array.compactMap(Self.endpoint)
        models = json["models"].array.compactMap(Self.model)
        updated = RemoteTime.date(json["updated_at"])
    }

    private static func endpoint(_ json: JSON) -> Endpoint? {
        guard let format = json["format"].string.flatMap(RemoteModelFormat.init(rawValue:)), let address = json["base_url"].string else { return nil }
        return Endpoint(format: format, address: address, key: json["api_key"].string, enabled: json["enabled"].bool ?? true)
    }

    private static func model(_ json: JSON) -> Model? {
        guard let id = json["id"].string, !id.isEmpty else { return nil }
        let formats = json["formats"].array.compactMap { $0.string.flatMap(RemoteModelFormat.init(rawValue:)) } + (json["format"].string.flatMap(RemoteModelFormat.init(rawValue:)).map { [$0] } ?? [])
        return Model(id: id, name: json["name"].string, formats: formats, reasoning: json["reasoning"].string, enabled: json["enabled"].bool ?? true, source: json["source"].string ?? "manual")
    }

    private func written(_ model: Model) -> JSON {
        var fields: [String: JSON] = ["id": .string(model.id)]
        if let name = model.name, !name.isEmpty { fields["name"] = .string(name) }
        if let reasoning = model.reasoning { fields["reasoning"] = .string(reasoning) }
        return .object(fields)
    }

    /// The endpoints with their keys, as a computer takes them.
    var endpointsToApply: JSON {
        .array(endpoints.filter(\.enabled).map { endpoint in
            let own = endpoint.key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var fields: [String: JSON] = ["format": .string(endpoint.format.rawValue), "base_url": .string(Self.trimmed(endpoint.address)), "enabled": true]
            let key = own.isEmpty ? key : own
            if !key.isEmpty { fields["api_key"] = .string(key) }
            return .object(fields)
        })
    }

    func modelsToApply(_ format: RemoteModelFormat) -> JSON { .array(models(for: format).map(written)) }

    @MainActor
    func save() async throws {
        let store = RemoteStore.shared
        switch place {
        case .account:
            guard let client = store.client else { throw RemoteError.signedOut }
            let first = endpoints.first
            try await client.put("/providers/" + RemoteClient.escaped(id), [
                "schema_version": 2, "encrypted": false, "updated_at": .number((Date().timeIntervalSince1970 * 1000).rounded()), "hash": .string(digest),
                "device": .string(String(RemoteIdentity.mine.clientId.prefix(64))), "name": .string(name), "base_url": .string(Self.trimmed(first?.address ?? "")),
                "api_format": .string((first?.format ?? .chat).rawValue), "api_key": .string(key), "model": .string(models.first { $0.enabled }?.id ?? ""),
                "models": .array(models.filter(\.enabled).map { .string($0.id) }), "model_mode": .string(mode),
                "endpoints": .array(endpoints.map { endpoint in
                    var fields: [String: JSON] = ["format": .string(endpoint.format.rawValue), "base_url": .string(Self.trimmed(endpoint.address))]
                    if let key = endpoint.key, !key.isEmpty { fields["api_key"] = .string(key) }
                    return .object(fields)
                }),
                "model_entries": .array(models.map { model in
                    var fields: [String: JSON] = ["id": .string(model.id), "enabled": .bool(model.enabled), "source": .string(model.source)]
                    if let name = model.name, !name.isEmpty { fields["name"] = .string(name) }
                    if !model.formats.isEmpty { fields["formats"] = .array(model.formats.map { .string($0.rawValue) }) }
                    if let reasoning = model.reasoning { fields["reasoning"] = .string(reasoning) }
                    return .object(fields)
                }),
            ])
        case .computer(let device):
            var request: [String: JSON] = [
                "id": .string(id), "name": .string(name), "models": .array(models.filter(\.enabled).map(written)),
                // Without a key in them the computer keeps the ones it has.
                "endpoints": .array(endpoints.map { ["format": .string($0.format.rawValue), "base_url": .string(Self.trimmed($0.address)), "enabled": .bool($0.enabled)] }),
            ]
            if !key.isEmpty { request["default_api_key"] = .string(key) }
            _ = try await store.links.call(device, RemoteService.setup, "upsert_local_profile", .object(request))
        }
    }

    @MainActor
    func delete() async throws {
        let store = RemoteStore.shared
        switch place {
        case .account:
            guard let client = store.client else { throw RemoteError.signedOut }
            try await client.delete(RemoteClient.path("/providers/" + RemoteClient.escaped(id), [
                "device": String(RemoteIdentity.mine.clientId.prefix(64)), "updated_at": String(Int(Date().timeIntervalSince1970 * 1000)),
            ]))
        case .computer(let device): _ = try await store.links.call(device, RemoteService.setup, "delete_local_profile", ["profile_id": .string(id)])
        }
    }

    /// The account's, and those only `device` has.
    @MainActor
    static func all(on device: String?) async throws -> [RemoteModelService] {
        let store = RemoteStore.shared
        var services: [RemoteModelService] = []
        if let client = store.client { services = try await client.get("/providers")["providers"].array.compactMap { RemoteModelService(account: $0) } }
        if let device {
            services += try await store.links.call(device, RemoteService.setup, "list_local_profiles")["profiles"].array.compactMap { RemoteModelService(computer: $0, on: device) }
        }
        return services
    }

    /// The models a service says it has, asked of it from this phone.
    static func fetchModels(_ endpoint: Endpoint, key: String) async throws -> [String] {
        let base = trimmed(endpoint.address)
        guard let url = URL(string: base + (endpoint.format == .anthropic && !base.hasSuffix("/v1") ? "/v1/models" : "/models")) else {
            throw RemoteError(kind: .invalid, message: String(localized: "地址不对"))
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        switch endpoint.format {
        case .anthropic:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        case .gemini: request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        case .chat, .responses: request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode else { throw RemoteError.unreadable }
            guard 200..<300 ~= status, let value = try? JSON.parse(data) else {
                throw RemoteError(kind: .rejected, status: status, message: status == 401 || status == 403 ? String(localized: "API Key 没有被接受") : String(localized: "服务没有给出模型列表（\(status)），可以手动添加"))
            }
            let found = (value["data"].array + value["models"].array).compactMap { ($0["id"].string ?? $0["name"].string)?.replacingOccurrences(of: "models/", with: "") }
            let others = ["embed", "rerank", "tts", "whisper", "transcribe", "dall-e", "image", "audio", "realtime", "moderation"]
            return found.filter { id in !others.contains { id.lowercased().contains($0) } }
        } catch { throw RemoteError(error) }
    }
}

/// The model service an agent on a computer talks to, as its own configuration there says.
struct RemoteAgentConfig: Hashable {
    let agentId: String
    let supported: Bool
    /// `official_auth`, `aa_profile`, `custom_external`, `external_proxy`, `unconfigured`.
    let mode: String
    let formats: [RemoteModelFormat]
    let needsModel: Bool
    let serviceId: String?
    let serviceName: String?
    let address: String?
    let model: String?
    let models: [String]
    let hasBackup: Bool
    let warning: String?

    init?(_ json: JSON) {
        guard let id = json["agent_id"].string else { return nil }
        agentId = id
        supported = json["supports_model_config"].bool ?? false
        mode = json["mode"].string ?? "unconfigured"
        let preferred = json["default_format"].string.flatMap(RemoteModelFormat.init(rawValue:))
        let all = json["supported_formats"].array.compactMap { $0.string.flatMap(RemoteModelFormat.init(rawValue:)) }
        formats = (preferred.map { [$0] } ?? []) + all.filter { $0 != preferred }
        needsModel = json["requires_model"].bool ?? false
        serviceId = json["active_profile_id"].string
        serviceName = json["active_profile_name"].string
        address = json["base_url"].string
        model = json["default_model"].string
        models = json["models"].array.compactMap { $0["id"].string }
        hasBackup = json["has_backup"].bool ?? false
        warning = json["warning"].string
    }

    var summary: String {
        switch mode {
        case "official_auth", "unconfigured": String(localized: "自己的账号")
        case "external_proxy": String(localized: "电脑上的代理")
        default: serviceName ?? address.flatMap { URL(string: $0)?.host() } ?? String(localized: "自定义")
        }
    }
}

/// The mainland edition, each time a model service of the user's own is set up for an agent on a
/// computer: where its key goes and who answers for what comes back. The wording of
/// `OwnServiceNotice` is about this phone; here it is the computer that calls the service.
@MainActor
enum RemoteServiceNotice {
    static func confirm() async -> Bool {
        guard Edition.isMainland else { return true }
        return await NoticeCard.ask(
            title: String(localized: "使用你自己的模型服务"),
            points: [
                .init(symbol: "laptopcomputer", text: String(localized: "你填写的 API Key 和服务地址保存在你的电脑或 Agents Anywhere 账号里。对话从电脑直接发给你选择的服务商，不经过 Fish Pocket 的服务器。")),
                .init(symbol: "checkmark.shield", text: String(localized: "Fish Pocket 不对这些内容做安全审核，内容安全需要你自己负责。")),
                .init(symbol: "exclamationmark.bubble", text: String(localized: "AI 的回复可能不准确，也可能不适当，请注意甄别，不要轻信或随意传播。")),
            ],
            confirm: String(localized: "我已了解，继续"))
    }

    /// For a page that is about one already: 取消 closes it.
    static func confirmOrLeave(_ dismiss: DismissAction) async -> Bool {
        if await confirm() { return true }
        dismiss()
        return false
    }
}

/// The model services there are for the agents on computers, and adding or changing one.
struct RemoteServicesPage: View {
    /// The computer whose own are shown beside the account's; nil for the account's only.
    let deviceId: String?
    @Environment(AppModel.self) private var app
    @State private var services: [RemoteModelService]?
    @State private var failure: String?
    @State private var editing: RemoteModelService?
    @State private var deleting: RemoteModelService?

    var body: some View {
        List {
            if let services {
                let mine = services.filter { $0.place == .account }, local = services.filter { $0.place != .account }
                if app.remote.account != nil {
                    Section {
                        ForEach(mine) { row($0) }
                        Button { add(.account) } label: { RemoteActionLabel(title: "添加模型服务", icon: "plus") }
                    } header: { Text("账号里的") } footer: { Text("登录同一个 Agents Anywhere 账号的电脑都能用。") }
                    .groupedRow()
                }
                if let deviceId {
                    Section {
                        ForEach(local) { row($0) }
                        Button { add(.computer(deviceId)) } label: { RemoteActionLabel(title: "只添加到这台电脑", icon: "plus") }
                    } header: { Text("只在「\(app.remote.device(deviceId)?.name ?? "")」上的") } footer: { Text("API Key 只保存在那台电脑上，不会上传，也不会再显示出来。") }
                    .groupedRow()
                }
            }
        }
        .groupedList()
        .overlay {
            if services == nil {
                if let failure {
                    ContentUnavailableView { Label("读不到模型服务", systemImage: "exclamationmark.triangle") } description: { Text(failure) } actions: { Button("重试") { Task { await load() } } }
                } else { ProgressView() }
            }
        }
        .navigationTitle("模型服务")
        .navigationBarTitleDisplayMode(.inline)
        .task { if services == nil { await load() } }
        .refreshable { await load() }
        .sheet(item: $editing) { service in RemoteServiceSheet(service: service, isNew: services?.contains { $0.id == service.id } != true) { Task { await load() } } }
        .confirmationDialog(Text("删除「\(deleting?.name ?? "")」？"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { service in
            Button("删除", role: .destructive) { Task { await delete(service) } }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("已经在用它的智能体不受影响，直到你给它们换别的。") }
        .statsPage("remote-services")
    }

    private func row(_ service: RemoteModelService) -> some View {
        Button { open(service) } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(service.name).foregroundStyle(Palette.ink)
                    Text(service.locked ? String(localized: "用 PIN 加密过，在 Agents Anywhere 的 App 里才能打开") : note(service)).font(.caption).foregroundStyle(Palette.secondary).lineLimit(2)
                }
                Spacer(minLength: 8)
                Image(systemName: service.locked ? "lock" : "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Palette.faint)
            }
            .contentShape(Rectangle())
        }
        .swipeActions { Button("删除") { deleting = service }.tint(Palette.swipeDestructive) }
        .contextMenu { Button(role: .destructive) { deleting = service } label: { Label("删除", systemImage: "trash") } }
    }

    private func note(_ service: RemoteModelService) -> String {
        let count = service.models.count { $0.enabled }
        return [service.hosts, count > 0 ? String(localized: "\(count) 个模型") : "", service.hasKey ? service.preview ?? "" : String(localized: "没有 API Key")].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func add(_ place: RemoteModelService.Place) {
        Task {
            guard await RemoteServiceNotice.confirm() else { return }
            editing = RemoteModelService(id: RemoteModelService.newId(), name: "", place: place, endpoints: [.init(format: .chat, address: "")], models: [], key: "", hasKey: false)
        }
    }

    private func open(_ service: RemoteModelService) {
        guard !service.locked else { return }
        Task { if await RemoteServiceNotice.confirm() { editing = service } }
    }

    private func load() async {
        do {
            services = try await RemoteModelService.all(on: deviceId)
            failure = nil
        } catch {
            let problem = RemoteError(error)
            guard problem.kind != .cancelled else { return }
            if services == nil { failure = problem.message } else { app.showToast(problem.message, tone: .warning) }
        }
    }

    private func delete(_ service: RemoteModelService) async {
        do {
            try await service.delete()
            RemoteStats.record("service.delete")
            await load()
        } catch { app.showToast(RemoteError(error).message, tone: .warning) }
    }
}

private struct RemoteServiceSheet: View {
    @State var service: RemoteModelService
    let isNew: Bool
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""
    @State private var working = false
    @State private var fetching = false
    @State private var failure: String?
    @State private var showAll = false

    private var ready: Bool {
        !service.name.trimmingCharacters(in: .whitespaces).isEmpty && !service.endpoints.isEmpty
            && service.endpoints.allSatisfy { ["http", "https"].contains(URL(string: RemoteModelService.trimmed($0.address))?.scheme?.lowercased() ?? "") }
            && (service.hasKey || !service.key.isEmpty)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("名字", text: $service.name)
                    SecureField(service.hasKey && service.key.isEmpty ? "API Key（已保存，不改就留空）" : "API Key", text: $service.key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } footer: { if let failure { Text(failure).foregroundStyle(Palette.removed) } }
                .groupedRow()
                ForEach(service.endpoints.indices, id: \.self) { index in
                    Section {
                        Picker("接口", selection: $service.endpoints[index].format) {
                            ForEach(RemoteModelFormat.allCases.filter { format in format == service.endpoints[index].format || !service.endpoints.contains { $0.format == format } }) { Text(verbatim: $0.name).tag($0) }
                        }
                        .pickerValueTint()
                        TextField("地址", text: $service.endpoints[index].address, prompt: Text(verbatim: "https://api.example.com/v1"))
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        if service.endpoints.count > 1 { Button("移除这个接口", role: .destructive) { service.endpoints.remove(at: index) } }
                    }
                    .groupedRow()
                }
                if service.endpoints.count < RemoteModelFormat.allCases.count {
                    Section {
                        Button {
                            if let next = RemoteModelFormat.allCases.first(where: { format in !service.endpoints.contains { $0.format == format } }) { service.endpoints.append(.init(format: next, address: "")) }
                        } label: { RemoteActionLabel(title: "再加一个接口", icon: "plus") }
                    } footer: { Text("同一家服务有几种接口时都加上，不同的智能体会各用自己认得的那种。") }
                    .groupedRow()
                }
                Section {
                    Button { Task { await fetch() } } label: { HStack { RemoteActionLabel(title: "读取模型列表", icon: "arrow.clockwise"); Spacer(); if fetching { ProgressView() } } }
                        .disabled(fetching || service.key.isEmpty || service.endpoints.first?.address.isEmpty != false)
                    HStack {
                        TextField("模型 ID", text: $typed).textInputAutocapitalization(.never).autocorrectionDisabled().onSubmit(addTyped)
                        Button("添加", action: addTyped).foregroundStyle(Palette.ink).disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    ForEach(service.models.indices.prefix(showAll ? .max : 30), id: \.self) { index in
                        Toggle(service.models[index].name ?? service.models[index].id, isOn: $service.models[index].enabled)
                            .swipeActions { Button("删除") { service.models.remove(at: index) }.tint(Palette.swipeDestructive) }
                    }
                    if !showAll, service.models.count > 30 { Button("显示全部 \(service.models.count) 个") { showAll = true }.foregroundStyle(Palette.ink) }
                } header: { Text("模型") } footer: { Text("打开的模型会写进智能体的设置里，在会话里就能选到。") }
                .groupedRow()
            }
            .groupedList()
            .navigationTitle(isNew ? "添加模型服务" : "模型服务")
            .navigationBarTitleDisplayMode(.inline)
            .steadyBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { if working { ProgressView() } else { Button("保存") { Task { await save() } }.disabled(!ready) } }
            }
        }
        .inkTint()
        .interactiveDismissDisabled(working)
    }

    private func addTyped() {
        let id = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        if !service.models.contains(where: { $0.id == id }) { service.models.insert(.init(id: id), at: 0) }
        typed = ""
    }

    private func fetch() async {
        guard let endpoint = service.endpoints.first else { return }
        fetching = true
        defer { fetching = false }
        do {
            let found = try await RemoteModelService.fetchModels(endpoint, key: service.key)
            failure = nil
            let known = Set(service.models.map(\.id))
            // All of a small list are wanted; of a long one the user picks.
            service.models += found.filter { !known.contains($0) }.map { .init(id: $0, enabled: found.count <= 12, source: "auto") }
        } catch { failure = RemoteError(error).message }
    }

    private func save() async {
        working = true
        defer { working = false }
        do {
            try await service.save()
            RemoteStats.record("service.save", ["place": service.place == .account ? "account" : "computer"])
            Haptics.success()
            saved()
            dismiss()
        } catch {
            RemoteStats.ended("service.save", error)
            failure = RemoteError(error).message
        }
    }
}

/// Which model service one agent on a computer uses: its own account, or one of the user's.
struct RemoteAgentServicePage: View {
    let deviceId: String
    let type: String
    let changed: () async -> Void
    @Environment(AppModel.self) private var app
    @State private var config: RemoteAgentConfig?
    @State private var services: [RemoteModelService] = []
    @State private var failure: String?
    @State private var working = false
    @State private var choosing: RemoteModelService?
    @State private var restoring = false

    var body: some View {
        List {
            if let failure { Section { Label(failure, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(Palette.ink) }.groupedRow() }
            if let config {
                Section("现在用的") {
                    LabeledContent("模型服务", value: config.summary)
                    if let address = config.address { LabeledContent("地址") { Text(address).lineLimit(1).truncationMode(.middle) } }
                    if let model = config.model { LabeledContent("默认模型", value: model) }
                    if let warning = config.warning, !warning.isEmpty { Text(warning).font(.footnote).foregroundStyle(Palette.secondary) }
                }
                .groupedRow()
                Section {
                    ForEach(services) { service in row(service, config) }
                    NavigationLink { RemoteServicesPage(deviceId: deviceId) } label: { RemoteActionLabel(title: "管理模型服务", icon: "slider.horizontal.3") }
                } header: { Text("换成") } footer: {
                    Text("会改写这个智能体在电脑上的设置，第一次改之前先备份原来的。对话和费用都走你选的服务。")
                }
                .groupedRow()
                if config.hasBackup {
                    Section {
                        Button { restoring = true } label: { RemoteActionLabel(title: "恢复原来的设置", icon: "arrow.uturn.backward") }
                            .confirmationDialog("恢复原来的设置？", isPresented: $restoring, titleVisibility: .visible) {
                                Button("恢复") { Task { await restore() } }
                                Button("取消", role: .cancel) {}
                            } message: { Text("它会回到改动以前用的账号或模型服务。") }
                    }
                    .groupedRow()
                }
            }
        }
        .groupedList()
        .disabled(working)
        .overlay { if config == nil, failure == nil { ProgressView() } else if working { ProgressView().controlSize(.large) } }
        .navigationTitle("模型服务")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: $choosing) { service in
            if let config { RemoteServiceModelSheet(service: service, config: config) { format, model in Task { await apply(service, format, model) } } }
        }
        .statsPage("remote-agent-service")
    }

    private func format(_ service: RemoteModelService, _ config: RemoteAgentConfig) -> RemoteModelFormat? {
        config.formats.first { format in service.endpoints.contains { $0.enabled && $0.format == format } }
    }

    private func row(_ service: RemoteModelService, _ config: RemoteAgentConfig) -> some View {
        let fits = format(service, config) != nil && !service.locked
        return Button { Task { if await RemoteServiceNotice.confirm() { choosing = service } } } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(service.name).foregroundStyle(fits ? Palette.ink : Palette.faint)
                    Text(service.locked ? String(localized: "用 PIN 加密过，在 Agents Anywhere 的 App 里才能打开") : fits ? service.hosts : String(localized: "它没有这个智能体认得的接口")).font(.caption).foregroundStyle(Palette.secondary)
                }
                Spacer(minLength: 8)
                if config.serviceId == service.id { Image(systemName: "checkmark").font(.footnote.weight(.semibold)).foregroundStyle(Palette.ink) }
            }
            .contentShape(Rectangle())
        }
        .disabled(!fits)
    }

    private func load() async {
        do {
            config = try await app.remote.links.call(deviceId, RemoteService.setup, "list_agent_configs", ["agent_ids": [.string(type)]])["configs"].array.compactMap(RemoteAgentConfig.init).first
            services = try await RemoteModelService.all(on: deviceId)
            failure = nil
        } catch { report(error) }
    }

    private func apply(_ service: RemoteModelService, _ format: RemoteModelFormat, _ model: String?) async {
        working = true
        defer { working = false }
        do {
            var request: [String: JSON] = ["agent_id": .string(type), "profile_id": .string(service.id), "profile_name": .string(service.name), "api_format": .string(format.rawValue), "restart_if_running": true]
            // The computer has its own; the account's goes with what is in it.
            if service.place == .account {
                request["endpoints"] = service.endpointsToApply
                request["models"] = service.modelsToApply(format)
            }
            if let model { request["default_model"] = .string(model) }
            _ = try await app.remote.links.call(deviceId, RemoteService.setup, "apply_agent_config", .object(request), timeout: .seconds(90))
            RemoteStats.record("agent.service", ["agent": RemoteStats.agent(type)])
            Haptics.success()
            await load()
            await changed()
        } catch {
            RemoteStats.ended("agent.service", error, ["agent": RemoteStats.agent(type)])
            report(error)
        }
    }

    private func restore() async {
        working = true
        defer { working = false }
        do {
            _ = try await app.remote.links.call(deviceId, RemoteService.setup, "restore_agent_config", ["agent_id": .string(type), "restart_if_running": true], timeout: .seconds(90))
            RemoteStats.record("agent.service.restore", ["agent": RemoteStats.agent(type)])
            Haptics.success()
            await load()
            await changed()
        } catch { report(error) }
    }

    private func report(_ error: Error) {
        let problem = RemoteError(error)
        if problem.kind != .cancelled { failure = problem.message }
    }
}

/// The model an agent starts with on the service picked, and the way it is asked where there are several.
private struct RemoteServiceModelSheet: View {
    let service: RemoteModelService
    let config: RemoteAgentConfig
    let apply: (RemoteModelFormat, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var format: RemoteModelFormat?
    @State private var model = ""

    private var formats: [RemoteModelFormat] { config.formats.filter { format in service.endpoints.contains { $0.enabled && $0.format == format } } }

    var body: some View {
        let chosen = format ?? formats.first ?? .chat
        let models = service.models(for: chosen)
        NavigationStack {
            List {
                if formats.count > 1 {
                    Section { Picker("接口", selection: Binding(get: { chosen }, set: { format = $0 })) { ForEach(formats) { Text(verbatim: $0.name).tag($0) } }.pickerValueTint() }.groupedRow()
                }
                Section("默认模型") {
                    ForEach(models) { item in
                        Button { Haptics.select(); model = item.id } label: {
                            HStack { Text(item.name ?? item.id).foregroundStyle(Palette.ink); Spacer(); if model == item.id { Image(systemName: "checkmark").font(.footnote.weight(.semibold)).foregroundStyle(Palette.ink) } }
                                .contentShape(Rectangle())
                        }
                    }
                    if models.isEmpty { TextField("模型 ID", text: $model).textInputAutocapitalization(.never).autocorrectionDisabled() }
                }
                .groupedRow()
            }
            .groupedList()
            .navigationTitle(service.name)
            .navigationBarTitleDisplayMode(.inline)
            .steadyBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("使用") { apply(chosen, model.isEmpty ? nil : model); dismiss() }.disabled(config.needsModel && model.isEmpty)
                }
            }
        }
        .inkTint()
        .remoteDetents()
        .onAppear { if model.isEmpty { model = models.first?.id ?? "" } }
    }
}
