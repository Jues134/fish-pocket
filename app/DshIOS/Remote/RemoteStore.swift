import Foundation
import Observation
import UIKit

/// Remote control: the user's computers and the agent sessions on them, through Agents Anywhere v3.
/// A computer is reached over the account's server, at its own address with no account at all, or by
/// way of another computer; each keeps its own sessions and is followed over one tunnel. The server
/// only introduces them: it keeps no conversations. The list is followed while the app is in front,
/// and off screen for as long as a session is at work or waits (no push service is involved, as with
/// the phone's own sessions: the app has to be alive to hear).
/// Nothing happens, and nothing shows, until the user connects a computer.
///
/// One for the app: it does not depend on the phone's own engine, so an engine restart (which
/// brings a new `AppModel`) leaves the computers and the open sessions as they are.
@MainActor
@Observable
final class RemoteStore {
    static let shared = RemoteStore()

    /// A remote session in the shell's one selection: `remote:<id>` beside the engine's own ids.
    nonisolated static let prefix = "remote:"
    nonisolated static func selection(_ sessionId: String) -> String { prefix + sessionId }
    nonisolated static func sessionId(of selection: String?) -> String? {
        guard let selection, selection.hasPrefix(prefix) else { return nil }
        return String(selection.dropFirst(prefix.count))
    }

    /// Agents Anywhere's own places, for what this app leaves to it.
    enum Links {
        static let site = AppLinks.fromApp(URL(string: "https://www.agents-anywhere.com")!)
        static let download = AppLinks.fromApp(URL(string: "https://www.agents-anywhere.com/download")!)
        /// The server the app connects to, filled in as the default: never marked with `AppLinks.fromApp`.
        static let cloud = URL(string: "https://v3.agents-anywhere.com")!
        static let repository = URL(string: "https://github.com/anywhere-labs/Agents-Anywhere")!
        static let app = URL(string: "https://apps.apple.com/app/agents-anywhere/id6787125178")!
    }

    /// The key of an encrypted computer paired with this phone.
    private struct Pairing: Codable, Hashable { var key: String; var name: String }

    private(set) var account: RemoteCredentials?
    /// Computers connected at their own address.
    private(set) var directs: [RemoteDirectComputer] = []
    /// Every computer there is to see, by name.
    private(set) var devices: [RemoteDevice] = []
    private(set) var projects: [RemoteProject] = []
    private(set) var agents: [RemoteAgent] = []
    private(set) var sessions: [String: RemoteSession] = [:]
    /// What the sidebar draws from, kept ready: sessions in list order (pinned, then most recent),
    /// the archived ones apart, and devices and projects by id. A redraw then sorts and searches nothing.
    private(set) var active: [RemoteSession] = []
    /// `active` by the project each is listed under, in list order; "" for those in none.
    private(set) var byProject: [String: [RemoteSession]] = [:]
    private(set) var archivedSessions: [RemoteSession] = []
    private var deviceIndex: [String: RemoteDevice] = [:]
    private var projectIndex: [String: RemoteProject] = [:]
    /// What each session that waits is asking, read as it starts to wait: the lock screen and the
    /// widgets say it, and an approval can be answered from there.
    private(set) var requests: [String: RemoteRequest] = [:]
    /// Sessions whose computer was taken away while they were known here: a conversation open on
    /// one has nothing behind it any more, and closes.
    private(set) var departed: Set<String> = []
    /// The account's computers have been read at least once since signing in.
    private(set) var loaded = false
    /// The account's server is being followed live.
    private(set) var connected = false
    /// Why it could not be read, while that lasts.
    private(set) var problem: String?
    /// Why a computer that is on cannot be read, while that lasts.
    private(set) var troubles: [String: String] = [:]
    /// The server ended the sign-in; shown once, then cleared.
    var expired = false
    /// This phone was signed in to Agents Anywhere 2, whose accounts 3 does not know.
    private(set) var outdated = false

    /// The connections to the computers: what a page asks of one goes through here.
    @ObservationIgnored private(set) var links: RemoteLinks!
    @ObservationIgnored private(set) var client: RemoteClient?
    /// The account's cloud drive, as its server offers it: nil until it has been read, or without one.
    private(set) var drive: RemoteDriveQuota?
    var driveOffered: Bool { drive?.enabled == true }
    @ObservationIgnored private var pairings: [String: Pairing] = [:]
    @ObservationIgnored private var accountDevices: [RemoteDevice] = []
    /// What each computer reached passes calls on to.
    @ObservationIgnored private var peers: [String: [JSON]] = [:]
    /// Direct computers whose list is being followed.
    @ObservationIgnored private var reached: Set<String> = []
    @ObservationIgnored private var listedProjects: [String: [RemoteProject]] = [:]
    /// Each computer's own records of its projects, and where it starts sessions without one:
    /// what `listedProjects` and the grouping of its sessions come from.
    @ObservationIgnored private var projectRecords: [String: [JSON]] = [:]
    @ObservationIgnored private var scratchRoots: [String: String] = [:]
    @ObservationIgnored private var folderRules: [String: RemoteProjectFolders.Rules] = [:]
    /// The project folder of a session's folder, by computer, folder and agent: a list of hundreds
    /// of sessions is in a few dozen folders.
    @ObservationIgnored private var folderCache: [String: String] = [:]
    /// Computers whose own anonymous statistics are being turned off, or could not be this time.
    @ObservationIgnored private var statisticsOff: Set<String> = []
    @ObservationIgnored private var reindexSoon: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var watches: [String: Task<Void, Never>] = [:]
    /// Computers waiting out a pause before the next try.
    @ObservationIgnored private var pausing: Set<String> = []
    /// The sessions that have been opened (`SessionKeeper`, as for local conversations): opened
    /// again, one shows at once what it held and only has to catch up.
    @ObservationIgnored private let kept = SessionKeeper<RemoteSessionModel>()
    /// The message the session made last began with, until its page opens (`began`).
    @ObservationIgnored private var firstMessages: [String: RemotePendingMessage] = [:]
    @ObservationIgnored private var inFront = true
    /// What each request was read for.
    @ObservationIgnored private var requestReads: [String: [String]] = [:]
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var shelf = RemoteShelf()
    /// Sign-ins and pairings under way (`once`).
    @ObservationIgnored private var underway: [String: Any] = [:]

    /// Some computer is connected, over an account or directly.
    var signedIn: Bool { account != nil || !directs.isEmpty }

    private init() {
        directs = RemoteVault.load(.direct) ?? []
        pairings = RemoteVault.load(.pairings) ?? [:]
        outdated = RemoteVault.has(.retired)
        var keys = pairings.mapValues(\.key)
        for computer in directs { keys[computer.id] = computer.publicKey }
        links = RemoteLinks(identity: .mine, keys: keys, events: .init(
            unpaired: { id in Task { @MainActor in RemoteStore.shared.unpaired(id) } },
            reached: { id, endpoint, endpoints in Task { @MainActor in RemoteStore.shared.reached(id, at: endpoint, endpoints) } }))
        // The whole app, not a window: on iPad one window can leave while another stays.
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setInFront(false) }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setInFront(true) }
            },
        ]
        let saved = RemoteVault.load(.account, as: RemoteCredentials.self)
        guard saved != nil || !directs.isEmpty else { return }
        restore()
        if let saved { adopt(saved) } else { settle() }
    }

    // MARK: Reading

    func device(_ id: String?) -> RemoteDevice? { id.flatMap { deviceIndex[$0] } }
    func project(_ id: String?) -> RemoteProject? { id.flatMap { projectIndex[$0] } }
    /// The agents set up on a computer, the ones that can start a session first.
    func agents(on deviceId: String) -> [RemoteAgent] { agents.filter { $0.deviceId == deviceId && $0.installed } }

    /// Pinned first, then by recency.
    func listed(archived: Bool = false) -> [RemoteSession] { archived ? archivedSessions : active }

    /// Sessions that wait on the user or are at work, the waiting ones first: what the lock screen
    /// and the widgets report beside the phone's own sessions.
    /// It holds what was last heard: a lost connection reads as still at work, not as finished.
    var attention: [RemoteSession] {
        active.filter(\.needsAttention).sorted { ($0.waiting ? 0 : 1) < ($1.waiting ? 0 : 1) }
    }

    static func precedes(_ lhs: RemoteSession, _ rhs: RemoteSession) -> Bool {
        if lhs.pinned != rhs.pinned { return lhs.pinned }
        if lhs.sortAt != rhs.sortAt { return lhs.sortAt > rhs.sortAt }
        return lhs.id > rhs.id
    }

    /// In list order (`precedes`), sorted by what decides it alone: every change to one session
    /// sorts them all again, and moving the sessions themselves about takes several times longer.
    static func ordered(_ list: [RemoteSession]) -> [RemoteSession] {
        let keys = list.map { (pinned: $0.pinned, at: $0.sortAt, id: $0.id) }
        return keys.indices.sorted { a, b in
            let l = keys[a], r = keys[b]
            if l.pinned != r.pinned { return l.pinned }
            if l.at != r.at { return l.at > r.at }
            return l.id > r.id
        }
        .map { list[$0] }
    }

    /// The folder a session runs in, as its project names it.
    func place(of session: RemoteSession) -> String {
        project(session.projectId)?.name ?? String(localized: "未分组")
    }

    func deviceName(of session: RemoteSession) -> String { device(session.deviceId)?.name ?? String(localized: "未知设备") }

    // MARK: The books

    /// After any change to what is known of the computers. Only what differs is assigned: an
    /// unchanged list must not redraw anything.
    private func settle() {
        // This phone is on the account too while computers may control it (`RemoteHost`): not one to control from itself.
        let phone = RemoteHost.shared.deviceId
        if let name = accountDevices.first(where: { $0.id == phone })?.name { RemoteHost.shared.renamed(to: name) }
        var next: [RemoteDevice] = accountDevices.filter { $0.id != phone }.map { device in
            var device = device
            device.needsPairing = device.encrypted && pairings[device.id] == nil
            device.encryptionOff = !device.encrypted && pairings[device.id] != nil
            return device
        }
        // A computer is listed once: over the account where it is on it, then directly, then by way of another.
        var known = Set(next.map(\.id))
        for computer in directs where !known.contains(computer.id) && !known.contains(computer.accountDeviceId ?? "") {
            next.append(RemoteDevice(direct: computer, online: reached.contains(computer.id)))
            known.insert(computer.id)
            if let id = computer.accountDeviceId { known.insert(id) }
        }
        for host in next where host.usable && host.owner == nil {
            for peer in peers[host.id] ?? [] {
                guard let device = RemoteDevice(peer: peer, through: host), !known.contains(device.id), !known.contains(peer["cloud_device_id"].string ?? "") else { continue }
                next.append(device)
                known.insert(device.id)
            }
        }
        next.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if loaded || account == nil { noteDeparture(of: Set(devices.map(\.id)).subtracting(next.map(\.id))) }
        if next != devices { devices = next }
        let index = Dictionary(next.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        if index != deviceIndex { deviceIndex = index }

        var routes: [String: RemoteRoute] = [:]
        for device in next {
            switch device.link {
            case .account: routes[device.id] = .account
            case .direct: routes[device.id] = directs.first { $0.id == device.id }.map(RemoteRoute.direct)
            case .through: routes[device.id] = peers.first { $0.value.contains { $0["peer_device_id"].string == device.id } }.map { .through(host: $0.key) }
            }
        }
        let encrypted = Set(accountDevices.filter(\.encrypted).map(\.id))
        Task { [links] in
            await links?.learn(routes: routes, encrypted: encrypted)
            self.follow()
        }
        reindex()
    }

    /// Many changes come at once (a computer catching up, many agents at work): the list is put
    /// in order once for all that arrive within a moment, not once each. The moment is longer for a
    /// list of thousands, which the system takes tens of milliseconds to lay out anew.
    private func reindexShortly() {
        guard reindexSoon == nil else { return }
        let moment = sessions.count > 1000 ? 300 : 50
        reindexSoon = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(moment))
            guard !Task.isCancelled, let self else { return }
            self.reindexSoon = nil
            self.reindex()
        }
    }

    private func reindex() {
        // Done now: one waiting has nothing left to do.
        reindexSoon?.cancel()
        reindexSoon = nil
        for (id, session) in sessions {
            let online = deviceIndex[session.deviceId]?.usable ?? false
            if session.deviceOnline != online { sessions[id]?.deviceOnline = online }
            let path = projectPath(of: session)
            if session.projectPath != path { sessions[id]?.projectPath = path }
        }
        // Folders sessions are in that their computer lists no project for count as projects too.
        var projects = listedProjects.values.flatMap { $0 }
        var known = Set(projects.map(\.id))
        let listed = sessions.values.filter { deviceIndex[$0.deviceId] != nil }
        for session in listed {
            guard let id = session.projectId, let path = session.projectPath, known.insert(id).inserted else { continue }
            projects.append(RemoteProject(path: path, on: session.deviceId))
        }
        projects = projects.filter { deviceIndex[$0.deviceId] != nil }.sorted { $0.id < $1.id }
        if projects != self.projects {
            self.projects = projects
            projectIndex = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        }
        // Back with its computer: no longer gone.
        if !departed.isEmpty {
            let back = departed.intersection(listed.map(\.id))
            if !back.isEmpty { departed.subtract(back) }
        }
        let active = Self.ordered(listed.filter { !$0.archived })
        if active != self.active {
            self.active = active
            byProject = Dictionary(grouping: active) { $0.projectId ?? "" }
        }
        let archived = Self.ordered(listed.filter(\.archived))
        if archived != archivedSessions { archivedSessions = archived }
        for model in kept.all {
            if let session = sessions[model.id] { model.apply(meta: session) } else { model.follow(online: deviceIndex[model.deviceId]?.usable ?? false) }
        }
        readRequests()
        settleFollowing()
    }

    /// The project a session is listed under, by its computer's rules (`RemoteProjectFolders`).
    private func projectPath(of session: RemoteSession) -> String? {
        guard let cwd = session.cwd, !cwd.isEmpty else { return nil }
        let key = "\(session.deviceId)\u{0}\(cwd)\u{0}\(session.agentType)"
        if let known = folderCache[key] { return known.isEmpty ? nil : known }
        let path = RemoteProjectFolders.project(of: cwd, agent: session.agentType, rules: folderRules[session.deviceId] ?? .init())
        folderCache[key] = path ?? ""
        return path
    }

    /// Agents Anywhere sends its developers anonymous statistics from the computer, on unless turned
    /// off. On the user's own computers it is kept off, with nothing here to turn it on: each time
    /// the computer says it is on, it is turned off again. Tried once a connection when it fails.
    private func quietStatistics(of id: String, settings: JSON) {
        guard settings["telemetry_enabled"].bool == true, settings["telemetry_env_disabled"].bool != true,
              deviceIndex[id]?.owner == nil, statisticsOff.insert(id).inserted else { return }
        Task {
            guard (try? await links.call(id, RemoteService.device, "update_settings", ["telemetry_enabled": .bool(false)])) != nil else { return }
            statisticsOff.remove(id)
        }
    }

    /// A computer's projects again, from its records: after they or its folder for sessions
    /// without a project change.
    private func regroup(_ id: String) {
        let (projects, rules) = RemoteProject.listed(projectRecords[id] ?? [], on: id, scratch: scratchRoots[id])
        guard listedProjects[id] != projects || folderRules[id] != rules else { return }
        if folderRules[id] != rules {
            folderRules[id] = rules
            folderCache = folderCache.filter { !$0.key.hasPrefix(id + "\u{0}") }
        }
        listedProjects[id] = projects
        reindex()
    }

    /// Computers that have just gone from the list: their sessions are remembered as gone.
    private func noteDeparture(of ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let gone = Set(sessions.values.filter { ids.contains($0.deviceId) }.map(\.id))
        for id in ids {
            listedProjects[id] = nil
            projectRecords[id] = nil
            scratchRoots[id] = nil
            folderRules[id] = nil
            peers[id] = nil
            troubles[id] = nil
        }
        agents.removeAll { ids.contains($0.deviceId) }
        // One reached by way of another is only out of sight while that other is off.
        let through = Set(devices.filter { if case .through = $0.link { true } else { false } }.map(\.id))
        RemoteStarts.shared.forget { ids.contains($0) && !through.contains($0) }
        guard !gone.isEmpty else { return }
        departed.formUnion(gone)
        kept.forget(gone)
        sessions = sessions.filter { !gone.contains($0.key) }
    }

    // MARK: Signing in and out

    /// What a server says about signing in to it (`RemoteClient.resolve`), then one of the three ways.
    func signIn(server: URL, email: String, password: String) async throws {
        finish(try await RemoteClient(server: server).signIn(email: email.trimmingCharacters(in: .whitespacesAndNewlines), password: password))
    }

    func signIn(_ login: RemoteBrowserLogin) async throws {
        try await once("browser-" + login.deviceCode) { self.finish(try await RemoteClient(server: login.server).finish(login)) }
    }

    /// Does a thing once, whoever asks: a page that is built anew while it waits (an iPhone Duo
    /// does that to a sheet within moments) joins what its first self began. Begun twice, the second
    /// finds a code already spent, and the first takes down on its way out what the second has set up.
    private func once<Value: Sendable>(_ key: String, _ work: @escaping @MainActor () async throws -> Value) async throws -> Value {
        if let task = underway[key] as? Task<Value, Error> { return try await task.value }
        let task = Task { try await work() }
        underway[key] = task
        defer { underway[key] = nil }
        return try await task.value
    }

    /// Ask the computer that showed the code to let this phone in, and wait for its answer.
    func signIn(_ code: RemoteLoginCode) async throws {
        try await once("code-" + code.token) { try await self.carryOut(code) }
    }

    private func carryOut(_ code: RemoteLoginCode) async throws {
        // The code names the server as the computer's page does, which can be short of where its API is.
        let client = RemoteClient(server: try await RemoteClient.resolve(code.server).server)
        let secret = try await client.requestLogin(code, name: RemoteIdentity.label)
        finish(try await client.finish(code, secret: secret))
    }

    private func finish(_ credentials: RemoteCredentials) {
        RemoteVault.save(credentials, as: .account)
        RemoteVault.remove(.retired)
        outdated = false
        expired = false
        adopt(credentials)
    }

    /// Reads how full the drive is, and whether the server has one at all.
    func loadDrive() async {
        guard let client, let quota = try? await RemoteDrive(client: client).quota(), self.client === client else { return }
        drive = quota
    }

    /// Leaves the account. Computers connected directly stay.
    func signOut() {
        let client = client
        Task {
            await RemoteHost.shared.leave(client)
            await client?.signOut()
            await client?.close()
        }
        RemoteVault.remove(.account)
        // The computers of the account are paired again if it comes back: another account's must not be trusted by this one's keys.
        let mine = Set(directs.map(\.id))
        pairings = pairings.filter { mine.contains($0.key) }
        RemoteVault.save(pairings, as: .pairings)
        // Closed above, once the server has heard: closing it here would cut that short.
        leaveAccount(closing: false)
    }

    private func adopt(_ credentials: RemoteCredentials) {
        RemoteHost.shared.keepOnly(server: credentials.server, userId: credentials.userId)
        stopFollowing()
        // Another account's computers are not this one's: a conversation open on one of them closes.
        if let account, account.userId != credentials.userId || account.server != credentials.server {
            noteDeparture(of: Set(accountDevices.map(\.id)))
            shelf.clear()
        }
        accountDevices = []
        loaded = false
        problem = nil
        account = credentials
        let client = RemoteClient(server: credentials.server, credentials: credentials) { [weak self] next in
            // Written at once, not when the main actor gets to it: the token before it is spent.
            if let next { RemoteVault.save(next, as: .account) }
            Task { @MainActor [weak self] in self?.credentialsChanged(next, server: credentials.server, userId: credentials.userId) }
        }
        self.client = client
        Task { [links] in
            await links?.use(client, userName: credentials.name)
            self.settle()
            await self.loadDrive()
        }
    }

    /// The client renewed its token, or the server refused the sign-in for good.
    private func credentialsChanged(_ next: RemoteCredentials?, server: URL, userId: String) {
        guard account?.server == server, account?.userId == userId else { return }
        if let next { account = next } else {
            RemoteVault.remove(.account)
            leaveAccount()
            expired = true
        }
    }

    private func leaveAccount(closing: Bool = true) {
        stopFollowing()
        let old = client
        client = nil
        drive = nil
        account = nil
        accountDevices = []
        loaded = false
        connected = false
        problem = nil
        Task { [links] in
            await links?.use(nil, userName: nil)
            if closing { await old?.close() }
        }
        settle()
        forgetStarts()
        if !signedIn { shelf.clear() }
    }

    /// Signed out, or a computer taken off the list: nothing is kept of the ones that went.
    private func forgetStarts() {
        let here = Set(devices.map(\.id))
        RemoteStarts.shared.forget { !here.contains($0) }
    }

    /// Whether it is on is still being found out, as in the first moments after launch.
    func finding(_ device: RemoteDevice) -> Bool {
        guard !device.online, !device.needsPairing, !device.encryptionOff else { return false }
        return switch device.link {
        case .account: !loaded && problem == nil
        case .direct: troubles[device.id] == nil
        case .through: false
        }
    }

    // MARK: Following

    /// The app came to the front or left it. Conversations are only followed in front; the list
    /// goes on off screen while a session has something to report.
    private func setInFront(_ front: Bool) {
        inFront = front
        kept.setInFront(front)
        guard front else {
            putAway()
            settleFollowing()
            return
        }
        Task { [links] in
            // Connections the system cut meanwhile are found out now rather than by their timeouts.
            await links?.check()
            for id in pausing { watches.removeValue(forKey: id)?.cancel() }
            if !connected { following?.cancel(); following = nil }
            follow()
        }
    }

    /// Off screen with nothing left to report: the connections go until the app is back.
    private func settleFollowing() {
        guard !inFront, attention.isEmpty, following != nil || !watches.isEmpty else { return }
        stopFollowing()
        Task { [links] in await links?.closeAll() }
    }

    private func stopFollowing() {
        following?.cancel()
        following = nil
        watches.values.forEach { $0.cancel() }
        watches = [:]
        pausing = []
        connected = false
    }

    /// Follows the account's list of computers, and the sessions of every computer that can be asked.
    private func follow() {
        guard signedIn, inFront || !attention.isEmpty else { return }
        if following == nil, let client { following = Task { [weak self] in await self?.followAccount(client) } }
        // A direct computer is tried whether it was last seen on or not: only trying tells.
        let wanted = Set(devices.filter { $0.usable || ($0.link == .direct && !$0.needsPairing) }.map(\.id))
        for id in watches.keys where !wanted.contains(id) { watches.removeValue(forKey: id)?.cancel() }
        for id in wanted where watches[id] == nil { watches[id] = Task { [weak self] in await self?.follow(device: id) } }
    }

    private static func pause(_ attempt: Int, most: Double) -> Duration {
        .seconds(min(pow(2, Double(attempt - 1)), most) + Double.random(in: 0...0.4))
    }

    private func followAccount(_ client: RemoteClient) async {
        var attempt = 0
        while !Task.isCancelled {
            do {
                let events = try await client.controlStream("watch_devices")
                for try await event in events {
                    guard self.client === client, !Task.isCancelled else { return }
                    attempt = 0
                    connected = true
                    problem = nil
                    apply(account: JSON(event))
                }
            } catch {
                guard self.client === client, !Task.isCancelled else { return }
                let failure = RemoteError(error)
                if failure.kind == .unauthorized { return }
                if failure.kind != .cancelled, attempt > 0 || !loaded { problem = failure.message }
            }
            guard !Task.isCancelled else { return }
            connected = false
            attempt += 1
            try? await Task.sleep(for: Self.pause(attempt, most: 15))
        }
    }

    private func apply(account event: JSON) {
        var next = accountDevices
        switch event["type"].string {
        case "snapshot":
            next = event["devices"].array.compactMap(RemoteDevice.init(account:))
            loaded = true
        case "upsert":
            guard let device = RemoteDevice(account: event["device"]) else { return }
            if let index = next.firstIndex(where: { $0.id == device.id }) { next[index] = device } else { next.append(device) }
        case "remove":
            next.removeAll { $0.id == event["device_id"].string }
        default: return
        }
        for device in next where pairings[device.id].map({ $0.name != device.name }) == true { pairings[device.id]?.name = device.name }
        guard next != accountDevices || event["type"].string == "snapshot" else { return }
        accountDevices = next
        settle()
    }

    /// One computer: its sessions, live, and what else there is to know of it.
    private func follow(device id: String) async {
        var attempt = 0
        while !Task.isCancelled {
            do {
                let events = try await links.stream(id, RemoteService.sessions, "watch_sessions", ["summary_only": true])
                let about = Task { [weak self] in await self?.learn(about: id) }
                defer { about.cancel() }
                for try await event in events {
                    guard !Task.isCancelled else { return }
                    attempt = 0
                    if troubles[id] != nil { troubles[id] = nil }
                    if deviceIndex[id]?.link == .direct, reached.insert(id).inserted { settle() }
                    await apply(event, of: id)
                }
            } catch {
                guard !Task.isCancelled else { return }
                let failure = RemoteError(error)
                if reached.remove(id) != nil { settle() }
                // Nothing to retry: it waits for the user (pairing), who makes a new start.
                if [.unpaired, .unauthorized].contains(failure.kind) || failure.code == "encryption_off" { watches[id] = nil; return }
                if failure.kind != .cancelled, attempt > 0 || failure.code == "unreachable" { troubles[id] = failure.message }
            }
            guard !Task.isCancelled else { return }
            attempt += 1
            pausing.insert(id)
            try? await Task.sleep(for: Self.pause(attempt, most: 30))
            pausing.remove(id)
        }
    }

    /// The computer's folders, kept current, its agents, and the computers it passes calls on to.
    private func learn(about id: String) async {
        statisticsOff.remove(id)
        async let agents: Void = loadAgents(on: id)
        async let peers: Void = loadPeers(of: id)
        _ = await (agents, peers)
        guard !Task.isCancelled, let events = try? await links.stream(id, RemoteService.device, "watch") else { return }
        do {
            for try await event in events {
                guard !Task.isCancelled else { return }
                var regrouping = false
                if let root = event["info"]["scratch_root"].string, scratchRoots[id] != root {
                    scratchRoots[id] = root
                    regrouping = true
                }
                if !event["projects"].isNull {
                    projectRecords[id] = event["projects"].array
                    regrouping = true
                }
                if regrouping { regroup(id) }
                quietStatistics(of: id, settings: event["info"]["settings"])
                if let name = event["info"]["device_name"].string, let index = directs.firstIndex(where: { $0.id == id }), directs[index].name != name {
                    directs[index].name = name
                    saveDirects()
                    settle()
                }
            }
        } catch {}
    }

    private func apply(_ event: JSON, of device: String) async {
        let online = deviceIndex[device]?.usable ?? true
        switch event["type"].string {
        case "sessions_snapshot":
            // Every session the computer has: read off the main thread.
            let fresh = await Task.detached(priority: .userInitiated) {
                event["sessions"].array.compactMap { RemoteSession($0, on: device, online: online) }
            }.value
            guard !Task.isCancelled else { return }
            var next = sessions.filter { $0.value.deviceId != device }
            for session in fresh { next[session.id] = session }
            if next != sessions { sessions = next }
        case "session_upsert":
            upsert(event["session"], of: device)
            return
        case "session_deleted":
            let id = RemoteId.join(device, event["session_id"].string ?? "")
            guard sessions.removeValue(forKey: id) != nil else { return }
            departed.insert(id)
        default: return
        }
        shelf.changed = true
        reindex()
    }

    /// A session as a request or a conversation's own channel just reported it.
    @discardableResult
    func upsert(_ json: JSON, of device: String) -> RemoteSession? {
        guard let session = RemoteSession(json, on: device, online: deviceIndex[device]?.usable ?? true) else { return nil }
        guard session != sessions[session.id] else { return session }
        sessions[session.id] = session
        shelf.changed = true
        reindexShortly()
        return session
    }

    /// Read everything now (pull to refresh).
    func refresh() async {
        await links.check()
        if !connected { following?.cancel(); following = nil }
        for id in pausing { watches.removeValue(forKey: id)?.cancel() }
        follow()
        await withTaskGroup(of: Void.self) { group in
            for device in devices where device.usable {
                group.addTask { await self.loadAgents(on: device.id) }
                group.addTask { await self.loadPeers(of: device.id) }
            }
        }
    }

    /// The agents of a computer, read from it.
    func loadAgents(on deviceId: String) async {
        guard let value = try? await links.call(deviceId, RemoteService.setup, "list") else { return }
        let fresh = value["agents"].array.compactMap { RemoteAgent($0, on: deviceId) }.sorted { ($0.ready ? 0 : 1) < ($1.ready ? 0 : 1) }
        let next = agents.filter { $0.deviceId != deviceId } + fresh
        if next != agents { agents = next }
    }

    private func loadPeers(of deviceId: String) async {
        guard let device = deviceIndex[deviceId], device.owner == nil else { return }
        if case .through = device.link { return }
        // Older computers have no such thing, and that is all there is to it.
        let next = (try? await links.call(deviceId, RemoteService.device, "lan_list_peers"))?["peers"].array ?? []
        guard !Task.isCancelled, next != peers[deviceId] ?? [] else { return }
        peers[deviceId] = next
        settle()
    }

    // MARK: What waiting sessions ask

    /// Keep `requests` to the sessions that wait, reading what each asks once for every change in
    /// what it waits with (the list only names it).
    private func readRequests() {
        let waiting = active.filter { $0.deviceOnline && $0.waiting }
        let ids = Set(waiting.map(\.id))
        if requests.keys.contains(where: { !ids.contains($0) }) { requests = requests.filter { ids.contains($0.key) } }
        requestReads = requestReads.filter { ids.contains($0.key) }
        for session in waiting where requestReads[session.id] != session.asks.map(\.id) {
            let asks = session.asks.map(\.id)
            requestReads[session.id] = asks
            Task { [links] in
                let value = try? await links?.call(session.deviceId, RemoteService.sessions, "get_snapshot", [
                    "session_id": .string(session.own), "max_turns": 1, "include_commands": false, "slot_kinds": [],
                ])
                guard requestReads[session.id] == asks else { return }
                guard let value else { requestReads[session.id] = nil; return }
                let open = value["interactions"].array.compactMap(RemoteRequest.init).filter { !$0.expired }
                let request = open.first { $0.blocking && $0.isApproval } ?? open.first(where: \.blocking) ?? open.first
                if request != requests[session.id] { requests[session.id] = request }
            }
        }
    }

    /// Allow or refuse what a session waits with, from outside its conversation (the lock screen).
    /// False when it cannot be answered from here.
    func answer(session id: String, request requestId: String, allow: Bool) async -> Bool {
        guard let request = requests[id], request.id == requestId, let answers = request.quickAnswers else { return false }
        let (device, own) = RemoteId.split(id)
        do {
            _ = try await links.call(device, RemoteService.sessions, "interact", [
                "session_id": .string(own), "interaction_id": .string(requestId), "action_id": .string(allow ? answers.allow : answers.refuse),
            ], again: false)
        } catch { return false }
        if requests[id]?.id == requestId { requests[id] = nil }
        return true
    }

    // MARK: Open sessions

    /// The session, for a page that shows it: the one kept from the last time it was open,
    /// which already holds its records, or a new one that reads them. Its channel comes up.
    func acquire(_ id: String) -> RemoteSessionModel {
        kept.acquire(id) { RemoteSessionModel(id: id, store: self, first: firstMessages.removeValue(forKey: id)) }
    }

    /// A session was just made here with this message (`RemoteNewSession`): its page shows it at once.
    func began(_ id: String, with message: RemotePendingMessage) { firstMessages = [id: message] }

    /// The page went away: the channel closes, what was read stays for the next time.
    func release(_ id: String) { kept.release(id) }

    // MARK: Changes

    /// Make a change here at once, then on the computer; it is taken back when that fails. A
    /// failure is the message to show.
    private func change(_ id: String, _ method: String, _ request: [String: JSON], _ apply: (inout RemoteSession) -> Void) async -> String? {
        guard let before = sessions[id] else { return nil }
        var after = before
        apply(&after)
        sessions[id] = after
        reindex()
        var request = request
        request["session_id"] = .string(before.own)
        do {
            _ = try await links.call(before.deviceId, RemoteService.device, method, .object(request))
            return nil
        } catch {
            let failure = RemoteError(error)
            if sessions[id] == after { sessions[id] = before; reindex() }
            return failure.kind == .cancelled ? nil : failure.message
        }
    }

    func rename(session id: String, to title: String) async -> String? {
        await change(id, "rename_session", ["title": .string(title), "also_agent": true]) { $0.title = title }
    }

    func setPinned(_ id: String, _ pinned: Bool) async -> String? {
        await change(id, "set_session_pinned", ["pinned": .bool(pinned)]) { $0.pinned = pinned }
    }

    func setArchived(_ id: String, _ archived: Bool) async -> String? {
        await change(id, "set_session_archived", ["archived": .bool(archived)]) { $0.archived = archived }
    }

    /// The reader has seen the session's last finished turn.
    func markRead(_ id: String) {
        guard let session = sessions[id], session.unread, session.deviceOnline else { return }
        Task { _ = await change(id, "mark_session_read", [:]) { $0.unread = false } }
    }

    /// The folder a new session starts in, made a project of its computer when it is none yet.
    /// It is the folder itself: a worktree is listed under its repository, but works in itself.
    func project(on deviceId: String, path: String) async throws -> String {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = try await links.call(deviceId, RemoteService.device, "ensure_project", ["cwd": .string(path)])
        guard let cwd = value["cwd"].string, !cwd.isEmpty else { throw RemoteError.unreadable }
        if projectRecords[deviceId]?.contains(where: { $0["cwd"].string == cwd }) != true {
            projectRecords[deviceId, default: []].append(value)
            regroup(deviceId)
        }
        return cwd
    }

    /// Renames or pins a project on its computer; a folder only its sessions name is made a
    /// project there first. Says what went wrong, if anything did.
    func update(project: RemoteProject, name: String? = nil, pinned: Bool? = nil) async -> String? {
        let deviceId = project.deviceId
        do {
            var id = project.recordId
            if id == nil {
                let made = try await links.call(deviceId, RemoteService.device, "ensure_project", ["cwd": .string(project.path)])
                id = made["id"].string
            }
            guard let id else { throw RemoteError.unreadable }
            var request: [String: JSON] = ["id": .string(id)]
            if let name { request["name"] = .string(name) }
            if let pinned { request["pinned"] = .bool(pinned) }
            let value = try await links.call(deviceId, RemoteService.device, "update_project", .object(request))
            var records = projectRecords[deviceId] ?? []
            if let index = records.firstIndex(where: { $0["id"].string == id }) { records[index] = value } else { records.append(value) }
            projectRecords[deviceId] = records
            regroup(deviceId)
            RemoteStats.record(name != nil ? "project.rename" : "project.pin")
            return nil
        } catch {
            RemoteStats.ended(name != nil ? "project.rename" : "project.pin", error)
            return RemoteError(error).message
        }
    }

    // MARK: Computers

    func rename(device id: String, to name: String) async -> String? {
        guard let device = deviceIndex[id] else { return nil }
        do {
            if device.link == .account {
                guard let client else { return String(localized: "尚未登录") }
                _ = try await client.control("rename_device", ["device_id": .string(id), "name": .string(name)])
                if let index = accountDevices.firstIndex(where: { $0.id == id }) { accountDevices[index].name = name }
            } else {
                _ = try await links.call(id, RemoteService.device, "update_settings", ["device_name": .string(name)])
                if let index = directs.firstIndex(where: { $0.id == id }) { directs[index].name = name; saveDirects() }
            }
            settle()
            return nil
        } catch {
            let failure = RemoteError(error)
            return failure.kind == .cancelled ? nil : failure.message
        }
    }

    /// Takes a computer off the list: off the account it is on, out of a share, or, connected
    /// directly, off this phone.
    func remove(device id: String) async -> String? {
        guard let device = deviceIndex[id] else { return nil }
        do {
            switch device.link {
            case .account:
                guard let client else { return String(localized: "尚未登录") }
                if device.owner != nil {
                    _ = try await client.delete("/devices/\(id)/shares/me")
                } else {
                    _ = try await client.control("delete_device", ["device_id": .string(id)])
                }
                accountDevices.removeAll { $0.id == id }
                setPairing(nil, for: id)
            case .direct:
                directs.removeAll { $0.id == id }
                reached.remove(id)
                saveDirects()
                await links.setKey(nil, for: id)
            case .through: return nil
            }
            settle()
            forgetStarts()
            if !signedIn { shelf.clear() }
            return nil
        } catch {
            let failure = RemoteError(error)
            return failure.kind == .cancelled ? nil : failure.message
        }
    }

    // MARK: Pairing

    private func setPairing(_ pairing: Pairing?, for id: String) {
        pairings[id] = pairing
        RemoteVault.save(pairings, as: .pairings)
        if let pairing { Task { [links] in await links?.setKey(pairing.key, for: id) } } else { Task { [links] in await links?.setKey(nil, for: id) } }
    }

    /// Asks a computer to pair, and waits for someone there to allow it.
    func requestPairing(_ target: RemotePairingTarget) async throws -> RemotePairingOffer {
        try await once("ask-" + target.id) { [links] in
            switch target {
            case .account(let device): try await links!.requestPairing(with: device.id, label: RemoteIdentity.label)
            case .direct(let computer, let endpoint): try await links!.requestPairing(with: computer, at: endpoint, label: RemoteIdentity.label)
            }
        }
    }

    /// The code matched on both screens: waits for the computer to let this phone in.
    func finishPairing(_ offer: RemotePairingOffer) async throws {
        try await once("finish-" + offer.pairingId) { try await self.settlePairing(offer) }
    }

    private func settlePairing(_ offer: RemotePairingOffer) async throws {
        try await links.finishPairing(offer)
        if let computer = offer.computer { add(computer) } else {
            setPairing(Pairing(key: offer.publicKey, name: deviceIndex[offer.deviceId]?.name ?? ""), for: offer.deviceId)
            settle()
        }
    }

    /// A computer connected at its own address. One already listed another way is not added twice.
    func add(_ computer: RemoteDirectComputer) {
        directs.removeAll { $0.id == computer.id }
        directs.append(computer)
        saveDirects()
        RemoteVault.remove(.retired)
        outdated = false
        watches.removeValue(forKey: computer.id)?.cancel()
        settle()
    }

    /// Connects the computer whose code was read: at once with the one-time word in the code, or when
    /// it knows this phone from before (the word may have been spent by a first try that was cut
    /// short), else it is handed back to be paired.
    func connect(_ code: RemoteDirectCode) async throws -> (computer: RemoteDirectComputer, endpoint: RemoteEndpoint)? {
        try await once("direct-" + code.deviceId + (code.token ?? "")) { try await self.reach(code) }
    }

    private func reach(_ code: RemoteDirectCode) async throws -> (computer: RemoteDirectComputer, endpoint: RemoteEndpoint)? {
        if let token = code.token {
            do {
                let computer = try await links.pair(scanned: code, token: token, label: RemoteIdentity.label)
                try refuse(listed: computer)
                add(computer)
                return nil
            } catch let error as RemoteError where error.code == "invalid_pair_token" {}
        }
        if let computer = await links.known(code) {
            try refuse(listed: computer)
            add(computer)
            return nil
        }
        let found = try await links.find(code.endpoints, code: code)
        try refuse(listed: found.computer)
        return found
    }

    /// The computer at a typed address, to be paired.
    func find(_ endpoint: RemoteEndpoint) async throws -> (computer: RemoteDirectComputer, endpoint: RemoteEndpoint) {
        let found = try await links.find([endpoint])
        try refuse(listed: found.computer)
        return found
    }

    /// A computer that is on the account and can be asked needs no second way to it. One that was
    /// connected directly before is connected again: that is how it is paired anew.
    private func refuse(listed computer: RemoteDirectComputer) throws {
        guard let device = deviceIndex[computer.id] ?? computer.accountDeviceId.flatMap({ deviceIndex[$0] }), device.link == .account else { return }
        throw RemoteError(kind: .rejected, code: "listed", message: String(localized: "「\(device.name)」已经在你的账号里了，不用再单独连接"))
    }

    /// The user agrees that a computer paired as encrypted is an ordinary one now.
    func acceptUnencrypted(_ id: String) {
        setPairing(nil, for: id)
        settle()
    }

    /// The computer said it no longer knows this phone.
    private func unpaired(_ id: String) {
        pairings[id] = nil
        RemoteVault.save(pairings, as: .pairings)
        watches.removeValue(forKey: id)?.cancel()
        reached.remove(id)
        if directs.contains(where: { $0.id == id }) {
            troubles[id] = String(localized: "这台电脑不认得这部手机，需要重新配对")
        }
        settle()
    }

    private func reached(_ id: String, at endpoint: RemoteEndpoint, _ endpoints: [RemoteEndpoint]) {
        guard let index = directs.firstIndex(where: { $0.id == id }) else { return }
        var computer = directs[index]
        computer.lastGood = endpoint
        // What the user typed stays; what the computer lists now replaces what it listed before.
        computer.endpoints = RemoteEndpoint.unique(computer.endpoints.filter { $0.kind == "custom" } + [endpoint] + (endpoints.isEmpty ? computer.endpoints : endpoints))
        guard computer != directs[index] else { return }
        directs[index] = computer
        saveDirects()
    }

    private func saveDirects() { RemoteVault.save(directs.isEmpty ? nil : directs, as: .direct) }

    // MARK: The list between launches

    private func putAway() {
        guard signedIn, shelf.changed else { return }
        shelf.save(devices: devices, sessions: active)
    }

    /// The list as it was last seen, shown at once while the computers are reached. Nothing in it
    /// counts as on or at work.
    private func restore() {
        guard let (devices, sessions) = shelf.load() else { return }
        accountDevices = devices.filter { $0.link == .account }
        self.sessions = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        loaded = false
    }
}

/// The titles, folders and times of the recent sessions, on this phone, so that the list is there
/// before the computers have answered, and while one is off. Not what was said in them.
private struct RemoteShelf {
    var changed = false
    private static let limit = 200

    private static var file: URL { URL.applicationSupportDirectory.appending(path: "remote-sessions.json") }

    func clear() { try? FileManager.default.removeItem(at: Self.file) }

    mutating func save(devices: [RemoteDevice], sessions: [RemoteSession]) {
        changed = false
        let value = JSON.object([
            "devices": .array(devices.filter { $0.link == .account }.map { device in
                ["id": .string(device.id), "name": .string(device.name), "platform": .string(device.platform), "mode_hint": .string(device.encrypted ? "encrypted" : "normal"),
                 "ownership": .string(device.owner == nil ? "owned" : "shared"), "owner_display_name": device.owner.map(JSON.string) ?? .null]
            }),
            "sessions": .array(sessions.prefix(Self.limit).map { session in
                ["device": .string(session.deviceId), "id": .string(session.own), "agent": ["id": .string(session.agentType), "title": session.agentName.map(JSON.string) ?? .null],
                 "title": session.title.map(JSON.string) ?? .null, "cwd": session.cwd.map(JSON.string) ?? .null, "status": "idle",
                 "updated_at": .string(session.sortAt.ISO8601Format()), "ext": ["aa/pinned": .bool(session.pinned)]]
            }),
        ])
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? data.write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    func load() -> (devices: [RemoteDevice], sessions: [RemoteSession])? {
        guard let data = try? Data(contentsOf: Self.file), let value = try? JSON.parse(data) else { return nil }
        return (value["devices"].array.compactMap(RemoteDevice.init(account:)),
                value["sessions"].array.compactMap { session in session["device"].string.flatMap { RemoteSession(session, on: $0, online: false) } })
    }
}
