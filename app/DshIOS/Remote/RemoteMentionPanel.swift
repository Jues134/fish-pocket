import SwiftUI

/// What an `@` can point at from where the message is written: the sessions, projects, agents and
/// computers this phone knows, and the files of the session's folder, asked of its computer.
@MainActor
@Observable
final class RemoteMentionFinder {
    enum Kind: String, CaseIterable, Identifiable {
        case all, session, project, file, agent, device
        var id: Self { self }
        var title: LocalizedStringKey {
            switch self {
            case .all: "全部"
            case .session: "会话"
            case .project: "项目"
            case .file: "文件"
            case .agent: "智能体"
            case .device: "电脑"
            }
        }
    }

    struct Option: Identifiable, Hashable {
        let mention: RemoteMention
        let detail: String
        let symbol: String
        var id: String { mention.id }
    }

    var kind = Kind.all
    private(set) var files: [Option] = []
    private(set) var searching = false
    /// Whether the computer the agent runs on has `orches`, which the agent reaches the rest with; nil while unknown.
    private(set) var ready: Bool?

    /// What is offered for the words typed so far, a few of each kind when all are shown.
    func options(_ query: String, deviceId: String, session: String?, store: RemoteStore) -> [Option] {
        let most = kind == .all ? 4 : 40
        func fits(_ words: String...) -> Bool { query.isEmpty || words.contains { $0.localizedCaseInsensitiveContains(query) } }
        // Agents reach other computers through the account's server; a computer connected directly knows only itself.
        let devices = store.devices.filter { $0.id == deviceId || $0.link == .account }.sorted { ($0.id == deviceId ? 0 : 1) < ($1.id == deviceId ? 0 : 1) }
        let known = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func make(_ target: RemoteMention.Target, _ label: String, _ device: RemoteDevice, _ detail: String, _ symbol: String) -> Option {
            Option(mention: RemoteMention(target: target, label: label.replacingOccurrences(of: "\n", with: " "), deviceId: device.id, deviceName: device.name,
                                          encrypted: device.link == .account && device.encrypted), detail: detail, symbol: symbol)
        }
        var all: [Option] = []
        if kind == .all || kind == .session {
            all += store.listed().lazy.filter { $0.id != session && known[$0.deviceId] != nil && fits($0.displayTitle, $0.agentTag) }.prefix(most).map { item in
                make(.session(id: item.own, agent: item.agentType, agentName: item.agentTag, cwd: item.cwd), String(item.displayTitle.prefix(40)), known[item.deviceId]!,
                     "\(item.agentTag) · \(store.place(of: item))", "bubble.left")
            }
        }
        if kind == .all || kind == .project {
            all += store.projects.lazy.filter { known[$0.deviceId] != nil && fits($0.name, $0.path) }.sorted { ($0.deviceId == deviceId ? 0 : 1) < ($1.deviceId == deviceId ? 0 : 1) }.prefix(most).map { item in
                make(.project(cwd: item.path), item.name, known[item.deviceId]!, "\(known[item.deviceId]!.name) · \(item.path)", "folder")
            }
        }
        if kind == .all || kind == .file { all += files.prefix(most) }
        if kind == .all || kind == .agent {
            all += store.agents.lazy.filter { $0.installed && $0.enabled && known[$0.deviceId] != nil && fits($0.name, $0.type) }.prefix(most).map { item in
                make(.agent(id: item.type, name: item.name), "\(item.name) · \(known[item.deviceId]!.name)", known[item.deviceId]!, String(localized: "在这台电脑上开新会话派活"), "cpu")
            }
        }
        if kind == .all || kind == .device {
            all += devices.filter { fits($0.name) }.prefix(most).map { make(.device(platform: $0.platform, online: $0.online), $0.name, $0, RemoteDeviceText.status($0), $0.symbol) }
        }
        return distinct(all)
    }

    /// Two things of one name in one message could not be told apart: the second says which
    /// computer it is on, or, on the same one, its folder or a number.
    private func distinct(_ options: [Option]) -> [Option] {
        var seen: [String: String] = [:]
        return options.map { option in
            let name = option.mention.label
            guard let other = seen[name] else { seen[name] = option.mention.deviceId; return option }
            var mention = option.mention, number = 2
            if case .file(let path, _) = mention.target { mention.label = path } else if other != mention.deviceId { mention.label = "\(name) (\(mention.deviceName))" }
            while seen[mention.label] != nil { mention.label = "\(name) (\(number))"; number += 1 }
            seen[mention.label] = mention.deviceId
            return Option(mention: mention, detail: option.detail, symbol: option.symbol)
        }
    }

    func findFiles(_ query: String, deviceId: String, cwd: String?, store: RemoteStore) async {
        guard kind == .all || kind == .file, let cwd, !cwd.isEmpty, let device = store.device(deviceId), device.usable else { files = []; return }
        searching = true
        defer { if !Task.isCancelled { searching = false } }
        if !query.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
        guard !Task.isCancelled else { return }
        let entries = query.isEmpty ? try? await RemoteFolder.list(cwd, on: deviceId).entries : try? await RemoteFolder.search(query, in: cwd, on: deviceId, most: 40).entries
        guard !Task.isCancelled else { return }
        files = (entries ?? []).map { entry in
            let place = RemoteFileLinks.folder(of: entry.path, root: nil) ?? ""
            let detail = place.hasPrefix(cwd) ? String(place.dropFirst(cwd.count).drop { $0 == "/" || $0 == "\\" }) : place
            return Option(mention: RemoteMention(target: .file(path: entry.path, folder: entry.isDirectory), label: entry.name, deviceId: deviceId, deviceName: device.name,
                                                 encrypted: device.link == .account && device.encrypted),
                          detail: detail.isEmpty ? RemoteFileLinks.displayName(cwd) : detail, symbol: entry.symbol)
        }
    }

    func check(deviceId: String, store: RemoteStore) async {
        guard ready == nil, let device = store.device(deviceId), device.owner == nil else { return }
        guard let value = try? await store.links.call(deviceId, RemoteService.device, "get_orches_setup_status") else { return }
        ready = RemoteOrchesStatus(value).ready
    }
}

/// The list over the input while an `@` is being typed.
struct RemoteMentionPanel: View {
    @Bindable var finder: RemoteMentionFinder
    let query: String
    let deviceId: String
    let cwd: String?
    let session: String?
    let pick: (RemoteMention) -> Void
    /// To the page that puts `orches` on the computer.
    let setUp: () -> Void
    @Environment(AppModel.self) private var app
    @State private var height: CGFloat = 220

    var body: some View {
        let options = finder.options(query, deviceId: deviceId, session: session, store: app.remote)
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(RemoteMentionFinder.Kind.allCases) { kind in
                        Button { Haptics.select(); finder.kind = kind } label: {
                            Text(kind.title).font(.footnote.weight(finder.kind == kind ? .semibold : .regular))
                                .foregroundStyle(finder.kind == kind ? Palette.onInk : Palette.secondary)
                                .padding(.horizontal, 12).frame(minHeight: 32)
                                .background { if finder.kind == kind { Capsule().fill(Palette.ink) } }
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(finder.kind == kind ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 10)
            }
            .padding(.top, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(options) { option in row(option) }
                    if options.isEmpty {
                        HStack(spacing: 8) {
                            if finder.searching { ProgressView().controlSize(.small) }
                            Text(finder.searching ? "正在查找…" : "没有找到").font(.subheadline).foregroundStyle(Palette.secondary)
                        }
                        .padding(.horizontal, 16).frame(minHeight: 44)
                    }
                    if finder.ready == false {
                        Button(action: setUp) {
                            Text("这台电脑还没有装编排工具，智能体看得到引用，但访问不了别的会话和电脑。**去安装**")
                                .font(.caption).foregroundStyle(Palette.secondary).multilineTextAlignment(.leading)
                                .padding(.horizontal, 16).padding(.vertical, 8)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .frame(height: min(height, 220))
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Palette.grouped, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .task(id: "\(finder.kind)/\(query)") { await finder.findFiles(query, deviceId: deviceId, cwd: cwd, store: app.remote) }
        .task { await finder.check(deviceId: deviceId, store: app.remote) }
    }

    private func row(_ option: RemoteMentionFinder.Option) -> some View {
        Button { Haptics.select(); pick(option.mention) } label: {
            HStack(spacing: 12) {
                Image(systemName: option.symbol).font(.subheadline).foregroundStyle(Palette.secondary).frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.mention.label).font(.subheadline.weight(.medium)).foregroundStyle(Palette.ink).lineLimit(1).truncationMode(.middle)
                    if !option.detail.isEmpty { Text(option.detail).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.middle) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
