import Foundation
import MeshCall
import Network
import Observation
import UIKit

/// 让电脑控制这台设备: the other way round from the rest of remote control. This phone is put on the
/// user's own account as a device, and the computers they pair with it see and drive the
/// conversations here.
///
/// The connection, its encryption and everything a computer asks for live in the engine, in a thread
/// of their own (engine/plugins/ios-phone-host). The app keeps the switch and the keys, puts
/// the phone on the account and off it, and asks the user before a computer is let in. Off, the
/// engine has loaded and opened nothing for it.
@MainActor
@Observable
final class RemoteHost {
    static let shared = RemoteHost()

    /// The protocol this speaks, with what kind of device it is: the account only knows computers,
    /// and has no other place that says so while the phone is offline (`RemoteDevice.init(account:)`).
    private static var version: String { "3.0.0+" + RemoteIdentity.model.replacingOccurrences(of: " ", with: "-") }

    /// A computer let in: it may open the conversations here until it is taken off.
    struct Computer: Codable, Hashable, Identifiable {
        /// Its public key.
        var key: String
        var label: String
        var platform: String?
        var pairedAt: String
        var id: String { key }
    }

    /// This phone on an account: kept in the keychain, sent to the engine each time it starts.
    struct Record: Codable, Equatable {
        var server: URL
        var userId: String
        var deviceId: String
        var secret: String
        var privateKey: String
        var publicKey: String
        var name: String
        var on: Bool
        var computers: [Computer] = []
        /// Turned on with the guardian's passcode while minor mode was on.
        var guardian = false
    }

    enum Status: String { case off, connecting, online, waiting, stopped }
    enum Trouble: String {
        case offline, server, strange, incompatible, `internal`
        case signedOut = "signed-out"
    }

    /// A computer that asks to be let in, and how far that is.
    struct Pairing: Equatable, Identifiable {
        enum Step: String { case asked = "awaiting_allow", waiting = "pending_reveal", compare = "awaiting_approval" }
        var id: String
        var step: Step
        var label: String
        var code: String?
    }

    private(set) var record: Record? = RemoteVault.load(.host)
    private(set) var status = Status.off
    private(set) var trouble: Trouble?
    /// The keys of the computers that have something of this phone open now.
    private(set) var connected: Set<String> = []
    private(set) var pairing: Pairing?
    /// The account took this phone off: said until it is turned on again.
    private(set) var takenOff = false
    /// Being put on the account.
    private(set) var busy = false

    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var sending: Task<Void, Never>?
    @ObservationIgnored private var sent: JSON?
    @ObservationIgnored private var network: NWPathMonitor?
    @ObservationIgnored private var front: NSObjectProtocol?
    /// The device's id from the moment it is asked for: the account's list has it before the answer is here.
    @ObservationIgnored private var registering: String?
    @ObservationIgnored private var announced: String?
    /// Computers taken off that the engine has not confirmed yet: what it said a moment earlier must not bring them back.
    @ObservationIgnored private var revoking: Set<String> = []

    private init() {}

    var on: Bool { record?.on == true && !paused }
    /// Minor mode came on after it was turned on: a computer would be a way past the day's limit,
    /// so it needs the guardian's passcode once more.
    var paused: Bool { record?.on == true && Wellbeing.shared.minorOn && record?.guardian != true }
    /// Minor mode has closed the app's conversations for now, its time used up or the night: closed from a computer too.
    var resting: Bool { on && Wellbeing.shared.minorOn && Wellbeing.shared.locked }
    var online: Bool { on && status == .online }
    var computers: [Computer] { record?.computers ?? [] }
    /// Needs the engine running off screen: a computer can only reach the phone while the app runs.
    var keepsAppAlive: Bool { online }
    /// This phone in the account's list of computers, which leaves it out.
    var deviceId: String? { record?.deviceId ?? registering }

    // MARK: The engine

    /// The engine is up, or up again: it is told what it was told before.
    func attach(_ app: AppModel) {
        self.app = app
        sent = nil
        if front == nil {
            front = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cameToFront() }
            }
        }
        observe()
    }

    /// What the engine has to know: sent when it differs from what it was told last.
    private var settings: JSON {
        guard on, !resting, let record else { return .null }
        let team = app?.botTeam
        let bots = switch team?.status { case .notInstalled, .disabled: false; default: true }
        return [
            "server": .string(record.server.absoluteString), "deviceId": .string(record.deviceId), "deviceSecret": .string(record.secret),
            "privateKey": .string(record.privateKey), "publicKey": .string(record.publicKey), "name": .string(record.name),
            "version": .string(Self.version), "model": .string(RemoteIdentity.model), "locale": .string(Bundle.main.preferredLocalizations.first ?? "en"),
            "clients": .array(record.computers.map { computer in
                ["key": .string(computer.key), "label": .string(computer.label), "platform": computer.platform.map(JSON.string) ?? .null, "pairedAt": .string(computer.pairedAt)]
            }),
            "team": [
                "bots": .bool(bots), "workspaceId": team?.teamWorkspaceId.map(JSON.string) ?? .null,
                "sessionIds": .array((team?.teamSessionIds ?? []).sorted().map(JSON.string)),
            ],
        ]
    }

    private func observe() {
        // The guardian's word was for this time minor mode is on, not for the next.
        if !Wellbeing.shared.minorOn, record?.guardian == true { change { $0.guardian = false } }
        let next = withObservationTracking { settings } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        send(next)
    }

    private func send(_ next: JSON) {
        guard let app, next != sent else { return }
        // Never turned on in this engine: it has nothing to turn off.
        if next.isNull, sent == nil { settle(); return }
        sent = next
        let before = sending
        sending = Task {
            await before?.value
            while sent == next {
                if let value = try? await call("config", next, on: app) { take(value); return }
                // The engine is busy or restarting. Turned on, the loop below sends it again; turned
                // off, this goes on until the engine has heard.
                guard next.isNull else { if sent == next { sent = nil }; return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        if next.isNull { settle() } else { follow() }
    }

    /// Off: nothing runs, nothing is followed.
    private func settle() {
        following?.cancel()
        following = nil
        network?.cancel()
        network = nil
        (status, trouble, connected, pairing) = (.off, nil, [], nil)
        RemoteHostPairingSheet.dismiss()
    }

    private func follow() {
        guard following == nil else { return }
        if status == .off { status = .connecting }
        watchNetwork()
        following = Task { [weak self] in
            var revision: Int?
            while !Task.isCancelled {
                guard let self, let app = self.app else { return }
                // Off screen nothing else looks at the clock, and a computer can go on using the phone.
                Wellbeing.shared.recheckLocked()
                do {
                    await self.sending?.value
                    if self.sent == nil { self.send(self.settings) ; await self.sending?.value }
                    let value = try await self.call("state", after: revision, on: app)
                    guard !Task.isCancelled else { return }
                    // It has not been told yet: no use waiting for what changes there.
                    if value["status"].string == Status.off.rawValue, value["trouble"].string == nil { throw URLError(.cannotParseResponse) }
                    revision = value["revision"].int
                    self.take(value)
                } catch {
                    revision = nil
                    try? await Task.sleep(for: .seconds(4))
                    guard !Task.isCancelled else { return }
                    self.sent = nil
                }
            }
        }
    }

    @discardableResult
    private func call(_ route: String, _ body: JSON? = nil, after: Int? = nil, on app: AppModel) async throws -> JSON {
        var components = URLComponents(url: app.client.origin.appendingPathComponent("api/ios-phone-host/" + route), resolvingAgainstBaseURL: false)!
        if let after { components.queryItems = [URLQueryItem(name: "after", value: String(after))] }
        var request = app.client.request(components.url!)
        request.timeoutInterval = body == nil ? 60 : 15
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await app.client.session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSON.parse(data)
    }

    private func take(_ value: JSON) {
        guard on else { return }
        let next = Status(rawValue: value["status"].string ?? "") ?? .connecting
        let why = value["trouble"].string.flatMap(Trouble.init(rawValue:))
        if why == .signedOut { return wasTakenOff() }
        guard next != .off else { return }
        if status != next { status = next }
        if trouble != why { trouble = why }
        let keys = Set(value["connected"].array.compactMap(\.string))
        if connected != keys { connected = keys }
        let computers = value["clients"].array.compactMap { client -> Computer? in
            guard let key = client["key"].string, !revoking.contains(key) else { return nil }
            return Computer(key: key, label: client["label"].string ?? "", platform: client["platform"].string, pairedAt: client["pairedAt"].string ?? "")
        }
        // Before anything else hears of it: a computer the user let in must not be asked about again.
        if computers != record?.computers { change { $0.computers = computers } }
        let asked = value["pairing"]
        let pairing = asked["id"].string.flatMap { id in
            Pairing.Step(rawValue: asked["status"].string ?? "").map { Pairing(id: id, step: $0, label: asked["label"].string ?? "Agents Anywhere", code: asked["code"].string) }
        }
        if self.pairing != pairing { self.pairing = pairing }
        showPairing()
    }

    private func change(_ edit: (inout Record) -> Void) {
        guard var next = record else { return }
        edit(&next)
        guard next != record else { return }
        record = next
        RemoteVault.save(next, as: .host)
    }

    // MARK: The switch

    /// Puts the phone on the account the first time, and connects it. Why it did not work, if so.
    func turnOn(with remote: RemoteStore) async -> String? {
        guard !busy else { return nil }
        guard await GuardianPrompt.ask("未成年人模式下，让电脑控制这台设备要监护人输入密码。") else { return nil }
        let guardian = Wellbeing.shared.minorOn
        takenOff = false
        if record != nil {
            change { $0.on = true; $0.guardian = guardian }
            RemoteStats.record("host.on")
            return nil
        }
        guard let account = remote.account, let client = remote.client else { return String(localized: "尚未登录") }
        busy = true
        defer { busy = false; registering = nil }
        let pair = E2EKeyPair.generate(), id = UUID().uuidString.lowercased(), name = RemoteIdentity.label
        registering = id
        do {
            // The server takes macOS, Linux and Windows only. What the lists show is the name, so that
            // says which device it is.
            let value = try await client.post("/devices/register", [
                "device_id": .string(id), "name": .string(name), "platform": "macos", "mode_hint": "encrypted",
                "connector_version": .string(Self.version), "e2e_public_key_hint": .string(pair.publicKey),
            ])
            guard let secret = value["device_secret"].string else { throw RemoteError.unreadable }
            let made = Record(server: account.server, userId: account.userId, deviceId: value["device"]["id"].string ?? id, secret: secret,
                              privateKey: pair.privateKey, publicKey: pair.publicKey, name: name, on: true, guardian: guardian)
            RemoteVault.save(made, as: .host)
            record = made
            RemoteStats.record("host.on", ["first": true])
            return nil
        } catch {
            RemoteStats.ended("host.register", error)
            return RemoteError(error).message
        }
    }

    /// Disconnects it. It stays on the account, shown as offline there, and keeps its computers.
    func turnOff() {
        change { $0.on = false }
        RemoteStats.record("host.off")
    }

    /// Takes the phone off the account and forgets its keys and computers.
    func remove(with remote: RemoteStore) async -> String? {
        guard let record else { return nil }
        if let client = remote.client, let account = remote.account, account.server == record.server, account.userId == record.userId {
            do { _ = try await client.control("delete_device", ["device_id": .string(record.deviceId)]) } catch {
                let failure = RemoteError(error)
                if failure.kind != .notFound { return failure.message }
            }
        }
        forget()
        RemoteStats.record("host.removed")
        return nil
    }

    func rename(_ name: String, with remote: RemoteStore) async -> String? {
        guard let record else { return nil }
        do {
            guard let client = remote.client else { return String(localized: "尚未登录") }
            _ = try await client.control("rename_device", ["device_id": .string(record.deviceId), "name": .string(name)])
            change { $0.name = name }
            return nil
        } catch { return RemoteError(error).message }
    }

    /// Its name on the account, changed from a computer.
    func renamed(to name: String) {
        guard !name.isEmpty, record?.name != name else { return }
        change { $0.name = name }
    }

    /// The user leaves the account: the phone leaves it too, before the sign-in is given back.
    func leave(_ client: RemoteClient?) async {
        guard let record else { return }
        forget()
        _ = try? await client?.control("delete_device", ["device_id": .string(record.deviceId)])
    }

    /// Another account than the one it was put on.
    func keepOnly(server: URL, userId: String) {
        guard let record, record.server != server || record.userId != userId else { return }
        forget()
    }

    private func wasTakenOff() {
        guard record != nil else { return }
        forget()
        takenOff = true
    }

    private func forget() {
        RemoteVault.remove(.host)
        record = nil
    }

    func revoke(_ computer: Computer) {
        revoking.insert(computer.key)
        change { $0.computers.removeAll { $0.key == computer.key } }
        RemoteStats.record("host.revoke")
        Task {
            // The engine may be busy or restarting: said until it has heard, or there is nothing left to tell it about.
            while on, let app {
                if (try? await call("revoke", ["key": .string(computer.key)], on: app)) != nil { break }
                try? await Task.sleep(for: .seconds(2))
            }
            revoking.remove(computer.key)
        }
    }

    // MARK: Letting a computer in

    /// The user's word on the pairing they are shown. False when it did not go through.
    func answer(_ pairing: Pairing, _ decision: String) async -> Bool {
        guard let app else { return false }
        var body: [String: JSON] = ["id": .string(pairing.id), "decision": .string(decision)]
        if let code = pairing.code { body["code"] = .string(code) }
        let value = try? await call("pair", .object(body), on: app)
        let done = value?["ok"].bool == true
        if done, decision != "allow" { RemoteStats.record("host.pair", ["answer": .string(decision)]) }
        return done
    }

    private func showPairing() {
        guard let pairing else {
            announced = nil
            RemoteHostPairingSheet.dismiss()
            return
        }
        if UIApplication.shared.applicationState == .active {
            RemoteHostPairingSheet.present()
        } else if announced != pairing.id, let app {
            BotNotifier.announce(String(localized: "「\(pairing.label)」想连接这台设备"), detail: String(localized: "打开 Fish Pocket 确认"), app: app) {}
        }
        announced = pairing.id
    }

    private func cameToFront() {
        nudge()
        // After the app is active: a sheet presented before that is refused.
        Task { try? await Task.sleep(for: .milliseconds(400)); if pairing != nil { showPairing() } }
    }

    // MARK: Trying again

    /// The network came back, or the app did: no need to sit out the pause. One that stopped for
    /// another version gets a single try.
    private func nudge() {
        guard on, status == .waiting || status == .stopped, let app else { return }
        Task { _ = try? await call("nudge", [:], on: app) }
    }

    private func watchNetwork() {
        guard network == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.nudge() }
        }
        monitor.start(queue: .global(qos: .utility))
        network = monitor
    }
}
