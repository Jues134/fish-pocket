import Observation
import UIKit
import UniformTypeIdentifiers

/// Where a new session on a computer should start, as far as the asker knows.
struct RemoteSessionTarget: Equatable {
    let id = UUID()
    var deviceId: String?
    var agentId: String?
    var projectId: String?
}

/// Where new sessions were last started: on this phone or on which computer, and on each computer
/// with which agent in which folder. 新会话 opens there again. Only on this phone, and forgotten
/// with the computer.
@MainActor
@Observable
final class RemoteStarts {
    static let shared = RemoteStarts()

    private struct Kept: Codable, Equatable {
        /// The computer picked last, and whether this phone was picked after it.
        var computer: String?
        var onPhone = true
        /// By computer: the agent's type and the folder's path.
        var agents: [String: String] = [:]
        var folders: [String: String] = [:]
    }

    private static let key = "dsh.remote.newSession"
    private var kept: Kept {
        didSet { if kept != oldValue { UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: Self.key) } }
    }

    private init() {
        kept = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } ?? Kept()
    }

    /// The computer a new session starts on by default; nil is this phone. One that is off, gone or
    /// not paired is not waited for: it is this phone meanwhile, and the computer again once it is back.
    var computer: RemoteDevice? { kept.onPhone ? nil : lastComputer }

    /// Where 新会话 opens: `computer`, unless 聊天 was used last, which is always on this phone.
    var next: RemoteDevice? { ChatModeSwitch.remembersChat ? nil : computer }

    /// The computer picked last, whatever came after it. Just after launch it may not be known yet
    /// whether it is on: it is taken to be.
    var lastComputer: RemoteDevice? {
        RemoteStore.shared.device(kept.computer).flatMap { $0.usable || RemoteStore.shared.finding($0) ? $0 : nil }
    }

    func agent(on computer: String) -> String? { kept.agents[computer] }
    func folder(on computer: String) -> String? { kept.folders[computer] }

    func pickPhone() { kept.onPhone = true }

    func pick(computer: String, agent: String? = nil, folder: String? = nil) {
        // What runs on a computer is Agent.
        ChatModeSwitch.remembersChat = false
        var next = kept
        next.computer = computer
        next.onPhone = false
        if let agent, !agent.isEmpty { next.agents[computer] = agent }
        if let folder, !folder.isEmpty { next.folders[computer] = folder }
        kept = next
    }

    /// Computers that are no longer here take what was kept of them along.
    func forget(where gone: (String) -> Bool) {
        var next = kept
        if let computer = next.computer, gone(computer) {
            next.computer = nil
            next.onPhone = true
        }
        next.agents = next.agents.filter { !gone($0.key) }
        next.folders = next.folders.filter { !gone($0.key) }
        kept = next
    }
}

/// A session about to be made on a computer: which one, which agent, which folder, what the agent
/// lets be chosen, and the first message. One for the window: what is written stays while the page
/// is away, or shows this phone instead.
@MainActor
@Observable
final class RemoteNewSession: RemoteComposing {
    /// The page in the shell's one selection, beside the sessions' own ids.
    nonisolated static let selection = "new-on-computer"

    private(set) var deviceId = ""
    /// The agent's type on that computer.
    private(set) var agentType = ""
    /// The folder's path there; empty until there is one.
    private(set) var folder = ""
    /// The computer's projects, the ones worked in last first.
    private(set) var projects: [RemoteProject] = []
    /// Computers whose agents have been read: only then is none of them none.
    private var agentsRead: Set<String> = []
    /// The agent is last time's, not one asked for here: stopped since, it gives way to one that is ready.
    @ObservationIgnored private var recalled = false

    /// What the agent offers for a new session in this folder, and what it has chosen itself.
    private(set) var selections: [RemoteSelection] = []
    private(set) var commands: [RemoteCommand] = []
    private var capabilities = RemoteCapabilities()
    /// Settings changed here, by id: the rest is left to the agent.
    @ObservationIgnored private var changed: [String: JSON] = [:]
    /// The computer and agent `selections` are of.
    @ObservationIgnored private var preparedFor = ""
    /// Only the last question's answer counts.
    @ObservationIgnored private var asking = 0

    var draft = "" {
        didSet { if draft != oldValue, !uncertain, failure != nil { failure = nil } }
    }
    var attachments: [RemoteUpload] = []
    var mentions: [RemoteMention] = []
    @ObservationIgnored let voice = VoiceInput()
    private(set) var quoteRequest = 0
    /// The page is about to show in place of one with the keyboard up.
    @ObservationIgnored var takesKeyboard = false
    /// The blank conversation on this phone the page was turned from, to go back to.
    @ObservationIgnored var phoneSession: String?

    /// One id for the session however often sending is tried: the computer makes it once.
    @ObservationIgnored private var requestId = UUID().uuidString.lowercased()
    private(set) var sending = false
    private(set) var failure: String?
    /// `failure` says the session may have been made after all: that stays until it is tried again.
    @ObservationIgnored private var uncertain = false
    /// The session made from here: the page on screen goes on as it.
    private(set) var created: String?

    private var store: RemoteStore { .shared }
    private var starts: RemoteStarts { .shared }

    // MARK: What the page reads

    var device: RemoteDevice? { store.device(deviceId) }
    var agents: [RemoteAgent] { store.agents(on: deviceId) }
    var agent: RemoteAgent? { agents.first { $0.type == agentType } }
    var noAgents: Bool { device?.usable == true && agents.isEmpty && agentsRead.contains(deviceId) }
    var usable: Bool { device?.usable == true }
    /// The folder by its project's name, or its own.
    var folderName: String? {
        guard !folder.isEmpty else { return nil }
        return projects.first { $0.path == folder }?.name ?? RemoteProjectFolders.name(of: folder)
    }

    private func selection(_ roles: String...) -> RemoteSelection? { selections.first { roles.contains($0.role) && !$0.toggle && !$0.multiple } }
    var model: RemoteSelection? { selection("model") }
    var effort: RemoteSelection? { selection("effort", "thought_level") }
    var permission: RemoteSelection? { selections.first(where: \.isPermission) }

    /// What `prepare` depends on.
    var context: [String] { [deviceId, agentType, folder, agent?.ready == true ? "ready" : "", usable ? "usable" : ""] }

    // MARK: The input

    var quotes: [String] { [] }
    var cwd: String? { folder.isEmpty ? nil : folder }
    var sessionId: String? { nil }
    var loaded: Bool { true }
    var struggling: Bool { false }
    var busy: Bool { false }
    var canSend: Bool { !sending && usable && agent?.ready == true && !folder.isEmpty }
    var sendWaits: Bool { false }
    var canSteer: Bool { false }
    var canQueue: Bool { false }
    var canAttach: Bool { usable && (capabilities.allows("input_file") || capabilities.allows("input_image")) }
    var canChoose: Bool { !selections.isEmpty }
    var canCommand: Bool { !commands.isEmpty }
    var canInterrupt: Bool { false }

    func removeQuote(at index: Int) {}
    func loadCommands() async {}
    func interrupt() async {}

    // MARK: Choosing where

    /// Show the page for `target`; what it leaves open is as it was last time. Nothing written is lost.
    func open(_ target: RemoteSessionTarget) {
        created = nil
        guard !sending else { return }
        let device = target.deviceId ?? starts.lastComputer?.id ?? store.devices.first(where: \.usable)?.id ?? store.devices.first?.id ?? ""
        recalled = target.agentId == nil
        if device != deviceId { move(to: device) } else { readProjects() }
        if let agent = target.agentId { agentType = RemoteId.split(agent).own }
        if let project = store.project(target.projectId), project.deviceId == deviceId { folder = project.path }
        settle()
    }

    /// The person picked another computer.
    func pick(device id: String) {
        guard id != deviceId, !sending else { return }
        recalled = true
        move(to: id)
        settle()
        starts.pick(computer: id)
    }

    func pick(agent type: String) {
        agentType = type
        recalled = false
        clearFailure()
        // One that cannot be started, picked to see why, is not where the next one begins.
        if agent?.ready == true { starts.pick(computer: deviceId, agent: type) }
    }

    func pick(folder path: String) {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        folder = path
        clearFailure()
        starts.pick(computer: deviceId, folder: path)
    }

    /// Something else is about to be started: it is not the one that may have been made.
    private func clearFailure() {
        failure = nil
        guard uncertain else { return }
        uncertain = false
        requestId = UUID().uuidString.lowercased()
    }

    private func move(to device: String) {
        deviceId = device
        agentType = starts.agent(on: device) ?? ""
        folder = starts.folder(on: device) ?? ""
        clearFailure()
        readProjects()
    }

    /// The computers changed. False when the one chosen has gone, which leaves this phone; opened
    /// before any was known, it takes the first that is on.
    func follow() -> Bool {
        if device == nil, !sending {
            guard deviceId.isEmpty, let next = store.devices.first(where: \.usable) else { return false }
            move(to: next.id)
        } else {
            readProjects()
        }
        settle()
        return true
    }

    func readProjects() {
        var last: [String: Date] = [:]
        for session in store.listed() where session.deviceId == deviceId {
            if let id = session.projectId, session.sortAt > last[id] ?? .distantPast { last[id] = session.sortAt }
        }
        func recency(_ project: RemoteProject) -> Date { last[project.id] ?? project.updated ?? .distantPast }
        let next = store.projects.filter { $0.deviceId == deviceId }.map { ($0, recency($0)) }.sorted { $0.1 > $1.1 }.map(\.0)
        if next != projects { projects = next }
        settle()
    }

    /// What has not been chosen is filled in: the first agent that is ready, the folder worked in last.
    private func settle() {
        if folder.isEmpty, let recent = projects.first { folder = recent.path }
        // One remembered is waited for until the computer has said which it has.
        let known = agentsRead.contains(deviceId)
        if !agents.isEmpty, agent == nil ? agentType.isEmpty || known : known && recalled && agent?.ready == false {
            agentType = (agents.first(where: \.ready) ?? agent ?? agents.first)?.type ?? ""
        }
    }

    /// Which agents the computer has now.
    func readAgents() async {
        let id = deviceId
        guard usable else { return }
        await store.loadAgents(on: id)
        guard !Task.isCancelled, id == deviceId else { return }
        agentsRead.insert(id)
        settle()
        recalled = false
    }

    // MARK: What the agent offers

    func prepare() async {
        let subject = RemoteId.join(deviceId, agentType)
        if preparedFor != subject {
            preparedFor = subject
            selections = []
            commands = []
            capabilities = RemoteCapabilities()
            changed = [:]
        }
        guard usable, agent?.ready == true, !folder.isEmpty else { return }
        await inspect()
    }

    private func inspect() async {
        asking += 1
        let mine = asking
        guard let value = try? await store.links.call(deviceId, RemoteService.agents, "inspect_context", [
            "agent": .string(agentType), "cwd": .string(folder), "draft_selections": .object(changed),
        ], timeout: .seconds(45)), !Task.isCancelled, mine == asking else { return }
        selections = value["selections"].array.compactMap(RemoteSelection.init).filter { $0.locked == nil }
        // One that acts on a session has none yet to act on.
        commands = value["commands"].array.compactMap(RemoteCommand.init).filter { !$0.action }
        capabilities = RemoteCapabilities(value["capabilities"])
        let known = Set(selections.map(\.id))
        changed = changed.filter { known.contains($0.key) }
    }

    /// A choice can bring others with it (a model has its own levels), so the agent is asked again.
    func pick(_ selection: RemoteSelection, _ option: String?) {
        guard let index = selections.firstIndex(where: { $0.id == selection.id }), !sending else { return }
        changed[selection.id] = selections[index].value(picking: option)
        selections[index].pick(option)
        Task { await inspect() }
    }

    // MARK: Between this phone and a computer

    func requestKeyboard() { quoteRequest += 1 }

    /// The draft of the same page on this phone comes along.
    func adopt(_ carried: ComposerModel.CarriedDraft) {
        let text = carried.text
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft = text } else if !text.isEmpty { draft += "\n" + text }
        for attachment in carried.attachments {
            guard let file = attachment.file, let data = try? Data(contentsOf: file) else { continue }
            let type = if case .image(let type, _, _) = attachment.kind { type } else { UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream" }
            attachments.append(RemoteUpload(name: attachment.name, mediaType: type, data: data))
        }
        carried.discard()
    }

    /// The draft, taken along to the same page on this phone. What `@` named stays known here.
    func carryOut() -> ComposerModel.CarriedDraft? {
        guard !sending, !draft.isEmpty || !attachments.isEmpty else { return nil }
        let files = attachments.compactMap { upload -> DraftAttachment? in
            guard let copy = try? PickedMovie.stage(upload.data, name: upload.name) else { return nil }
            var kind = DraftAttachment.Kind.file(url: copy)
            if ["image/jpeg", "image/png", "image/webp", "image/gif"].contains(upload.mediaType), let preview = DraftImage.preview(upload.data) {
                kind = .image(mediaType: upload.mediaType, file: copy, preview: UIImage(cgImage: preview))
            }
            return DraftAttachment(name: upload.name, bytes: upload.data.count, kind: kind,
                                   upload: .uploading(loaded: 0, total: Int64(upload.data.count)), origin: upload.libraryAsset == nil ? .unknown : .library)
        }
        let carried = ComposerModel.CarriedDraft(text: draft, quotes: [], attachments: files, spoken: false, model: nil, sends: false)
        draft = ""
        attachments = []
        clearFailure()
        return carried
    }

    // MARK: Starting

    func send(_ wish: RemoteSessionModel.Delivery) async {
        guard canSend, let agent else { return }
        let words = draft.trimmingCharacters(in: .whitespacesAndNewlines), files = attachments
        guard !words.isEmpty || !files.isEmpty else { return }
        var invocation: JSON = .null
        if files.isEmpty, let slash = RemoteSlash(words), slash.commandLike, let command = commands.first(where: { $0.name.lowercased() == slash.command }) {
            let arguments = slash.rest.trimmingCharacters(in: .whitespacesAndNewlines)
            if let reason = command.disabledReason { failure = reason; return }
            if command.arguments == "required", arguments.isEmpty { failure = String(localized: "这条指令要带参数"); return }
            invocation = .object(["id": .string(command.id), "name": .string(command.name), "args": .string(arguments)].filter { $0.value != "" })
        }
        let named = RemoteMentions.present(mentions, in: words)
        let message = named.isEmpty ? words : RemoteMentions.compile(words, named, here: deviceId, chinese: AppLanguage.code.hasPrefix("zh"))
        let device = deviceId, path = folder, request = requestId
        sending = true
        failure = nil
        uncertain = false
        defer { sending = false }
        var submitted = false
        do {
            let cwd = try await store.project(on: device, path: path)
            var parts: [JSON] = message.isEmpty ? [] : [["type": "text", "text": .string(message)]]
            for file in files { parts.append(try await RemoteAttachmentUpload.send(file, to: device, session: nil)) }
            submitted = true
            var first: [String: JSON] = ["client_msg_id": .string(request), "parts": .array(parts)]
            if !invocation.isNull { first["command"] = invocation }
            let value = try await store.links.call(device, RemoteService.sessions, "create", [
                "client_request_id": .string(request), "agent": .string(agent.type), "cwd": .string(cwd), "selections": .object(changed),
                "initial_send": .object(first),
            ], again: true, timeout: .seconds(90))
            guard let session = store.upsert(value["session"], of: device) else { throw RemoteError.unreadable }
            RemoteStats.record("new", ["agent": RemoteStats.agent(agent.type), "mentions": .number(Double(named.count))])
            Haptics.success()
            starts.pick(computer: device, agent: agent.type, folder: path)
            // Its page opens on the words, not on an empty one until the computer has told it of them.
            store.began(session.id, with: RemotePendingMessage(id: request, text: words, attachments: files, delivery: .accepted))
            draft = ""
            attachments = []
            mentions = []
            requestId = UUID().uuidString.lowercased()
            // What was chosen was for this one (letting it do anything unasked, say): the next starts
            // from the agent's own settings.
            preparedFor = ""
            created = session.id
        } catch {
            let problem = RemoteError(error)
            RemoteStats.ended("new", error, ["agent": RemoteStats.agent(agent.type)])
            Haptics.error()
            // Past this point the session may exist: say so rather than invite a second one.
            uncertain = submitted && !problem.definite
            failure = uncertain
                ? String(localized: "不确定会话是否已创建，请先看看会话列表，避免重复创建。\(problem.message)")
                : problem.message
            if problem.definite { requestId = UUID().uuidString.lowercased() }
        }
    }
}
