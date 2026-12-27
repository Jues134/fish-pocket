import SwiftUI

/// A web page a computer is serving, opened to this phone through the account's server.
struct RemotePreview: Identifiable, Hashable {
    let id: String
    let address: URL?
    let port: Int
    let host: String
    var open: Bool
    /// `starting`, `active`, `error`, `closed`.
    var status: String
    var title: String?
    var expires: Date?
    var problem: String?

    init?(_ json: JSON) {
        guard let id = json["preview_id"].string, let port = json["local_port"].int else { return nil }
        self.id = id
        self.port = port
        address = json["url"].string.flatMap(URL.init(string:))
        host = json["local_host"].string ?? "127.0.0.1"
        open = json["visibility"].string == "public"
        status = json["status"].string ?? ""
        title = json["title"].string
        expires = RemoteTime.date(json["expires_at"])
        problem = json["error"].string
    }

    var name: String { title.flatMap { $0.isEmpty ? nil : $0 } ?? "\(host):\(port)" }
    var live: Bool { status == "active" || status == "starting" }
}

/// An address of a page on the computer itself, as an agent's reply names it: `http://localhost:3000/docs`.
struct RemoteLocalAddress: Hashable {
    let port: Int
    /// The rest of it, from the `/`.
    let path: String

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "http", let host = url.host()?.lowercased(),
              ["localhost", "127.0.0.1", "0.0.0.0", "::1", "[::1]"].contains(host) || host.hasSuffix(".localhost") else { return nil }
        port = url.port ?? 80
        var rest = url.path(percentEncoded: true)
        if rest.isEmpty { rest = "/" }
        if let query = url.query(percentEncoded: true) { rest += "?" + query }
        path = rest
    }
}

/// Web pages running on the computer, seen from the phone: the ports something listens on, the
/// ones opened, and who may open them. The page passes through the account's server, so this is for
/// the account's computers only. The sheet and the computer's own page share it.
@MainActor
@Observable
final class RemotePreviewDesk {
    let deviceId: String
    private(set) var previews: [RemotePreview] = []
    private(set) var ports: [Port]?
    var failure: String?
    /// The port being opened, or the preview being changed.
    private(set) var working: String?

    struct Port: Identifiable, Hashable {
        let number: Int
        let host: String
        let process: String?
        var id: Int { number }

        init?(_ json: JSON) {
            guard let number = json["port"].int else { return nil }
            self.number = number
            host = json["host"].string ?? "127.0.0.1"
            process = json["process_name"].string
        }
    }

    private static let service = "aa.v3.Previews"

    init(deviceId: String) { self.deviceId = deviceId }

    /// What is listening there and not opened yet.
    var free: [Port] { (ports ?? []).filter { port in !previews.contains { $0.port == port.number } } }

    private func call(_ method: String, _ request: JSON = [:], again: Bool = true, timeout: Duration = .seconds(30)) async throws -> JSON {
        try await RemoteStore.shared.links.call(deviceId, Self.service, method, request, again: again, timeout: timeout)
    }

    /// Opens the port. Asked twice, the computer opens two, so when the connection goes before the
    /// answer it is looked for in the list instead, for as long as opening one takes.
    private func start(_ port: Int, _ request: JSON) async throws -> RemotePreview {
        do {
            guard let preview = RemotePreview(try await call("open", request, again: false, timeout: .seconds(60))) else { throw RemoteError.unreadable }
            return preview
        } catch where !RemoteError(error).definite {
            for _ in 0..<5 {
                try await Task.sleep(for: .seconds(1))
                let listed = try? await call("list")["previews"].array.compactMap(RemotePreview.init)
                if let made = listed?.first(where: { $0.port == port && ($0.live || $0.status == "starting") }) { return made }
            }
            throw error
        }
    }

    func load() async {
        do {
            previews = try await call("list")["previews"].array.compactMap(RemotePreview.init).filter { $0.status != "closed" }
            // Where development servers listen (3000 to 9999 unless told otherwise); beyond that a
            // computer has many of its own, and the port can be typed.
            ports = try await call("list_ports")["ports"].array.compactMap(Port.init).sorted { $0.number < $1.number }
            failure = nil
        } catch { report(error) }
    }

    func open(_ port: Int, host: String? = nil, path: String = "/") async {
        guard working == nil else { return }
        if let there = previews.first(where: { $0.port == port && $0.live }) { return await visit(there, path: path) }
        working = "\(port)"
        failure = nil
        do {
            var request: [String: JSON] = ["local_port": .number(Double(port))]
            if let host, !host.isEmpty { request["local_host"] = .string(host) }
            var preview = try await start(port, .object(request))
            // The tunnel takes a moment to come up.
            for _ in 0..<20 where preview.status == "starting" {
                try await Task.sleep(for: .milliseconds(500))
                preview = try await call("list")["previews"].array.compactMap(RemotePreview.init).first { $0.id == preview.id } ?? preview
            }
            previews.removeAll { $0.id == preview.id || $0.port == port }
            previews.insert(preview, at: 0)
            working = nil
            guard preview.status == "active" else {
                RemoteStats.record("preview.failed")
                failure = preview.problem ?? String(localized: "网页预览没有打开，请稍后再试")
                return
            }
            RemoteStats.record("preview")
            await visit(preview, path: path)
        } catch {
            working = nil
            RemoteStats.ended("preview", error)
            report(error)
        }
    }

    /// A private page asks who is there: the account's server hands out an address good once.
    func visit(_ preview: RemotePreview, path: String = "/") async {
        guard preview.live, let address = preview.address else { failure = preview.problem; return }
        guard await GuardianPrompt.ask("未成年人模式下，浏览网页要监护人输入密码。") else { return }
        working = preview.id
        defer { working = nil }
        do {
            var target = URL(string: address.absoluteString + (path == "/" ? "" : path)) ?? address
            if !preview.open, let client = RemoteStore.shared.client {
                let value = try await client.post("/previews/\(RemoteClient.escaped(preview.id))/auth-code", ["next_path": .string(path)])
                guard let page = value["redirect_url"].string.flatMap(URL.init(string:)) else { throw RemoteError.unreadable }
                target = page
            }
            RemoteExit.preview.count(from: "preview")
            InAppSafari.open(target)
        } catch { report(error) }
    }

    func change(_ preview: RemotePreview, open: Bool) async {
        working = preview.id
        defer { working = nil }
        do {
            let value = try await call("update", ["preview_id": .string(preview.id), "visibility": open ? "public" : "private"])
            if let next = RemotePreview(value), let index = previews.firstIndex(where: { $0.id == next.id }) { previews[index] = next } else { await load() }
            if open { RemoteStats.record("preview.public") }
        } catch { report(error) }
    }

    func close(_ preview: RemotePreview) async {
        do {
            _ = try await call("close", ["preview_id": .string(preview.id)])
            previews.removeAll { $0.id == preview.id }
            await load()
        } catch { report(error) }
    }

    func note(_ preview: RemotePreview) -> String {
        if preview.status == "error" { return preview.problem ?? String(localized: "没有打开") }
        let who = preview.open ? String(localized: "有链接的人都能打开") : String(localized: "只有自己能打开")
        guard let expires = preview.expires else { return who }
        return String(localized: "\(who) · \(expires.formatted(date: .omitted, time: .shortened)) 自动关掉")
    }

    private func report(_ error: Error) {
        let problem = RemoteError(error)
        if problem.kind != .cancelled { failure = problem.message }
    }
}

struct RemotePreviewSheet: View {
    let deviceId: String
    /// A page a reply named, opened as the sheet comes up.
    var wanted: RemoteLocalAddress?
    @Environment(\.dismiss) private var dismiss
    @State private var desk: RemotePreviewDesk
    @State private var typed = ""
    @State private var sharing: RemotePreview?
    @State private var began = false

    init(deviceId: String, wanted: RemoteLocalAddress? = nil) {
        self.deviceId = deviceId
        self.wanted = wanted
        _desk = State(initialValue: RemotePreviewDesk(deviceId: deviceId))
    }

    private var typedPort: Int? { Int(typed.trimmingCharacters(in: .whitespaces)).flatMap { (1...65535).contains($0) ? $0 : nil } }

    var body: some View {
        NavigationStack {
            List {
                if let failure = desk.failure {
                    Section { Label(failure, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(Palette.ink) }.groupedRow()
                }
                if !desk.previews.isEmpty {
                    Section {
                        ForEach(desk.previews) { row($0) }
                    } header: { Text("正在预览") } footer: {
                        Text("到时间会自动关掉，也可以左滑关掉。长按可以让别人也能打开。")
                    }
                    .groupedRow()
                }
                Section {
                    if desk.ports != nil {
                        ForEach(desk.free) { port in
                            Button { Task { await desk.open(port.number, host: port.host) } } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: "\(port.number)").font(.callout.monospacedDigit()).foregroundStyle(Palette.ink)
                                        if let process = port.process, !process.isEmpty { Text(process).font(.caption).foregroundStyle(Palette.secondary) }
                                    }
                                    Spacer(minLength: 8)
                                    if desk.working == "\(port.number)" { ProgressView() } else { Text("打开").font(.subheadline).foregroundStyle(Palette.secondary) }
                                }
                                .contentShape(Rectangle())
                            }
                            .disabled(desk.working != nil)
                        }
                        if desk.free.isEmpty { Text(desk.previews.isEmpty ? "电脑上没有正在运行的网页服务。" : "没有别的网页服务了。").font(.subheadline).foregroundStyle(Palette.secondary) }
                    } else if desk.failure == nil { ProgressView() }
                } header: { Text("电脑上的网页服务") } footer: {
                    Text("电脑上正在运行的本地网页，比如智能体刚启动的开发服务器。点一下就能在手机上打开看。")
                }
                .groupedRow()
                Section {
                    HStack {
                        TextField("端口号", text: $typed).keyboardType(.numberPad)
                        Button("打开") { if let typedPort { Task { await desk.open(typedPort) } } }
                            .foregroundStyle(Palette.ink)
                            .disabled(typedPort == nil || desk.working != nil)
                    }
                } header: { Text("其他端口") }
                .groupedRow()
            }
            .groupedList()
            .navigationTitle("网页预览")
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
            .refreshable { await desk.load() }
            .previewSharing($sharing, desk: desk)
        }
        .inkTint()
        .task {
            await desk.load()
            // The sheet can be built twice (iPhone Duo): the page a reply named opens once.
            if let wanted, !began, desk.failure == nil { began = true; await desk.open(wanted.port, path: wanted.path) }
        }
    }

    private func row(_ preview: RemotePreview) -> some View {
        Button { Task { await desk.visit(preview) } } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(preview.name).font(.callout).foregroundStyle(Palette.ink).lineLimit(1)
                    Text(desk.note(preview)).font(.caption).foregroundStyle(preview.status == "error" ? Palette.removed : Palette.secondary).lineLimit(2)
                }
                Spacer(minLength: 8)
                if desk.working == preview.id { ProgressView() } else if preview.live { Text("打开").font(.subheadline).foregroundStyle(Palette.secondary) }
            }
            .contentShape(Rectangle())
        }
        .disabled(desk.working != nil)
        .swipeActions { Button("关掉", role: .destructive) { Task { await desk.close(preview) } }.tint(Palette.swipe) }
        .contextMenu { RemotePreviewActions(preview: preview, desk: desk) { sharing = preview } }
    }
}

/// What can be done with an opened page: who may open it, and closing it.
struct RemotePreviewActions: View {
    let preview: RemotePreview
    let desk: RemotePreviewDesk
    /// Asks before letting anyone with the link open it.
    let share: () -> Void

    var body: some View {
        if preview.open {
            if let address = preview.address {
                Button { copyToPasteboard(address.absoluteString) } label: { Label("复制链接", systemImage: "doc.on.doc") }
                Button { presentShareSheet([address]) } label: { Label("分享链接", systemImage: "square.and.arrow.up") }
            }
            Button { Task { await desk.change(preview, open: false) } } label: { Label("只让自己打开", systemImage: "lock") }
        } else {
            Button(action: share) { Label("让有链接的人都能打开", systemImage: "link") }
        }
        Button(role: .destructive) { Task { await desk.close(preview) } } label: { Label("关掉预览", systemImage: "xmark") }
    }
}

extension View {
    /// The question before a page is opened to anyone with its link.
    func previewSharing(_ sharing: Binding<RemotePreview?>, desk: RemotePreviewDesk) -> some View {
        confirmationDialog("让任何有链接的人都能打开？", isPresented: Binding(get: { sharing.wrappedValue != nil }, set: { if !$0 { sharing.wrappedValue = nil } }), titleVisibility: .visible, presenting: sharing.wrappedValue) { preview in
            Button("允许") { Task { await desk.change(preview, open: true) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("拿到链接的人不用登录就能看到这个网页，直到它到时间或你关掉它。")
        }
    }
}

/// `http://localhost:3000` in a remote conversation is a page on the computer, not on this phone:
/// it opens as a preview. Anything else goes on to the conversation's own link handling.
struct RemoteLocalLinks: ViewModifier {
    let open: (RemoteLocalAddress) -> Void
    @Environment(\.openURL) private var outer

    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            if let address = RemoteLocalAddress(url) { open(address) } else { outer(url) }
            return .handled
        })
    }
}
