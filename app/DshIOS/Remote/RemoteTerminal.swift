import SwiftTerm
import SwiftUI

/// One terminal on a computer. It is the computer's: closing this page leaves it running there, and
/// the computer's own screen and other phones may look at it too. One of them types at a time;
/// `claim` takes the keyboard over. A dropped connection comes back by itself with the screen as it stands.
@MainActor
@Observable
final class RemoteTerminalConnection: TerminalSource {
    enum Phase: Equatable { case connecting, connected, failed(String) }

    let id = UUID()
    let terminalId: String
    private(set) var phase = Phase.connecting
    /// What is typed here reaches it.
    private(set) var writable = false
    /// Who types in it, when that is not this phone.
    private(set) var other: String?
    private(set) var exited = false
    private(set) var exitCode: Int?
    var controlActive = false

    @ObservationIgnored private let deviceId: String
    @ObservationIgnored private let links: RemoteLinks
    @ObservationIgnored private(set) weak var view: SwiftTerm.TerminalView?
    /// Frames that came before the view did.
    @ObservationIgnored private var waiting: [JSON] = []
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var outbox: AsyncStream<JSON>.Continuation?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var size: (cols: Int, rows: Int)?
    /// What the computer last said its size is.
    @ObservationIgnored private var theirs: (cols: Int, rows: Int)?
    @ObservationIgnored private var controlReset: NSObjectProtocol?
    private static let chunkBytes = 16_384

    init(deviceId: String, terminalId: String, links: RemoteLinks) {
        self.deviceId = deviceId
        self.terminalId = terminalId
        self.links = links
        connect()
    }

    func connect() {
        run?.cancel()
        run = Task { [weak self] in
            var pause = 0.5
            while !Task.isCancelled {
                guard let self else { return }
                self.phase = .connecting
                do {
                    try await self.follow { pause = 0.5 }
                    if self.exited { return }
                } catch {
                    guard !Task.isCancelled else { return }
                    let failure = RemoteError(error)
                    if !failure.transient { self.writable = false; self.phase = .failed(failure.message); return }
                }
                self.writable = false
                try? await Task.sleep(for: .seconds(pause))
                pause = min(pause * 2, 10)
            }
        }
    }

    func close() {
        run?.cancel()
        run = nil
        outbox?.finish()
        outbox = nil
        if let controlReset { NotificationCenter.default.removeObserver(controlReset) }
        controlReset = nil
    }

    private func follow(_ answered: () -> Void) async throws {
        let grid = grid ?? (80, 24)
        let (send, frames) = try await links.terminal(deviceId, [
            "terminal_id": .string(terminalId), "mode": "control", "cols": .number(Double(grid.cols)), "rows": .number(Double(grid.rows)), "label": .string(RemoteIdentity.label),
        ])
        let (items, continuation) = AsyncStream.makeStream(of: JSON.self)
        outbox?.finish()
        outbox = continuation
        // One sender, so that what is typed arrives in the order it was typed.
        let sender = Task.detached { for await item in items { do { try await send(item) } catch { return } } }
        defer { sender.cancel(); continuation.finish() }
        for try await frame in frames {
            guard !Task.isCancelled else { return }
            answered()
            receive(frame)
            await Task.yield()
        }
    }

    private func receive(_ frame: JSON) {
        switch frame["type"].string {
        case "snapshot":
            phase = .connected
            theirs = size(of: frame)
            render(frame)
        case "output":
            render(frame)
        case "control":
            generation = frame["generation"].int ?? generation
            theirs = size(of: frame)
            writable = frame["you"].bool ?? false
            other = writable || frame["controller_id"].isNull ? nil : frame["controller_label"].string ?? String(localized: "另一台设备")
            fit()
        case "rejected":
            if frame["reason"].string != "stale_generation" { writable = false } else { generation = frame["generation"].int ?? generation }
        case "exit":
            exited = true
            exitCode = frame["exit_code"].int
            writable = false
        default: break
        }
    }

    private func size(of frame: JSON) -> (cols: Int, rows: Int)? {
        guard let cols = frame["cols"].int, let rows = frame["rows"].int else { return theirs }
        return (cols, rows)
    }

    private func render(_ frame: JSON) {
        guard let view else {
            if frame["type"].string == "snapshot" { waiting = [] }
            waiting.append(frame)
            return
        }
        if frame["type"].string == "snapshot" { view.getTerminal().resetToInitialState() }
        view.feed(text: frame["data"].string ?? "")
    }

    func attach(_ view: SwiftTerm.TerminalView) {
        self.view = view
        if let controlReset { NotificationCenter.default.removeObserver(controlReset) }
        controlReset = NotificationCenter.default.addObserver(forName: .terminalViewControlModifierReset, object: view, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.controlActive = false }
        }
        let frames = waiting
        waiting = []
        frames.forEach(render)
    }

    /// Type here from now on, whoever did before.
    func claim() {
        let grid = grid ?? (80, 24)
        outbox?.yield(["type": "claim", "cols": .number(Double(grid.cols)), "rows": .number(Double(grid.rows))])
    }

    func write(_ data: String) {
        guard writable, !data.isEmpty else { return }
        // A long paste goes in pieces, none of which ends inside a character.
        var piece = ""
        for character in data {
            piece.append(character)
            if piece.utf8.count >= Self.chunkBytes { send(piece); piece = "" }
        }
        if !piece.isEmpty { send(piece) }
    }

    private func send(_ data: String) {
        outbox?.yield(["type": "input", "data": .string(data), "generation": .number(Double(generation))])
    }

    func resize(cols: Int, rows: Int) {
        size = (cols, rows)
        fit()
    }

    private var grid: (cols: Int, rows: Int)? {
        let grid = size ?? view.map { ($0.getTerminal().cols, $0.getTerminal().rows) }
        return grid.flatMap { $0.0 >= 20 && $0.1 >= 4 ? (min($0.0, 500), min($0.1, 200)) : nil }
    }

    /// Only the one who types sets the terminal's size.
    private func fit() {
        guard writable, let grid, theirs.map({ $0 != grid }) ?? true else { return }
        theirs = grid
        outbox?.yield(["type": "resize", "cols": .number(Double(grid.cols)), "rows": .number(Double(grid.rows)), "generation": .number(Double(generation))])
    }
}

/// The terminals of a computer: the ones open there, and new ones in the session's folder.
/// A program to run in a terminal of the computer instead of its shell: an agent's own sign-in.
struct RemoteCommandLine: Identifiable, Hashable {
    let command: String
    let arguments: [String]
    var title: String?
    var id: String { ([command] + arguments).joined(separator: " ") }

    /// A command as it is typed, in the words a shell would make of it.
    static func split(_ text: String) -> [String] {
        var words: [String] = [], word = "", quote: Character?, open = false
        for letter in text {
            if let mark = quote {
                if letter == mark { quote = nil } else { word.append(letter) }
            } else if letter == "\"" || letter == "'" {
                quote = letter
                open = true
            } else if letter.isWhitespace {
                if open || !word.isEmpty { words.append(word) }
                (word, open) = ("", false)
            } else { word.append(letter) }
        }
        if open || !word.isEmpty { words.append(word) }
        return words
    }
}

struct RemoteTerminalSheet: View {
    let deviceId: String
    let cwd: String?
    var command: RemoteCommandLine?
    /// One already open on the computer, to go on in.
    var terminalId: String?
    /// A new one, even where one is open in the folder.
    var fresh = false
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var terminals: [Entry] = []
    @State private var connection: RemoteTerminalConnection?
    @State private var failure: String?
    @State private var working = false

    private struct Entry: Identifiable, Hashable {
        let id: String
        let title: String
        let cwd: String
        let running: Bool
        let agent: Bool

        init?(_ json: JSON) {
            guard let id = json["id"].string else { return nil }
            self.id = id
            cwd = json["cwd"].string ?? ""
            let given = json["title"].string ?? ""
            title = given.isEmpty ? RemoteFileLinks.displayName(cwd) : given
            running = json["running"].bool ?? false
            agent = json["owner"].string == "agent"
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                statusLine
                Group {
                    if let connection {
                        // A new view per terminal: the emulator keeps one screen.
                        GeometryReader { geometry in TerminalHost(connection: connection, width: geometry.size.width) }
                            .id(connection.id)
                            .padding(.horizontal, 6)
                            .padding(.top, 6)
                    } else if let failure {
                        ContentUnavailableView {
                            Label("终端不可用", systemImage: "apple.terminal")
                        } description: {
                            Text(failure)
                        } actions: {
                            Button("重试") { Task { await open() } }
                        }
                    } else {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                TerminalKeyBar(control: connection?.controlActive == true) {
                    connection?.press($0)
                } paste: {
                    connection?.paste($0)
                } focus: {
                    connection?.focus()
                } menu: {
                    menu
                }
            }
            .background(Palette.grouped.ignoresSafeArea())
            .navigationTitle(command?.title ?? app.remote.device(deviceId)?.name ?? String(localized: "电脑上的终端"))
            .navigationBarTitleDisplayMode(.inline)
            .closeButton(dismiss)
        }
        .inkTint()
        // Pulling down scrolls the terminal back; it does not close the page.
        .interactiveDismissDisabled()
        .task { await open() }
        .onDisappear { connection?.close() }
        // The system cuts the connection of an app out of sight: made anew rather than waited for.
        .onChange(of: scenePhase) { old, phase in
            if phase == .active, old != .active, let connection, !connection.exited, connection.phase != .connected { connection.connect() }
        }
        .statsPage("remote-terminal")
    }

    @ViewBuilder
    private var statusLine: some View {
        if let connection {
            if connection.exited {
                status(String(localized: "进程已退出（\(connection.exitCode.map(String.init) ?? "—")）"), "新建终端") { Task { await replace() } }
            } else {
                switch connection.phase {
                case .connecting: status(String(localized: "正在连接…"), nil) {}
                case .failed(let message): status(String(localized: "终端错误：\(message)"), "重试") { connection.connect() }
                case .connected where !connection.writable:
                    status(connection.other.map { String(localized: "\($0) 正在输入") } ?? String(localized: "此终端当前只读。"), "接管输入") { connection.claim() }
                default: EmptyView()
                }
            }
        }
    }

    private func status(_ text: String, _ action: LocalizedStringKey?, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Text(text).font(.footnote).foregroundStyle(Palette.secondary).lineLimit(2)
            Spacer(minLength: 0)
            if let action { Button(action, action: perform).buttonStyle(.capsule(.secondary, height: 44, fill: false)) }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
    }

    private var menu: some View {
        Menu {
            ForEach(terminals) { terminal in
                Button { attach(terminal.id) } label: {
                    let name = terminal.agent ? String(localized: "\(terminal.title) · 智能体") : terminal.title
                    let title = terminal.running ? name : String(localized: "\(name)（已退出）")
                    if terminal.id == connection?.terminalId { Label(title, systemImage: "checkmark") } else { Text(title) }
                }
            }
            Divider()
            Button { Task { await create() } } label: { Label("新建终端", systemImage: "plus") }
            if connection != nil {
                Button(role: .destructive) { Task { await closeCurrent(); await open() } } label: { Label("关闭此终端", systemImage: "xmark") }
            }
        } label: {
            Image(systemName: "rectangle.stack").font(.subheadline).foregroundStyle(Palette.ink)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .disabled(working)
        .accessibilityLabel("终端列表")
        // Those opened on the computer meanwhile are in it the next time it opens.
        .simultaneousGesture(TapGesture().onEnded { Task { await list() } })
    }

    private func call(_ method: String, _ request: JSON = [:], again: Bool = true) async throws -> JSON {
        try await app.remote.links.call(deviceId, RemoteService.terminals, method, request, again: again)
    }

    @discardableResult
    private func list() async -> Bool {
        do {
            terminals = try await call("list")["terminals"].array.compactMap(Entry.init)
            return true
        } catch {
            let error = RemoteError(error)
            if error.kind != .cancelled { failure = error.message }
            return false
        }
    }

    /// The one open in this folder, else a new one there.
    private func open() async {
        failure = nil
        guard await list() else { return }
        if let command, connection == nil { return await create(command) }
        if connection == nil, let terminalId, terminals.contains(where: { $0.id == terminalId }) { return attach(terminalId) }
        if connection == nil, fresh { return await create() }
        let here = terminals.last { $0.running && !$0.agent && (cwd == nil || RemoteProject.key($0.cwd) == RemoteProject.key(cwd!)) }
        if let here { attach(here.id) } else { await create() }
    }

    /// Asked twice, the computer opens two, so when the connection goes before the answer the new one
    /// is looked for in the list instead.
    private func start(_ request: JSON) async throws -> String {
        let known = Set(terminals.map(\.id))
        do {
            guard let id = try await call("create", request, again: false)["id"].string else { throw RemoteError.unreadable }
            return id
        } catch where !RemoteError(error).definite {
            for _ in 0..<5 {
                try await Task.sleep(for: .seconds(1))
                let listed = try? await call("list")["terminals"].array.compactMap(Entry.init)
                if let made = listed?.last(where: { $0.running && !$0.agent && !known.contains($0.id) }) { return made.id }
            }
            throw error
        }
    }

    private func create(_ command: RemoteCommandLine? = nil) async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            var request: [String: JSON] = ["cols": 80, "rows": 24]
            if let cwd, !cwd.isEmpty { request["cwd"] = .string(cwd) }
            if let command {
                request["shell"] = .string(command.command)
                request["args"] = .array(command.arguments.map { .string($0) })
                if let title = command.title { request["title"] = .string(title) }
            }
            let id = try await start(.object(request))
            await list()
            attach(id)
        } catch {
            let error = RemoteError(error)
            guard error.kind != .cancelled else { return }
            if connection == nil { failure = error.message } else { app.showToast(error.message, tone: .warning) }
        }
    }

    private func closeCurrent() async {
        guard let connection else { return }
        connection.close()
        self.connection = nil
        _ = try? await call("close", ["terminal_id": .string(connection.terminalId)])
    }

    private func replace() async {
        await closeCurrent()
        await create()
    }

    private func attach(_ id: String) {
        guard id != connection?.terminalId else { return }
        connection?.close()
        connection = RemoteTerminalConnection(deviceId: deviceId, terminalId: id, links: app.remote.links)
    }
}
