import Foundation
import Observation

/// A draft that starts with `/`: the command it names and what follows.
struct RemoteSlash {
    let command: String
    let rest: String

    init?(_ raw: String) {
        let trimmed = raw.drop { $0.isWhitespace }
        guard trimmed.first == "/" else { return nil }
        let body = trimmed.dropFirst()
        let token = body.prefix { !$0.isWhitespace }
        command = token.lowercased()
        rest = String(body.dropFirst(token.count))
    }

    /// A token that could name a command; `/Users/me` never does.
    var commandLike: Bool {
        guard let first = command.unicodeScalars.first else { return true }
        let body = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_:.-")
        let leading = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789")
        return leading.contains(first) && command.unicodeScalars.allSatisfy(body.contains)
    }
}

/// One remote session while it is open: what was said, what its agent is doing and asking, and
/// the things the user can do to it. It comes from the computer as one stream, a snapshot and then
/// whole records (`RemoteConversation`); a stream that drops is asked for again and starts over
/// with a snapshot, so nothing has to be filled in.
@MainActor
@Observable
final class RemoteSessionModel: Identifiable, RemoteComposing {
    enum Link: Equatable { case connecting, live, reconnecting, failed(String) }
    /// What a message sent while the agent works does: goes into that work, or waits for its end.
    enum Delivery: String { case auto, steer, queue }

    let id: String
    let deviceId: String
    /// What the computer calls the session.
    let own: String
    private(set) var meta: RemoteSession?
    private(set) var rows: [RemoteRow] = []
    private(set) var hasOlder = false
    private(set) var loadingOlder = false
    /// What is on the computer has been read at least once.
    private(set) var loaded = false
    private(set) var link = Link.connecting
    private(set) var capabilities = RemoteCapabilities()
    private(set) var selections: [RemoteSelection] = []
    private(set) var usage: RemoteUsage?
    private(set) var actions: [RemoteSessionAction] = []
    private(set) var requests: [RemoteRequest] = []
    private(set) var slots: [RemoteSlot] = []
    /// The agent's to-do list, and the plan a request is about, by the slot each is in.
    private(set) var todos: [RemoteTodo] = []
    private(set) var documents: [String: String] = [:]
    private(set) var queued: [RemoteQueued] = []
    private(set) var commands: [RemoteCommand] = []
    private(set) var pending: [RemotePendingMessage] = []
    /// A stop, a change or an answer is on its way.
    private(set) var working = false
    /// Requests answered from here that the agent has not settled yet.
    private(set) var answering: Set<String> = []
    /// The channel has been down for longer than a moment. A short drop (the app back in
    /// front, a network change) reconnects without a word: only one that lasts is said, in the
    /// title and the composer.
    private(set) var struggling = false
    /// The computer no longer has the session: asking again changes nothing.
    private(set) var gone = false
    var failed: Bool { if case .failed = link { true } else { false } }
    /// The turn the agent is in, from the records: the list's own word for it comes a moment later.
    private var recordsBusy = false
    var error: String?
    /// Something to mention in passing (a toast), not a failure to stop for.
    var notice: String?
    /// What a command or one of the agent's actions answered, shown once as it was said.
    var reply: String?
    /// A copy of the session was made: the page goes there.
    var opened: String?
    var draft = ""
    /// Text quoted from the conversation, sent as blockquotes ahead of the draft (`MessageQuotes`).
    private(set) var quotes: [String] = []
    /// Bumped by a new quote: the input takes the keyboard, to write what the quote is for.
    private(set) var quoteRequest = 0
    var attachments: [RemoteUpload] = []
    /// What the draft points at with `@`, as it was picked (`RemoteMentions`).
    var mentions: [RemoteMention] = []
    /// 按住说话 in the input, as in a conversation on this phone: the words go as the message.
    @ObservationIgnored let voice = VoiceInput()

    @ObservationIgnored private weak var store: RemoteStore?
    @ObservationIgnored private var conversation = RemoteConversation()
    @ObservationIgnored private var builder = RemoteTimelineBuilder()
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var rebuildQueued = false
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var patience: Task<Void, Never>?
    /// The state each document and list beside the conversation was read at.
    @ObservationIgnored private var slotReads: [String: String] = [:]

    /// How long the channel may be down before the page says so.
    private static let quietReconnect = Duration.seconds(5)
    /// Turns a stream starts with, and what a session keeps once its page has closed.
    private static let recentTurns = 12
    private static let parkedTurns = 20

    /// `first`: the message the session was just made with here (`RemoteNewSession`). It shows until
    /// the computer's own record of it comes, as one sent from this page does.
    init(id: String, store: RemoteStore, first: RemotePendingMessage? = nil) {
        self.id = id
        (deviceId, own) = RemoteId.split(id)
        self.store = store
        meta = store.sessions[id]
        if let first {
            pending = [first]
            rebuild()
        }
    }

    private var links: RemoteLinks? { store?.links }

    // MARK: What the page reads

    var device: RemoteDevice? { store?.device(deviceId) }
    /// What is shown is what the computer has now.
    var current: Bool { link == .live }
    var online: Bool { device?.usable ?? false }
    var status: RemoteStatus { meta?.status ?? .unknown }
    var busy: Bool { online && (recordsBusy || status.busy) }
    var cwd: String? { meta?.cwd }
    var sessionId: String? { id }

    /// Requests the agent cannot go on without, approvals first; then the ones it can.
    var interactions: [RemoteRequest] {
        requests.filter { !$0.expired }.sorted { ($0.blocking ? 0 : 1, $0.isApproval ? 0 : 1) < ($1.blocking ? 0 : 1, $1.isApproval ? 0 : 1) }
    }
    private var blocked: Bool { requests.contains { $0.blocking && !$0.expired } }

    /// Another program on the computer has the session open and writes to it.
    var lockedElsewhere: Bool { capabilities.supports("send") && capabilities.reason("send") == "locked_by_other_writer" }

    /// While the agent works, whether a message can go into that work, and whether it can wait for its end.
    var canSteer: Bool { busy && !blocked && capabilities.allows("steer") }
    var canQueue: Bool { busy && !blocked && (capabilities.allows("queue") || (!capabilities.allows("steer") && capabilities.allows("send"))) }
    var canSend: Bool { current && !blocked && (busy ? canSteer || canQueue : capabilities.allows("send")) }
    /// The channel is coming back and a message could be sent a moment ago. Sending is taken
    /// and waits for it, rather than being refused over a drop the user was never told about.
    var sendWaits: Bool {
        guard loaded, online, !current, !struggling, !blocked else { return false }
        if case .failed = link { return false }
        return capabilities.allows("send") || capabilities.allows("steer") || capabilities.allows("queue")
    }
    var canAttach: Bool { capabilities.allows("input_file") || capabilities.allows("input_image") }
    var canInterrupt: Bool { current && busy && (capabilities.allows("interrupt") || !capabilities.supports("interrupt")) }
    var canChoose: Bool { current && !selections.isEmpty && (capabilities.allows("set_selections") || !capabilities.supports("set_selections")) }
    var canCommand: Bool { current && !lockedElsewhere && (capabilities.allows("run_command") || !commands.isEmpty || capabilities.allows("send")) }
    var canFork: Bool { current && !busy && capabilities.allows("fork") }

    /// Why nothing can be sent right now; nil when the composer is open.
    var sendBlock: String? {
        if case .failed(let message) = link { return message }
        if let device, device.needsPairing { return String(localized: "这台电脑开了端到端加密，要先和这部手机配对") }
        if let device, device.encryptionOff { return String(localized: "这台电脑的端到端加密被关掉了，确认后才能继续") }
        // From a link, of a computer this phone is not connected to.
        if device == nil, !loaded, let store, store.account == nil || store.loaded { return String(localized: "没有连接这个会话所在的电脑") }
        if !online { return loaded ? String(localized: "电脑离线，只能查看已经读到的内容") : String(localized: "电脑离线，打开电脑上的 Agents Anywhere 后再看") }
        // Connecting: the composer stays and takes what is typed, only sending waits; the title says
        // what is going on. What follows judges by facts that are current.
        guard loaded, current else { return nil }
        if lockedElsewhere { return String(localized: "这个会话正在电脑上的另一个程序里打开着，在那边关掉后才能从这里发消息") }
        // While the agent works the composer stays, whatever can be sent: stopping it is there.
        if busy { return nil }
        if !capabilities.allows("send") { return unavailableText }
        return nil
    }

    private var unavailableText: String {
        switch capabilities.reason("send") {
        case "model_provider_not_configured": return String(localized: "这个会话用的模型服务已经不在电脑上的配置里，换一个会话或在电脑上处理")
        case let reason? where reason.contains(" ") || reason.unicodeScalars.contains { $0.value > 0x2E80 }: return reason
        default:
            return capabilities.supports("send") ? String(localized: "电脑上的智能体现在收不了消息，可能还在启动，稍后再试") : String(localized: "这种智能体的会话不能从这里发消息")
        }
    }

    /// The model (with its level) and the permission in force.
    var modelLabel: String? {
        let names = ["model", "effort", "thought_level"].compactMap { role in selections.first { $0.role == role }?.current }
        return names.isEmpty ? nil : names.joined(separator: " · ")
    }
    var permissionLabel: String? { selections.first(where: \.isPermission)?.current }

    /// Every block of the loaded turns, for the list of changed files.
    var blocks: [AssistantBlock] {
        rows.flatMap { row -> [AssistantBlock] in
            if case .turn(let turn) = row { return turn.blocks }
            return []
        }
    }

    func toolCall(_ id: String) -> ToolCall? {
        for case .tool(let call) in blocks.reversed() where call.id == id { return call }
        return nil
    }

    func reasoning(_ id: String) -> String? {
        for case .reasoning(id, let text) in blocks.reversed() { return text }
        return nil
    }

    func slot(_ id: String?) -> RemoteSlot? { id.flatMap { id in slots.first { $0.id == id } } }
    /// Commands the agent left running on the computer.
    var backgroundCommands: [RemoteSlot] { slots.filter { $0.kind == .log && $0.running } }

    // MARK: Connection

    func start() {
        guard run == nil, !suspended, let links else { return }
        // Nothing to ask: the store says when the computer is there (`follow`).
        guard online else { return }
        run = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    if self.link != .live { self.link = self.loaded ? .reconnecting : .connecting }
                    self.worry()
                    let events = try await links.stream(self.deviceId, RemoteService.sessions, "watch", [
                        "session_id": .string(self.own), "max_turns": .number(Double(Self.recentTurns)), "include_commands": false,
                        "slot_kinds": ["timeline", "document", "checklist", "log"],
                    ])
                    for try await event in events {
                        guard !Task.isCancelled else { return }
                        attempt = 0
                        self.receive(event)
                    }
                    throw RemoteError(kind: .server, message: String(localized: "与电脑的连接中断"))
                } catch {
                    guard !Task.isCancelled else { return }
                    let failure = RemoteError(error)
                    guard failure.transient else {
                        self.calm()
                        self.gone = failure.kind == .notFound
                        if failure.kind != .cancelled { self.link = .failed(failure.message) }
                        self.run = nil
                        return
                    }
                    self.link = .reconnecting
                    self.worry()
                    attempt += 1
                    try? await Task.sleep(for: .seconds(min(pow(2, Double(attempt - 1)), 15)))
                }
            }
        }
    }

    private func stop() {
        run?.cancel()
        run = nil
        calm()
        if link == .live { link = .reconnecting }
    }

    /// The channel is not up: it is said only if that lasts.
    private func worry() {
        guard patience == nil, !struggling, link != .live else { return }
        patience = Task { [weak self] in
            try? await Task.sleep(for: Self.quietReconnect)
            guard !Task.isCancelled, let self else { return }
            self.patience = nil
            if self.link != .live { self.struggling = true }
        }
    }

    private func calm() {
        patience?.cancel()
        patience = nil
        if struggling { struggling = false }
    }

    /// The session is no longer kept, or its computer went.
    func close() { stop() }

    /// The page went away: the channel closes and only the recent end of the timeline stays,
    /// so that a kept session costs a bounded amount of memory however far back it was read.
    func park() {
        suspend()
        conversation.trim(to: Self.parkedTurns)
        rebuild()
    }

    /// The app left the front: the channel closes, what was read stays on screen.
    func suspend() {
        suspended = true
        stop()
    }

    func resume() {
        suspended = false
        start()
    }

    /// Read everything again (a failure, or the menu).
    func refresh() async {
        stop()
        answering = []
        await links?.check()
        if case .failed = link { link = loaded ? .reconnecting : .connecting }
        start()
    }

    private func receive(_ event: JSON) {
        let change = conversation.apply(event)
        if event["type"].string == "session_deleted" { return }
        if change.contains(.session) {
            let session = conversation.session
            capabilities = RemoteCapabilities(session["capabilities"])
            let selections = session["selections"].array.compactMap(RemoteSelection.init)
            if selections != self.selections, !working { self.selections = selections }
            let commands = session["commands"].array.compactMap(RemoteCommand.init)
            if !commands.isEmpty { self.commands = commands }
            usage = RemoteUsage(session["usage"])
            actions = session["actions"].array.compactMap(RemoteSessionAction.init)
            if let next = store?.upsert(session, of: deviceId) { meta = next }
        }
        if change.contains(.requests) {
            requests = conversation.requests
            answering.formIntersection(requests.map(\.id))
            readDocuments()
        }
        if change.contains(.slots) {
            slots = conversation.slots
            readDocuments()
        }
        if conversation.loading != "loading", link != .live || !loaded {
            // Its history could not be read: the session itself may still go on.
            if let problem = conversation.problem, conversation.turns.isEmpty { error = problem.isEmpty ? String(localized: "电脑没有读到这个会话的历史") : problem }
            loaded = true
            link = .live
            calm()
        }
        if !change.isEmpty { queueRebuild() }
    }

    /// The list's own reading of this session.
    func apply(meta next: RemoteSession) {
        if next != meta { meta = next }
        follow(online: next.deviceOnline)
    }

    /// The computer came or went. A session the list does not (yet) have is told as well: it may have
    /// been opened from a link while the computer was off.
    func follow(online: Bool) {
        if !online, run != nil { stop() } else if online, run == nil, !suspended {
            if case .failed = link { return }
            start()
        }
    }

    // MARK: Beside the conversation

    /// The to-do list, and the plans requests are about: the stream only says that they changed.
    private func readDocuments() {
        let list = slots.last { $0.kind == .checklist }
        if list == nil, !todos.isEmpty { todos = [] }
        var wanted = [list].compactMap { $0 }
        for request in requests { if let slot = slot(request.slotId), slot.kind == .document { wanted.append(slot) } }
        for slot in wanted where slotReads[slot.id] != slot.updated + slot.status {
            let state = slot.updated + slot.status
            slotReads[slot.id] = state
            Task { [weak self] in
                guard let self, let value = try? await self.links?.call(self.deviceId, RemoteService.sessions, "get_slot", ["session_id": .string(self.own), "slot_id": .string(slot.id)]) else {
                    self?.slotReads[slot.id] = nil
                    return
                }
                guard self.slotReads[slot.id] == state else { return }
                let snapshot = value["snapshot"].isNull ? value : value["snapshot"]
                if slot.kind == .checklist { self.todos = snapshot["entries"].array.compactMap(RemoteTodo.init) } else {
                    self.documents[slot.id] = snapshot["content"].string ?? ""
                }
            }
        }
    }

    /// The output of a command left running.
    func log(_ slot: RemoteSlot) async throws -> (text: String, exit: Int?) {
        guard let links else { throw RemoteError.unreadable }
        let value = try await links.call(deviceId, RemoteService.sessions, "get_slot", ["session_id": .string(own), "slot_id": .string(slot.id)])
        let snapshot = value["snapshot"].isNull ? value : value["snapshot"]
        return (snapshot["text"].string ?? "", snapshot["exit_code"].int)
    }

    /// Follows a subagent's own timeline until the page that asked goes away.
    func follow(slot id: String, _ show: @escaping @MainActor ([RemoteRow], RemoteSlot?) -> Void) async throws {
        guard let links else { return }
        var conversation = RemoteConversation(), builder = RemoteTimelineBuilder()
        for try await event in try await links.stream(deviceId, RemoteService.sessions, "watch_slot", ["session_id": .string(own), "slot_id": .string(id), "max_turns": 20]) {
            guard !conversation.apply(event).isEmpty else { continue }
            show(builder.rows(conversation), conversation.slots.first { $0.id == id })
        }
    }

    // MARK: Records

    /// Streamed events come in bursts: the rows are rebuilt once per pass of the main queue.
    private func queueRebuild() {
        guard !rebuildQueued else { return }
        rebuildQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.rebuildQueued = false
            self?.rebuild()
        }
    }

    private func rebuild() {
        let echoed = RemoteTimelineBuilder.echoed(conversation)
        if pending.contains(where: { echoed.contains($0.id) }) { pending.removeAll { echoed.contains($0.id) } }
        if queued != conversation.queued { queued = conversation.queued }
        if hasOlder != conversation.hasOlder { hasOlder = conversation.hasOlder }
        let running = conversation.turns.last?.running ?? false
        if recordsBusy != running { recordsBusy = running }
        let next = builder.rows(conversation, pending: pending)
        if next != rows { rows = next }
    }

    func loadOlder() async {
        guard hasOlder, !loadingOlder, current, let links, let before = conversation.turns.first?.seq else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        do {
            let value = try await links.call(deviceId, RemoteService.sessions, "get_timeline", [
                "session_id": .string(own), "epoch": .string(conversation.epoch), "before_turn_seq": .number(Double(before)), "max_turns": 12,
            ])
            if conversation.prepend(value) { rebuild() }
        } catch { report(error) }
    }

    // MARK: Actions

    private func report(_ failure: Error) {
        let failure = RemoteError(failure)
        if failure.kind != .cancelled { error = failure.message }
    }

    private func call(_ method: String, _ fields: [String: JSON], again: Bool = false) async throws -> JSON {
        guard let links else { throw RemoteError.unreadable }
        var request = fields
        request["session_id"] = .string(own)
        return try await links.call(deviceId, RemoteService.sessions, method, .object(request), again: again)
    }

    private func act(_ work: () async throws -> Void) async -> Bool {
        guard !working else { return false }
        working = true
        defer { working = false }
        do { try await work(); return true } catch { report(error); return false }
    }

    /// Quote text from the conversation into the draft; the same text twice stays one quote.
    func addQuote(_ text: String) {
        let quote = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !quotes.contains(quote) else { return }
        quotes.append(quote)
        quoteRequest += 1
    }

    func removeQuote(at index: Int) {
        if quotes.indices.contains(index) { quotes.remove(at: index) }
    }

    /// Send the draft: a slash command the agent offers runs as one, anything else is a message.
    /// A command leaves the quotes where they are, for the message after it.
    func send(_ wish: Delivery = .auto) async {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let sentQuotes = quotes
        let text = MessageQuotes.compose(quotes: sentQuotes, text: typed)
        let files = attachments
        let named = RemoteMentions.present(mentions, in: typed)
        guard !text.isEmpty || !files.isEmpty, let links else { return }
        var invocation: JSON = .null
        if files.isEmpty, let slash = RemoteSlash(typed), slash.commandLike, !slash.command.isEmpty, canCommand {
            if commands.isEmpty { await loadCommands() }
            if let command = commands.first(where: { $0.name.lowercased() == slash.command }) {
                let arguments = slash.rest.trimmingCharacters(in: .whitespacesAndNewlines)
                if let reason = command.disabledReason { error = reason; return }
                if command.arguments == "required", arguments.isEmpty { error = String(localized: "这条指令要带参数"); return }
                if command.action { await run(command, arguments: arguments, raw: typed); return }
                invocation = .object(["id": .string(command.id), "name": .string(command.name), "args": .string(arguments)].filter { $0.value != "" })
            }
        }
        let waits = !canSend && sendWaits
        guard canSend || waits else { error = sendBlock ?? String(localized: "这个会话暂时不能接收消息"); return }
        // The computer drops a second copy of the same id, so a send may be made again after a drop.
        let message = RemotePendingMessage(id: UUID().uuidString.lowercased(), text: text, attachments: files)
        pending.append(message)
        draft = ""
        quotes = []
        attachments = []
        mentions = []
        rebuild()
        if waits {
            // Until the channel is back, or the drop has lasted long enough to be said.
            while sendWaits, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(100)) }
            guard canSend else {
                pending.removeAll { $0.id == message.id }
                restore(typed, quotes: sentQuotes, files: files, mentions: named)
                // The words are back in the input and the title says the rest: a mention is enough.
                notice = sendBlock ?? String(localized: "连接还没恢复，消息没有发出去")
                rebuild()
                return
            }
        }
        let delivery: Delivery = !busy ? .auto : wish == .queue && canQueue ? .queue : canSteer ? .steer : canQueue ? .queue : .auto
        var submitted = false
        do {
            let words = named.isEmpty ? text : RemoteMentions.compile(text, named, here: deviceId, chinese: AppLanguage.code.hasPrefix("zh"))
            var parts: [JSON] = text.isEmpty ? [] : [["type": "text", "text": .string(words)]]
            for file in files {
                parts.append(try await RemoteAttachmentUpload.send(file, to: deviceId, session: own))
            }
            submitted = true
            var request: [String: JSON] = ["client_msg_id": .string(message.id), "parts": .array(parts), "delivery": .string(delivery.rawValue)]
            if !invocation.isNull { request["command"] = invocation }
            _ = try await call("send", request, again: true)
            if let index = pending.firstIndex(where: { $0.id == message.id }) { pending[index].delivery = .accepted; rebuild() }
            RemoteStats.record("send", ["agent": RemoteStats.agent(meta?.agentType ?? ""), "files": .number(Double(files.count)), "mentions": .number(Double(named.count)), "delivery": .string(delivery.rawValue)])
        } catch {
            let failure = RemoteError(error)
            if !submitted || failure.definite {
                // It did not go: the words come back to the input, unless something new is being typed.
                pending.removeAll { $0.id == message.id }
                restore(typed, quotes: sentQuotes, files: files, mentions: named)
                if failure.kind != .cancelled { self.error = failure.message }
            } else if let index = pending.firstIndex(where: { $0.id == message.id }) {
                pending[index].delivery = .uncertain(failure.message)
            }
            rebuild()
        }
    }

    /// A message that did not go comes back to the input, unless something new is being written there.
    private func restore(_ typed: String, quotes sentQuotes: [String], files: [RemoteUpload], mentions named: [RemoteMention]) {
        guard draft.isEmpty, attachments.isEmpty, quotes.isEmpty else { return }
        mentions = named
        draft = typed
        quotes = sentQuotes
        attachments = files
    }

    /// Drop a message whose delivery could not be confirmed.
    func dismiss(pending id: String) {
        pending.removeAll { $0.id == id }
        rebuild()
    }

    private func queuedMessage(_ id: String) -> RemoteQueued? { queued.first { ($0.clientId ?? $0.id) == id } }

    /// Take a waiting message back; `edit` puts its words in the input again.
    func withdraw(queued id: String, edit: Bool) async {
        guard let message = queuedMessage(id) else { return }
        do {
            _ = try await call("cancel_queued", ["queue_id": .string(message.id)], again: true)
            if edit, draft.isEmpty { draft = message.text; mentions = message.mentions; quoteRequest += 1 }
        } catch { report(error) }
    }

    /// Send a waiting message now: into the running turn where the agent takes it, else by stopping that turn.
    func promote(queued id: String) async {
        guard let message = queuedMessage(id) else { return }
        do { _ = try await call("promote_queued", ["queue_id": .string(message.id), "mode": .string(canSteer ? "steer" : "interrupt_and_send")]) } catch { report(error) }
    }

    func interrupt() async {
        _ = await act { _ = try await self.call("interrupt", [:]) }
    }

    /// Stops a subagent or a command left running, not the session.
    func interrupt(slot id: String) async {
        do { _ = try await call("interrupt", ["slot_id": .string(id)]) } catch { report(error) }
    }

    /// Answer a request with one of its actions.
    func respond(_ request: RemoteRequest, action: String, input: JSON? = nil) async -> Bool {
        guard !answering.contains(request.id) else { return false }
        var fields: [String: JSON] = ["interaction_id": .string(request.id), "action_id": .string(action)]
        if let input { fields["input"] = input }
        answering.insert(request.id)
        do {
            _ = try await call("interact", fields)
            RemoteStats.record("answer", ["kind": request.isApproval ? "approval" : "question"])
            return true
        } catch {
            answering.remove(request.id)
            let failure = RemoteError(error)
            // Answered on the computer or another phone meanwhile: the stream takes it away.
            if failure.code == "interaction_closed" { notice = String(localized: "这个请求已经在别处回应过了") } else { report(failure) }
            return false
        }
    }

    // MARK: Model, permission and commands

    /// Change a setting; it shows at once and is taken back if the agent does not accept it.
    func select(_ selection: RemoteSelection, _ option: String?) async {
        guard let index = selections.firstIndex(where: { $0.id == selection.id }) else { return }
        let before = selections
        let value = selections[index].value(picking: option)
        selections[index].pick(option)
        let done = await act {
            let value = try await self.call("set_selections", ["values": .object([selection.id: value])], again: true)
            let next = value["selections"].array.compactMap(RemoteSelection.init)
            if !next.isEmpty { self.selections = next }
        }
        if !done { selections = before }
    }

    func loadCommands() async {
        guard current else { return }
        if let value = try? await call("get_commands", [:], again: true) { commands = value["commands"].array.compactMap(RemoteCommand.init) }
    }

    private func run(_ command: RemoteCommand, arguments: String, raw: String) async {
        let done = await act {
            var fields: [String: JSON] = ["command_id": .string(command.id)]
            if !arguments.isEmpty { fields["args"] = .string(arguments) }
            let value = try await self.call("run_command", fields)
            if let said = value["notice"].string, !said.isEmpty { self.reply = said }
        }
        if done, draft.trimmingCharacters(in: .whitespacesAndNewlines) == raw { draft = "" }
    }

    func run(_ action: RemoteSessionAction, input: String? = nil) async {
        _ = await act {
            var fields: [String: JSON] = ["action_id": .string(action.id)]
            if let input { fields["input"] = .string(input) }
            let value = try await self.call("run_action", fields)
            if let said = value["notice"].string, !said.isEmpty { self.reply = said }
            if !value["created_session"].isNull { self.opened = self.store?.upsert(value["created_session"], of: self.deviceId)?.id }
        }
    }

    /// A copy of the session, up to a turn or whole, that goes its own way from there.
    func fork(upTo turn: String? = nil) async {
        _ = await act {
            var fields: [String: JSON] = [:]
            if let turn { fields["upto_turn_id"] = .string(turn) }
            let value = try await self.call("fork", fields)
            guard let session = self.store?.upsert(value["session"], of: self.deviceId) else { throw RemoteError.unreadable }
            self.opened = session.id
        }
    }
}

extension RemoteSessionModel: KeptSession {
    var keptId: String { id }
}
