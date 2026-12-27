import SwiftUI

/// What the agent on the computer lets be chosen for a session: its model, how hard it thinks,
/// what it may do without asking, and whatever else it has. Changed there, at once.
struct RemoteOptionsSheet: View {
    let model: RemoteSessionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.selections.isEmpty {
                    Text("这个智能体没有可以在这里切换的选项。").foregroundStyle(Palette.secondary).groupedRow()
                }
                RemoteSelectionSections(selections: model.selections) { selection, option in
                    Task { await model.select(selection, option) }
                }
            }
            .groupedList()
            .disabled(model.working || !model.canChoose)
            .navigationTitle("模型与权限")
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
        }
        .inkTint()
        .presentationDetents([.medium, .large])
    }
}

/// A section per setting, its choices in rows; a switch is one row.
struct RemoteSelectionSections: View {
    let selections: [RemoteSelection]
    let pick: (RemoteSelection, String?) -> Void

    var body: some View {
        let toggles = selections.filter(\.toggle)
        ForEach(selections.filter { !$0.toggle }) { selection in
            // A long list of models comes in the groups the agent sorts them by.
            ForEach(groups(selection.options), id: \.name) { group in
                Section {
                    ForEach(group.options) { option in row(option, on: selection.chosen.contains(option.id)) { pick(selection, option.id) } }
                } header: {
                    Text(group.name ?? selection.name)
                } footer: {
                    if let locked = selection.locked, !locked.isEmpty { Text(locked) }
                }
                .disabled(selection.locked != nil)
                .groupedRow()
            }
        }
        if !toggles.isEmpty {
            Section {
                ForEach(toggles) { selection in
                    Toggle(selection.name, isOn: Binding(get: { !selection.chosen.isEmpty }, set: { _ in pick(selection, nil) }))
                        .disabled(selection.locked != nil)
                }
            }
            .groupedRow()
        }
    }

    private func groups(_ options: [RemoteSelection.Option]) -> [(name: String?, options: [RemoteSelection.Option])] {
        var order: [String?] = []
        var byName: [String?: [RemoteSelection.Option]] = [:]
        for option in options {
            if byName[option.group] == nil { order.append(option.group) }
            byName[option.group, default: []].append(option)
        }
        return order.map { ($0, byName[$0] ?? []) }
    }

    private func row(_ option: RemoteSelection.Option, on: Bool, pick: @escaping () -> Void) -> some View {
        Button { Haptics.select(); pick() } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(option.label).font(.callout).foregroundStyle(Palette.ink)
                        // What lets the agent act without asking says so, as it does on the computer.
                        if ["warning", "danger"].contains(option.tone) {
                            Image(systemName: "exclamationmark.triangle").font(.caption)
                                .foregroundStyle(option.tone == "danger" ? Palette.removed : Palette.waiting).accessibilityHidden(true)
                        }
                    }
                    if let detail = option.detail, !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(Palette.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if on { Image(systemName: "checkmark").font(.footnote.weight(.semibold)).foregroundStyle(Palette.ink) }
            }
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Where a remote session lives: its agent, its computer, its folder, and how full its context is.
/// The system's own grouped list, as the pages of 设置 are.
struct RemoteInfoSheet: View {
    let model: RemoteSessionModel
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let meta = model.meta {
                    Section {
                        LabeledContent("智能体", value: meta.agentTag)
                        LabeledContent("电脑") {
                            HStack(spacing: 6) {
                                if meta.deviceOnline { StatusDot(state: .running) }
                                Text(app.remote.deviceName(of: meta) + (meta.deviceOnline ? "" : String(localized: "（离线）")))
                            }
                        }
                        LabeledContent("项目", value: app.remote.place(of: meta))
                        if let branch = meta.branch, !branch.isEmpty { LabeledContent("分支", value: branch) }
                        if let label = model.modelLabel { LabeledContent("模型", value: label) }
                        if let label = model.permissionLabel { LabeledContent("权限", value: label) }
                        if let device = model.device { LabeledContent("连接", value: RemoteDeviceText.route(device)) }
                    }
                    if let usage = model.usage { RemoteUsageSection(usage: usage) }
                    if let cwd = meta.cwd, !cwd.isEmpty {
                        Section("目录") {
                            Text(cwd).font(.footnote.monospaced()).textSelection(.enabled)
                        }
                    }
                    Section {
                        Button { copyToPasteboard(meta.own); app.showToast(String(localized: "已复制"), tone: .success) } label: {
                            Label("复制会话 ID", systemImage: "doc.on.doc")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("会话信息")
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
        }
        .inkTint()
        .presentationDetents([.medium, .large])
    }
}

private struct RemoteUsageSection: View {
    let usage: RemoteUsage

    var body: some View {
        Section("用量") {
            if let used = usage.used {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("上下文") {
                        Text(usage.limit.map { "\(used.formatted(.number.notation(.compactName))) / \($0.formatted(.number.notation(.compactName)))" } ?? used.formatted(.number.notation(.compactName)))
                            .monospacedDigit()
                    }
                    if let fraction = usage.fraction { ProgressView(value: fraction).tint(fraction > 0.85 ? Palette.waiting : Palette.ink) }
                }
            }
            if let cost = usage.cost, cost > 0 { LabeledContent("费用", value: cost.formatted(.currency(code: "USD").precision(.fractionLength(2...4)))) }
        }
    }
}

/// The session's folder on the computer: folders to walk and files to read, in a plain list like
/// the Files app's: folders can be made, files are only read, and nothing is kept on the phone.
struct RemoteFilesSheet: View {
    let deviceId: String
    let root: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            RemoteDirectoryPage(deviceId: deviceId, root: root, path: root, title: RemoteFileLinks.displayName(root))
                .closeButton(dismiss)
                .navigationDestination(for: RemoteFileEntry.self) { entry in
                    if entry.isDirectory {
                        RemoteDirectoryPage(deviceId: deviceId, root: root, path: entry.path, title: entry.name)
                            .closeButton(dismiss)
                    } else {
                        RemoteFileView(file: .device(deviceId: deviceId, root: root, path: entry.path), size: entry.size, close: { dismiss() })
                    }
                }
        }
        .inkTint()
    }
}

struct RemoteDirectoryPage: View {
    let deviceId: String
    let root: String
    let path: String
    let title: String
    @Environment(AppModel.self) private var app
    @State private var entries: [RemoteFileEntry]?
    @State private var failure: String?
    @State private var query = ""
    /// What the computer found further down, for the query it was asked.
    @State private var found: (query: String, entries: [RemoteFileEntry], truncated: Bool)?
    @State private var searching = false
    @State private var naming = false
    @State private var folderName = ""

    private var needle: String { query.trimmingCharacters(in: .whitespaces) }
    private var shown: [RemoteFileEntry] {
        guard let entries else { return [] }
        return needle.isEmpty ? entries : entries.filter { $0.name.localizedCaseInsensitiveContains(needle) }
    }
    /// In the folders below: what is listed here already is not said twice.
    private var below: [RemoteFileEntry] {
        guard !needle.isEmpty, let found else { return [] }
        let here = Set(shown.map(\.path))
        return found.entries.filter { !here.contains($0.path) }
    }

    /// The folder as it reads from the project's root: `web-app/src/pages`.
    private var location: String {
        let base = RemoteFileLinks.displayName(root)
        guard path.hasPrefix(root), path.count > root.count else { return base }
        return base + path.dropFirst(root.count)
    }

    var body: some View {
        List {
            if entries != nil {
                if !shown.isEmpty || needle.isEmpty {
                    Section {
                        ForEach(shown) { row($0) }
                    } header: {
                        Label(location, systemImage: "laptopcomputer")
                            .font(.footnote)
                            .textCase(nil)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                if !below.isEmpty {
                    Section {
                        ForEach(below) { row($0, where: place(of: $0)) }
                    } header: {
                        Text("下级文件夹里").font(.footnote).textCase(nil)
                    } footer: {
                        if found?.truncated == true { Text("结果很多，只列出一部分。多写几个字能找得更准。") }
                    }
                }
                if searching { HStack { Spacer(); ProgressView(); Spacer() }.listRowSeparator(.hidden) }
            }
        }
        .listStyle(.plain)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "按名字找文件")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .overlay { RemoteFolderState(entries: entries, shown: shown.isEmpty && below.isEmpty && !searching, query: query, failure: failure) { Task { await load() } } }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { folderName = ""; naming = true } label: { Image(systemName: "folder.badge.plus") }
                    .disabled(entries == nil)
                    .accessibilityLabel("新建文件夹")
            }
        }
        .task { if entries == nil { await load() } }
        .task(id: needle) { await search(needle) }
        .refreshable { await load() }
        .alert("新建文件夹", isPresented: $naming) {
            TextField("名称", text: $folderName).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("新建") { Task { await make() } }
                .alertActionDisabled(!RemoteFolder.canBeName(folderName))
        }
    }

    private func row(_ entry: RemoteFileEntry, where place: String? = nil) -> some View {
        NavigationLink(value: entry) { RemoteFileRow(entry: entry, place: place) }
            .contextMenu {
                Button { copyToPasteboard(entry.path) } label: { Label("复制路径", systemImage: "doc.on.doc") }
            }
    }

    /// The folder a find is in, from this one.
    private func place(of entry: RemoteFileEntry) -> String {
        let folder = RemoteFileLinks.folder(of: entry.path, root: nil) ?? ""
        guard folder.hasPrefix(path), folder.count > path.count else { return folder }
        return String(folder.dropFirst(path.count).drop { $0 == "/" || $0 == "\\" })
    }

    private func load() async {
        failure = nil
        do { entries = try await RemoteFolder.list(path, on: deviceId).entries } catch {
            let problem = RemoteError(error)
            if problem.kind != .cancelled { failure = problem.message }
        }
    }

    private func search(_ needle: String) async {
        guard !needle.isEmpty else { found = nil; searching = false; return }
        searching = true
        defer { if !Task.isCancelled { searching = false } }
        // While it is still being typed, what is in this folder is already there to see.
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        guard let result = try? await RemoteFolder.search(needle, in: path, on: deviceId), !Task.isCancelled else { return }
        found = (needle, result.entries, result.truncated)
    }

    private func make() async {
        let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try await RemoteFolder.make(name, in: path, on: deviceId)
            await load()
        } catch { app.showToast(RemoteError(error).message, tone: .warning) }
    }
}

/// A folder of a computer, its folders first.
enum RemoteFolder {
    @MainActor
    static func list(_ path: String, on deviceId: String) async throws -> (path: String, parent: String?, entries: [RemoteFileEntry]) {
        let value = try await RemoteStore.shared.links.call(deviceId, RemoteService.device, "fs_list", ["dir_path": .string(path)])
        let entries = value["entries"].array.compactMap(RemoteFileEntry.init).sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return (value["path"].string ?? path, value["parent"].string, entries)
    }

    /// Files and folders under `path` whose names fit, however deep.
    @MainActor
    static func search(_ query: String, in path: String, on deviceId: String, most: Int = 100) async throws -> (entries: [RemoteFileEntry], truncated: Bool) {
        let value = try await RemoteStore.shared.links.call(deviceId, RemoteService.device, "fs_search", [
            "cwd": .string(path), "query": .string(query), "max_results": .number(Double(most)),
        ], timeout: .seconds(45))
        let root = value["root"].string ?? path
        let entries = value["entries"].array.compactMap(RemoteFileEntry.init).map { entry in
            var entry = entry
            entry.path = RemoteFileLinks.resolve(entry.path, root: root)
            return entry
        }
        return (entries, value["truncated"].bool ?? false)
    }

    /// Makes a folder and says where it is.
    @MainActor
    static func make(_ name: String, in path: String, on deviceId: String) async throws -> String {
        let target = join(path, name)
        let value = try await RemoteStore.shared.links.call(deviceId, RemoteService.device, "fs_mkdir", ["dir_path": .string(target)])
        RemoteStats.record("mkdir")
        return value["path"].string ?? target
    }

    /// `path` and `name` with the separator that computer uses.
    static func join(_ path: String, _ name: String) -> String {
        let separator = path.contains("\\") && !path.contains("/") ? "\\" : "/"
        return (path.hasSuffix(separator) ? path : path + separator) + name
    }

    static func canBeName(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
    }
}

/// What a folder's page says while it has nothing to list.
struct RemoteFolderState: View {
    let entries: [RemoteFileEntry]?
    let shown: Bool
    var query = ""
    let failure: String?
    let retry: () -> Void

    var body: some View {
        if let failure {
            ContentUnavailableView {
                Label("读不到这个文件夹", systemImage: "exclamationmark.triangle")
            } description: {
                Text(failure)
            } actions: {
                Button("重试", action: retry)
            }
        } else if let entries {
            if entries.isEmpty {
                ContentUnavailableView("空文件夹", systemImage: "folder")
            } else if shown, !query.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        } else {
            ProgressView()
        }
    }
}

struct RemoteFileRow: View {
    let entry: RemoteFileEntry
    /// The folder it is in, where the list mixes several.
    var place: String?

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: entry.symbol)
                .font(.title3)
                .foregroundStyle(entry.isDirectory ? Palette.ink : Palette.secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).font(.body).foregroundStyle(Palette.ink).lineLimit(1).truncationMode(.middle)
                if let place, !place.isEmpty {
                    Text(place).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.head)
                } else if let note { Text(note).font(.caption).foregroundStyle(Palette.secondary) }
            }
        }
        .padding(.vertical, 4)
    }

    /// 「12 KB · 3天前」 for a file, when it changed for a folder.
    private var note: String? {
        let size = entry.isDirectory ? nil : entry.size.map { Int64($0).formatted(.byteCount(style: .file)) }
        let changed = entry.modified.map { TimelineFormat.clock($0) }
        let parts = [size, changed].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
