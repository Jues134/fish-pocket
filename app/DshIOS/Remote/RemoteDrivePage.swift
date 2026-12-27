import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The account's cloud drive: folders to walk, files to send, look at, move, pass on and delete.
/// It is the account's, not one computer's: agents and the other apps of the account see the same.
struct RemoteDrivePage: View {
    var path = "/"
    var title: String?
    @Environment(AppModel.self) private var app
    @State private var folders: [RemoteDriveFolder] = []
    @State private var files: [RemoteDriveFile] = []
    @State private var total = 0
    @State private var quota: RemoteDriveQuota?
    @State private var loaded = false
    @State private var failure: String?
    @State private var sending: Sending?
    @State private var upload: Task<Void, Never>?
    @State private var picking = false
    @State private var choosing = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var naming: Naming?
    @State private var name = ""
    @State private var deleting: Item?
    @State private var moving: Item?
    @State private var sharing: RemoteDriveFile?
    @State private var opening: RemoteDriveFile?
    @State private var preview: URL?

    private struct Sending: Equatable { var name: String; var fraction: Double }

    fileprivate enum Item: Identifiable, Hashable {
        case file(RemoteDriveFile), folder(RemoteDriveFolder)
        var id: String { switch self { case .file(let file): file.id; case .folder(let folder): folder.id } }
        var name: String { switch self { case .file(let file): file.name; case .folder(let folder): folder.name } }
        var path: String { switch self { case .file(let file): file.path; case .folder(let folder): folder.path } }
    }

    private enum Naming: Identifiable {
        case folder, rename(Item)
        var id: String { switch self { case .folder: "folder"; case .rename(let item): item.id } }
    }

    private var drive: RemoteDrive? { app.remote.client.map(RemoteDrive.init) }

    var body: some View {
        List {
            if let sending {
                Section {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("正在上传「\(sending.name)」").font(.subheadline).foregroundStyle(Palette.ink).lineLimit(1).truncationMode(.middle)
                            ProgressView(value: sending.fraction).tint(Palette.ink)
                        }
                        Button { upload?.cancel() } label: { Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(Palette.secondary).hitTarget(36) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("取消上传")
                    }
                }
                .groupedRow()
            }
            if !folders.isEmpty || !files.isEmpty {
                Section {
                    ForEach(folders) { folder in
                        NavigationLink { RemoteDrivePage(path: folder.path, title: folder.name) } label: {
                            Label(folder.name, systemImage: "folder.fill").foregroundStyle(Palette.ink).lineLimit(1)
                        }
                        .contextMenu { if !folder.system { actions(.folder(folder)) } }
                        .swipeActions { if !folder.system { Button("删除") { deleting = .folder(folder) }.tint(Palette.swipeDestructive) } }
                    }
                    ForEach(files) { file in
                        Button { Task { await open(file) } } label: { row(file) }
                            .contextMenu { fileActions(file) }
                            .swipeActions { Button("删除") { deleting = .file(file) }.tint(Palette.swipeDestructive) }
                            .disabled(opening != nil)
                    }
                    if files.count < total { Button("显示更多") { Task { await more() } }.foregroundStyle(Palette.ink) }
                }
                .groupedRow()
            }
            if path == "/", let quota, loaded {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("已用空间") {
                            Text(quota.total > 0 ? "\(quota.used.formatted(.byteCount(style: .file))) / \(quota.total.formatted(.byteCount(style: .file)))" : quota.used.formatted(.byteCount(style: .file)))
                                .monospacedDigit()
                        }
                        if let fraction = quota.fraction { ProgressView(value: fraction).tint(fraction > 0.9 ? Palette.waiting : Palette.ink) }
                    }
                } footer: {
                    Text("云盘在你的 Agents Anywhere 账号里，文件存几天后自动删除，适合在手机和电脑之间传东西。登录同一个账号的电脑和智能体都能用。")
                }
                .groupedRow()
            }
        }
        .groupedList()
        .overlay { word }
        .navigationTitle(title ?? String(localized: "云盘"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { choosing = true } label: { Label("上传照片或视频", systemImage: "photo.on.rectangle") }
                    Button { picking = true } label: { Label("上传文件", systemImage: "doc.badge.plus") }
                    Button { name = ""; naming = .folder } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
                } label: { Image(systemName: "plus") }
                    .disabled(!loaded || sending != nil)
                    .accessibilityLabel("添加")
            }
        }
        .task { if !loaded { await load() } }
        .refreshable { await load() }
        .photosPicker(isPresented: $choosing, selection: $photos, maxSelectionCount: 10, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            send { await Self.read(items) }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { send { Self.read(urls) } }
        }
        .alert(namingTitle, isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } }), presenting: naming) { what in
            TextField("名称", text: $name).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("好") { Task { await apply(what) } }.alertActionDisabled(!RemoteFolder.canBeName(name))
        }
        .confirmationDialog(Text("删除「\(deleting?.name ?? "")」？"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { item in
            Button("删除", role: .destructive) { Task { await delete(item) } }
            Button("取消", role: .cancel) {}
        } message: { item in
            if case .folder = item { Text("文件夹里的东西会一起删掉，找不回来。") } else { Text("删掉后找不回来，分享出去的链接也会失效。") }
        }
        .sheet(item: $moving) { item in RemoteDriveMover(item: item.path, name: item.name) { target in Task { await move(item, to: target) } } }
        .sheet(item: $sharing) { RemoteDriveShareSheet(file: $0) }
        .quickLookPreview($preview)
        .onDisappear { if sending == nil { upload = nil } }
        .statsPage("remote-drive")
    }

    private var namingTitle: LocalizedStringKey { if case .rename? = naming { "重命名" } else { "新建文件夹" } }

    @ViewBuilder
    private var word: some View {
        if let failure, !loaded {
            ContentUnavailableView {
                Label("打不开云盘", systemImage: "externaldrive.badge.exclamationmark")
            } description: { Text(failure) } actions: { Button("重试") { Task { await load() } } }
        } else if !loaded {
            ProgressView()
        } else if folders.isEmpty, files.isEmpty, sending == nil, path != "/" {
            ContentUnavailableView("空文件夹", systemImage: "folder")
        } else if folders.isEmpty, files.isEmpty, sending == nil {
            ContentUnavailableView("云盘是空的", systemImage: "externaldrive", description: Text("点右上角的加号上传，或者让智能体把文件放进来。"))
        }
    }

    private func row(_ file: RemoteDriveFile) -> some View {
        HStack(spacing: 14) {
            Image(systemName: file.sealed ? "lock.doc" : RemoteFileEntry.symbol(for: file.name)).font(.title3).foregroundStyle(Palette.secondary).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).font(.body).foregroundStyle(Palette.ink).lineLimit(1).truncationMode(.middle)
                Text(note(file)).font(.caption).foregroundStyle(Palette.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if opening?.id == file.id { ProgressView() }
        }
        .contentShape(Rectangle())
    }

    private func note(_ file: RemoteDriveFile) -> String {
        let size = file.size.formatted(.byteCount(style: .file))
        guard file.ready else { return String(localized: "\(size) · 还在上传") }
        guard let expires = file.expires else { return size }
        return String(localized: "\(size) · \(expires.formatted(.relative(presentation: .named)))到期")
    }

    @ViewBuilder
    private func fileActions(_ file: RemoteDriveFile) -> some View {
        if file.ready, !file.sealed {
            Button { Task { if let copy = await fetch(file) { presentShareSheet([copy]) } } } label: { Label("分享文件", systemImage: "square.and.arrow.up") }
            Button { sharing = file } label: { Label("下载链接", systemImage: "link") }
        }
        if !file.ref.isEmpty { Button { copyToPasteboard(file.ref) } label: { Label("复制云盘路径", systemImage: "doc.on.doc") } }
        if !file.managed { actions(.file(file)) } else { Button(role: .destructive) { deleting = .file(file) } label: { Label("删除", systemImage: "trash") } }
    }

    @ViewBuilder
    private func actions(_ item: Item) -> some View {
        Button { name = item.name; naming = .rename(item) } label: { Label("重命名", systemImage: "pencil") }
        Button { moving = item } label: { Label("移动到…", systemImage: "folder") }
        Button(role: .destructive) { deleting = item } label: { Label("删除", systemImage: "trash") }
    }

    // MARK: What is done

    private func load() async {
        guard let drive else { failure = RemoteError.signedOut.message; return }
        failure = nil
        do {
            let value = try await drive.list(path)
            withAnimation { (folders, files, total) = (value.folders, value.files, value.total) }
            quota = value.quota ?? quota
            loaded = true
        } catch { report(error) }
    }

    private func more() async {
        guard let drive, let value = try? await drive.list(path, offset: files.count) else { return }
        let known = Set(files.map(\.id))
        files += value.files.filter { !known.contains($0.id) }
        total = value.total
    }

    private func open(_ file: RemoteDriveFile) async {
        guard file.ready else { return }
        guard !file.sealed else { app.showToast(String(localized: "这个文件发给电脑时加密过，只有那台电脑能打开")); return }
        if let copy = await fetch(file) { preview = copy }
    }

    private func fetch(_ file: RemoteDriveFile) async -> URL? {
        guard let drive else { return nil }
        opening = file
        defer { opening = nil }
        do {
            let copy = try await drive.download(file)
            RemoteStats.record("drive.open")
            return copy
        } catch { report(error); return nil }
    }

    private func apply(_ naming: Naming) async {
        guard let drive else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            switch naming {
            case .folder: try await drive.makeFolder(Self.join(path, name))
            case .rename(.file(let file)): try await drive.move(file, to: Self.join(path, name))
            case .rename(.folder(let folder)): try await drive.move(folder, to: Self.join(path, name))
            }
            await load()
        } catch { report(error) }
    }

    private func move(_ item: Item, to folder: String) async {
        guard let drive else { return }
        do {
            switch item {
            case .file(let file): try await drive.move(file, to: Self.join(folder, file.name))
            case .folder(let value): try await drive.move(value, to: Self.join(folder, value.name))
            }
            await load()
        } catch { report(error) }
    }

    private func delete(_ item: Item) async {
        guard let drive else { return }
        do {
            switch item {
            case .file(let file): try await drive.delete(file)
            case .folder(let folder): try await drive.delete(folder)
            }
            await load()
        } catch { report(error) }
    }

    /// One after the other: what is being sent is said by name.
    private func send(_ read: @escaping @Sendable () async -> (files: [RemoteUpload], refused: String?)) {
        guard let drive, upload == nil || sending == nil else { return }
        sending = Sending(name: String(localized: "正在读取…"), fraction: 0)
        upload = Task {
            defer { sending = nil }
            let (items, refused) = await read()
            if let refused { app.showToast(refused, tone: .warning) }
            for item in items {
                guard !Task.isCancelled else { break }
                sending = Sending(name: item.name, fraction: 0)
                do {
                    _ = try await drive.upload(item.data, .init(name: item.name, mediaType: item.mediaType, folder: path)) { fraction in
                        Task { @MainActor in if sending?.name == item.name { sending?.fraction = fraction } }
                    }
                    RemoteStats.record("drive.upload")
                } catch {
                    RemoteStats.ended("drive.upload", error)
                    report(error)
                    break
                }
            }
            await load()
            await app.remote.loadDrive()
        }
    }

    private static func read(_ urls: [URL]) -> (files: [RemoteUpload], refused: String?) {
        var files: [RemoteUpload] = [], refused: String?
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]))
            guard size?.isDirectory != true, let count = size?.fileSize, count <= RemoteDrive.most, let data = try? Data(contentsOf: url) else {
                refused = String(localized: "「\(url.lastPathComponent)」没有添加：一次最多上传 200 MB 的单个文件")
                continue
            }
            files.append(RemoteUpload(name: url.lastPathComponent, mediaType: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream", data: data))
        }
        return (files, refused)
    }

    private static func read(_ items: [PhotosPickerItem]) async -> (files: [RemoteUpload], refused: String?) {
        var files: [RemoteUpload] = [], refused: String?
        for (index, item) in items.enumerated() {
            let type = item.supportedContentTypes.first
            guard let data = try? await item.loadTransferable(type: Data.self), data.count <= RemoteDrive.most else {
                refused = String(localized: "有的照片或视频没有添加：一次最多上传 200 MB 的单个文件")
                continue
            }
            let name = "\(Date.now.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian))))-\(index + 1).\(type?.preferredFilenameExtension ?? "bin")"
            files.append(RemoteUpload(name: name, mediaType: type?.preferredMIMEType ?? "application/octet-stream", data: data))
        }
        return (files, refused)
    }

    private func report(_ error: Error) {
        let problem = RemoteError(error)
        guard problem.kind != .cancelled else { return }
        if loaded { app.showToast(problem.message, tone: .warning) } else { failure = problem.message }
    }

    static func join(_ folder: String, _ name: String) -> String { (folder.hasSuffix("/") ? folder : folder + "/") + name }
}

/// Where in the drive something goes: its folders, one level at a time.
private struct RemoteDriveMover: View {
    let item: String
    let name: String
    let pick: (String) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var path = "/"
    @State private var folders: [RemoteDriveFolder]?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if path != "/" {
                        Button { path = RemoteFileLinks.folder(of: path, root: nil) ?? "/" } label: { Label("上一级", systemImage: "arrow.turn.left.up").foregroundStyle(Palette.ink) }
                    }
                    // Not into itself, and not into what the drive keeps for its own use.
                    ForEach((folders ?? []).filter { $0.path != item && !$0.system }) { folder in
                        Button { path = folder.path } label: {
                            HStack {
                                Label(folder.name, systemImage: "folder.fill").foregroundStyle(Palette.ink).lineLimit(1)
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Palette.faint)
                            }
                        }
                    }
                } header: { Text(path == "/" ? String(localized: "云盘") : path).textCase(nil) }
                .groupedRow()
            }
            .groupedList()
            .overlay { if folders == nil { ProgressView() } }
            .navigationTitle(Text("移动「\(name)」"))
            .navigationBarTitleDisplayMode(.inline)
            .steadyBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("移到这里") { pick(path); dismiss() }.disabled((RemoteFileLinks.folder(of: item, root: nil) ?? "/") == path)
                }
            }
        }
        .inkTint()
        .task(id: path) {
            guard let client = app.remote.client else { return }
            folders = (try? await RemoteDrive(client: client).list(path))?.folders ?? []
        }
    }
}

/// Links anyone can download a file with, until they run out.
private struct RemoteDriveShareSheet: View {
    let file: RemoteDriveFile
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var links: [RemoteDriveShare]?
    @State private var hours = 24
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("有效期", selection: $hours) {
                        Text("1 小时").tag(1)
                        Text("1 天").tag(24)
                        Text("3 天").tag(72)
                        Text("7 天").tag(168)
                    }
                    .pickerValueTint()
                    Button { Task { await make() } } label: { RemoteActionLabel(title: "生成链接", icon: "link.badge.plus") }.disabled(working)
                } footer: {
                    if let failure { Text(failure).foregroundStyle(Palette.removed) } else { Text("拿到链接的人不用登录就能下载这个文件，到期自动失效。") }
                }
                .groupedRow()
                if let links, !links.isEmpty {
                    Section("已有的链接") {
                        ForEach(links) { link in
                            Button { presentShareSheet([link.url]) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(link.url.absoluteString).font(.subheadline).foregroundStyle(Palette.ink).lineLimit(1).truncationMode(.middle)
                                    Text(note(link)).font(.caption).foregroundStyle(Palette.secondary)
                                }
                            }
                            .swipeActions { Button("作废") { Task { await stop(link) } }.tint(Palette.swipeDestructive) }
                            .contextMenu {
                                Button { copyToPasteboard(link.url.absoluteString) } label: { Label("复制链接", systemImage: "doc.on.doc") }
                                Button(role: .destructive) { Task { await stop(link) } } label: { Label("作废", systemImage: "xmark") }
                            }
                        }
                    }
                    .groupedRow()
                }
            }
            .groupedList()
            .navigationTitle(file.name)
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
        }
        .inkTint()
        .remoteDetents()
        .task { await load() }
    }

    private func note(_ link: RemoteDriveShare) -> String {
        let until = link.expires.map { String(localized: "\($0.formatted(.relative(presentation: .named)))到期") } ?? ""
        return [until, String(localized: "下载过 \(link.downloads) 次")].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func load() async {
        guard let client = app.remote.client else { return }
        links = (try? await RemoteDrive(client: client).shares(of: file)) ?? links ?? []
    }

    private func make() async {
        guard let client = app.remote.client else { return }
        working = true
        defer { working = false }
        do {
            let link = try await RemoteDrive(client: client).share(file, for: hours * 3600)
            failure = nil
            links = [link] + (links ?? [])
            RemoteStats.record("drive.link")
            presentShareSheet([link.url])
        } catch { failure = RemoteError(error).message }
    }

    private func stop(_ link: RemoteDriveShare) async {
        guard let client = app.remote.client else { return }
        do {
            try await RemoteDrive(client: client).stop(link, of: file)
            links?.removeAll { $0.id == link.id }
        } catch { failure = RemoteError(error).message }
    }
}
