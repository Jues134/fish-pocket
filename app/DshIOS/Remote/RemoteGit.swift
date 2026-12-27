import SwiftUI

/// One changed file as `git status` on the computer lists it.
struct RemoteGitEntry: Identifiable, Hashable {
    enum Place: Hashable { case conflict, staged, changed, untracked }

    /// From the repository's root.
    let path: String
    /// What it was called before, when it was renamed or copied.
    let original: String?
    let place: Place
    /// `M`, `A`, `D`, `R`, `C`, `T`, `U`, `?`.
    let code: String
    var id: String { "\(place)\u{1f}\(path)" }
    var name: String { RemoteFileLinks.displayName(path) }
    /// git writes an untracked folder as `build/`: what is in it is not listed.
    var isFolder: Bool { path.hasSuffix("/") }

    var directory: String {
        let path = isFolder ? String(path.dropLast()) : path
        return path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    var label: LocalizedStringKey {
        switch (place, code) {
        case (.conflict, _): "冲突"
        case (.untracked, _): "未跟踪"
        case (_, "A"): "新增"
        case (_, "D"): "删除"
        case (_, "R"): "重命名"
        case (_, "C"): "复制"
        default: "修改"
        }
    }

    /// A file staged and then changed again is in both lists.
    static func read(_ json: JSON) -> [RemoteGitEntry] {
        guard let path = json["path"].string, !path.isEmpty else { return [] }
        let original = json["orig_path"].string
        func entry(_ place: Place, _ code: String?) -> RemoteGitEntry {
            RemoteGitEntry(path: path, original: original, place: place, code: (code ?? "").trimmingCharacters(in: .whitespaces))
        }
        if json["conflicted"].bool == true { return [entry(.conflict, "U")] }
        if json["untracked"].bool == true { return [entry(.untracked, "?")] }
        var entries: [RemoteGitEntry] = []
        if json["staged"].bool == true { entries.append(entry(.staged, json["index"].string)) }
        if json["unstaged"].bool == true { entries.append(entry(.changed, json["worktree"].string)) }
        return entries
    }
}

/// The state of the repository a session's folder is in.
struct RemoteGitStatus: Equatable {
    var repository: Bool
    var branch: String?
    var upstream: String?
    var ahead: Int
    var behind: Int
    var entries: [RemoteGitEntry]

    init(_ json: JSON) {
        repository = json["is_repo"].bool ?? false
        branch = json["detached"].bool == true ? nil : json["branch"].string
        upstream = json["upstream"].string
        ahead = json["ahead"].int ?? 0
        behind = json["behind"].int ?? 0
        entries = json["entries"].array.flatMap(RemoteGitEntry.read)
    }
}

/// `git diff`'s text as the lines the diff view draws.
enum RemoteGitDiff {
    static func lines(_ diff: String) -> [DiffLine] {
        var lines: [DiffLine] = []
        // Before the first `@@` are git's own headers: `diff --git`, `index`, `---`, `+++`.
        var inside = false
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") { inside = false; continue }
            if line.hasPrefix("@@") {
                if !lines.isEmpty { lines.append(DiffLine(kind: .gap, text: "")) }
                inside = true
                continue
            }
            guard inside else { continue }
            switch line.first {
            case "+": lines.append(DiffLine(kind: .added, text: String(line)))
            case "-": lines.append(DiffLine(kind: .removed, text: String(line)))
            case " ": lines.append(DiffLine(kind: .context, text: String(line)))
            // 「\ No newline at end of file」, and the empty piece after the last line.
            default: break
            }
        }
        return lines
    }
}

/// What has changed: the files the loaded turns wrote, as the agent's own edits show them, and
/// the repository's state as git on the computer sees it, whoever made the changes.
struct RemoteChangesSheet: View {
    let model: RemoteSessionModel
    @Environment(\.dismiss) private var dismiss
    @State private var side = Side.session

    private enum Side: Hashable { case session, git }

    var body: some View {
        NavigationStack {
            Group {
                switch side {
                case .session: RemoteTurnChanges(model: model)
                case .git: RemoteGitPage(deviceId: model.deviceId, cwd: model.cwd ?? "")
                }
            }
            .background(Palette.background)
            .navigationTitle("改动")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("改动", selection: $side) {
                        Text("这个会话").tag(Side.session)
                        Text(verbatim: "Git").tag(Side.git)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
            }
            .closeButton(dismiss)
            .navigationDestination(for: FileChange.self) { change in
                ScrollView { DiffLinesView(lines: change.lines, wrap: true).padding(12) }
                    .background(Palette.background)
                    .navigationTitle(change.name)
                    .navigationBarTitleDisplayMode(.inline)
            }
            .navigationDestination(for: RemoteGitEntry.self) { RemoteGitDiffPage(deviceId: model.deviceId, cwd: model.cwd ?? "", entry: $0) }
            .navigationDestination(for: RemoteGitFile.self) { file in
                if file.isFolder {
                    RemoteDirectoryPage(deviceId: model.deviceId, root: file.path, path: file.path, title: RemoteFileLinks.displayName(file.path))
                } else {
                    RemoteFileView(file: .device(deviceId: model.deviceId, root: nil, path: file.path))
                }
            }
            .navigationDestination(for: RemoteFileEntry.self) { entry in
                if entry.isDirectory {
                    RemoteDirectoryPage(deviceId: model.deviceId, root: entry.path, path: entry.path, title: entry.name)
                } else {
                    RemoteFileView(file: .device(deviceId: model.deviceId, root: nil, path: entry.path), size: entry.size)
                }
            }
        }
        .inkTint()
        .onChange(of: side) { _, side in if side == .git { RemoteStats.record("git") } }
    }
}

/// A folder's Git on its own, as the computer's page opens it for a project.
struct RemoteGitSheet: View {
    let deviceId: String
    let cwd: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            RemoteGitPage(deviceId: deviceId, cwd: cwd)
                .background(Palette.background)
                .navigationTitle(RemoteProjectFolders.name(of: cwd))
                .navigationBarTitleDisplayMode(.inline)
                .closeButton(dismiss)
                .navigationDestination(for: RemoteGitEntry.self) { RemoteGitDiffPage(deviceId: deviceId, cwd: cwd, entry: $0) }
                .navigationDestination(for: RemoteGitFile.self) { file in
                    if file.isFolder {
                        RemoteDirectoryPage(deviceId: deviceId, root: file.path, path: file.path, title: RemoteFileLinks.displayName(file.path))
                    } else {
                        RemoteFileView(file: .device(deviceId: deviceId, root: nil, path: file.path))
                    }
                }
                .navigationDestination(for: RemoteFileEntry.self) { entry in
                    if entry.isDirectory {
                        RemoteDirectoryPage(deviceId: deviceId, root: entry.path, path: entry.path, title: entry.name)
                    } else {
                        RemoteFileView(file: .device(deviceId: deviceId, root: nil, path: entry.path), size: entry.size)
                    }
                }
        }
        .inkTint()
        .task { RemoteStats.record("git") }
    }
}

private struct RemoteTurnChanges: View {
    let model: RemoteSessionModel

    var body: some View {
        let changes = FileChange.collect(model.blocks, root: model.cwd)
        if changes.isEmpty {
            ContentUnavailableView("还没有改动", systemImage: "doc.text.magnifyingglass", description: Text("智能体改过的文件会显示在这里。"))
        } else {
            List {
                Section {
                    ForEach(changes) { change in
                        NavigationLink(value: change) { ChangedFileRow(change: change) }
                            .contextMenu {
                                Button { copyToPasteboard(change.path) } label: { Label("复制路径", systemImage: "doc.on.doc") }
                            }
                    }
                } header: {
                    HStack(spacing: 8) {
                        Text("\(changes.count) 个文件")
                        ChangeCounts(added: changes.reduce(0) { $0 + $1.added }, removed: changes.reduce(0) { $0 + $1.removed })
                    }
                    .font(.footnote)
                    .textCase(nil)
                }
                .groupedRow()
            }
            .groupedList()
        }
    }
}

/// A file git does not follow, opened where it is.
private struct RemoteGitFile: Hashable { let path: String; let isFolder: Bool }

private struct RemoteGitPage: View {
    let deviceId: String
    let cwd: String
    @Environment(AppModel.self) private var app
    @State private var status: RemoteGitStatus?
    /// The repository's root, which the paths start from; the session's folder may be inside it.
    @State private var root: String?
    @State private var failure: String?

    var body: some View {
        List {
            if let status, status.repository {
                Section {
                    LabeledContent("分支", value: status.branch ?? String(localized: "没有在分支上"))
                    if let upstream = status.upstream {
                        LabeledContent("上游") {
                            HStack(spacing: 8) {
                                Text(upstream).lineLimit(1).truncationMode(.middle)
                                if status.ahead > 0 { Text(verbatim: "↑\(status.ahead)").monospacedDigit().accessibilityLabel("领先 \(status.ahead) 个提交") }
                                if status.behind > 0 { Text(verbatim: "↓\(status.behind)").monospacedDigit().accessibilityLabel("落后 \(status.behind) 个提交") }
                            }
                        }
                    }
                }
                .groupedRow()
                section("有冲突", .conflict, status)
                section("已暂存", .staged, status)
                section("未暂存", .changed, status)
                section("未跟踪", .untracked, status)
            }
        }
        .groupedList()
        .overlay { if let word { word } }
        .task { if status == nil { await load() } }
        .refreshable { await load() }
    }

    private var word: AnyView? {
        if let failure, status == nil {
            return AnyView(ContentUnavailableView {
                Label("读不到 Git 状态", systemImage: "exclamationmark.triangle")
            } description: { Text(failure) } actions: { Button("重试") { Task { await load() } } })
        }
        guard let status else { return AnyView(ProgressView()) }
        if !status.repository { return AnyView(ContentUnavailableView("不是 Git 仓库", systemImage: "arrow.triangle.branch", description: Text("这个会话的文件夹没有用 Git 管理。"))) }
        if status.entries.isEmpty { return AnyView(ContentUnavailableView("没有未提交的改动", systemImage: "checkmark.circle")) }
        return nil
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, _ place: RemoteGitEntry.Place, _ status: RemoteGitStatus) -> some View {
        let entries = status.entries.filter { $0.place == place }
        if !entries.isEmpty {
            Section {
                ForEach(entries) { entry in
                    link(entry)
                        .contextMenu {
                            Button { copyToPasteboard(entry.path) } label: { Label("复制路径", systemImage: "doc.on.doc") }
                        }
                }
            } header: {
                HStack(spacing: 6) { Text(title); Text(verbatim: "\(entries.count)").monospacedDigit() }.textCase(nil)
            }
            .groupedRow()
        }
    }

    @ViewBuilder
    private func link(_ entry: RemoteGitEntry) -> some View {
        // git has no diff for what it does not follow: the file itself is what there is to see.
        if entry.place == .untracked {
            NavigationLink(value: RemoteGitFile(path: RemoteFolder.join(root ?? cwd, entry.path), isFolder: entry.isFolder)) { row(entry) }
        } else {
            NavigationLink(value: entry) { row(entry) }
        }
    }

    private func row(_ entry: RemoteGitEntry) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).font(.callout).foregroundStyle(Palette.ink).lineLimit(1).truncationMode(.middle)
                if let original = entry.original {
                    Text("原来是 \(original)").font(.caption).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.head)
                } else if !entry.directory.isEmpty {
                    Text(entry.directory).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 8)
            Text(entry.label).font(.footnote)
                .foregroundStyle(entry.place == .conflict ? Palette.waiting : entry.code == "D" ? Palette.removed : entry.code == "A" ? Palette.added : Palette.secondary)
        }
        .frame(minHeight: 34)
    }

    private func load() async {
        failure = nil
        do {
            let value = try await app.remote.links.call(deviceId, RemoteService.device, "git_status", ["cwd": .string(cwd)])
            let next = RemoteGitStatus(value)
            if next.entries.contains(where: { $0.place == .untracked }), root == nil { root = await findRoot() }
            status = next
        } catch {
            let problem = RemoteError(error)
            if problem.kind != .cancelled { failure = problem.message }
        }
    }

    /// The closest folder upwards that holds `.git`.
    private func findRoot() async -> String? {
        var folder = cwd
        for _ in 0..<12 {
            if (try? await app.remote.links.call(deviceId, RemoteService.device, "fs_stat", ["path": .string(RemoteFolder.join(folder, ".git"))])) != nil { return folder }
            guard let up = RemoteFileLinks.folder(of: folder, root: nil), up != folder, !up.isEmpty else { return nil }
            folder = up
        }
        return nil
    }
}

private struct RemoteGitDiffPage: View {
    let deviceId: String
    let cwd: String
    let entry: RemoteGitEntry
    @Environment(AppModel.self) private var app
    @State private var lines: [DiffLine]?
    @State private var truncated = false
    @State private var failure: String?

    var body: some View {
        Group {
            if let lines, !lines.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        DiffLinesView(lines: lines, wrap: true)
                        if truncated { Text("改动很多，只显示开头的一部分。").font(.footnote).foregroundStyle(Palette.secondary).padding(.horizontal, 6) }
                    }
                    .padding(12)
                }
                .refreshable { await load() }
            } else if lines != nil {
                ContentUnavailableView("没有可以显示的文字改动", systemImage: "doc", description: Text("可能是二进制文件，或者只改了名字、权限。"))
            } else if let failure {
                ContentUnavailableView {
                    Label("读不到改动", systemImage: "exclamationmark.triangle")
                } description: { Text(failure) } actions: { Button("重试") { Task { await load() } } }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Palette.background)
        .navigationTitle(entry.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        failure = nil
        do {
            let value = try await app.remote.links.call(deviceId, RemoteService.device, "git_diff", [
                // From the root whatever folder the session is in, and as written: not a pattern.
                "cwd": .string(cwd), "file_path": .string(":(top,literal)" + entry.path), "staged": .bool(entry.place == .staged),
            ], timeout: .seconds(60))
            truncated = value["truncated"].bool ?? false
            lines = RemoteGitDiff.lines(value["diff"].string ?? "")
        } catch {
            let problem = RemoteError(error)
            if problem.kind != .cancelled { failure = problem.message }
        }
    }
}
