import Foundation
import MeshCall

/// How a computer is reached.
enum RemoteRoute: Hashable {
    /// Through the account's server.
    case account
    /// At its own address (`RemoteDirectComputer`).
    case direct(RemoteDirectComputer)
    /// By way of another computer this phone reaches, which passes the calls on. One step only:
    /// a computer reached so passes nothing on itself.
    case through(host: String)
}

/// The computer services this app talks to.
enum RemoteService {
    static let sessions = "aap.v1.Sessions"
    static let agents = "aap.v1.Agents"
    static let setup = "aa.v3.Agents"
    static let device = "aa.v3.Device"
    static let terminals = "aa.v3.Terminals"
}

/// What both screens show while a phone is being paired with an encrypted computer.
struct RemotePairingOffer: Hashable {
    let deviceId: String
    let pairingId: String
    /// `XXXX-XXXX`
    let code: String
    let publicKey: String
    /// The computer as it was found at its own address; nil when it is on the account.
    var computer: RemoteDirectComputer?
}

/// The connections to the computers, one tunnel each, opened when something is asked of one.
/// A call says whether it may be made twice; one that may not is only made again when it
/// certainly never arrived. An encrypted computer is only ever reached with the key it was paired
/// with: a server that says it is an ordinary one, or hands out an open tunnel, is not believed.
actor RemoteLinks {
    private struct Link {
        let id = UUID()
        let mesh: Mesh
        let until: Date?
        /// The address a direct computer answered at.
        var address: RemoteEndpoint?
    }

    /// What the store is told: it keeps the books and redraws.
    struct Events: Sendable {
        /// The computer no longer knows this phone.
        var unpaired: @Sendable (String) -> Void = { _ in }
        /// A direct computer answered, where, and what other addresses it has.
        var reached: @Sendable (String, RemoteEndpoint, [RemoteEndpoint]) -> Void = { _, _, _ in }
    }

    private let identity: RemoteIdentity
    private let events: Events
    private var client: RemoteClient?
    private var userName: String?
    private var routes: [String: RemoteRoute] = [:]
    /// Computers the account says are encrypted.
    private var encrypted: Set<String> = []
    /// The keys of the paired computers.
    private var keys: [String: String]
    private var links: [String: Link] = [:]
    private var opening: [String: (id: UUID, task: Task<Link, Error>)] = [:]
    /// How far a direct computer's clock is from this phone's, in milliseconds.
    private var skew: [String: Int64] = [:]
    private let direct = RemoteDirectHTTP()

    init(identity: RemoteIdentity, keys: [String: String], events: Events) {
        self.identity = identity
        self.keys = keys
        self.events = events
    }

    // MARK: What is known of the computers

    func use(_ client: RemoteClient?, userName: String?) async {
        self.client = client
        self.userName = userName
        for (id, _) in links where routes[id, default: .account] == .account { await drop(id) }
    }

    func learn(routes next: [String: RemoteRoute], encrypted: Set<String>) async {
        let changed = links.keys.filter { id in
            switch (routes[id], next[id]) {
            case (.direct?, .direct?): false
            case (let old, let new): old != new
            }
        }
        routes = next
        self.encrypted = encrypted
        for id in changed { await drop(id) }
    }

    func setKey(_ key: String?, for id: String) async {
        guard keys[id] != key else { return }
        keys[id] = key
        await drop(id)
    }

    // MARK: Calls

    /// `again`: the call may be repeated, having the same effect made once or twice.
    func call(_ device: String, _ service: String, _ method: String, _ request: JSON = [:], again: Bool = true, timeout: Duration = .seconds(30)) async throws -> JSON {
        if case .through(let host)? = routes[device] {
            let seconds = Double(timeout.components.seconds)
            let value = try await call(host, RemoteService.device, "lan_relay_unary", [
                "peer_device_id": .string(device), "service": .string(service), "method": .string(method), "payload": request, "timeout_ms": .number(seconds * 1000),
            ], again: again, timeout: timeout + .seconds(3))
            return value["payload"]
        }
        let payload = JSONValue(request)
        let options = CallOptions(timeout: timeout, idempotent: again, instance: device)
        return JSON(try await attempt(device, again: again) { try await $0.unary(service, method, payload, as: JSONValue.self, options: options) }.value)
    }

    /// The items of a streaming call. It ends with an error when the way there does: the caller
    /// waits a moment and asks again.
    func stream(_ device: String, _ service: String, _ method: String, _ request: JSON = [:]) async throws -> AsyncThrowingStream<JSON, Error> {
        if case .through(let host)? = routes[device] {
            let items = try await stream(host, RemoteService.device, "lan_relay_stream", [
                "peer_device_id": .string(device), "service": .string(service), "method": .string(method), "payload": request,
            ])
            return Self.mapped(items) { $0["payload"] }
        }
        let payload = JSONValue(request)
        let (items, link) = try await attempt(device, again: true) {
            try await $0.serverStream(service, method, payload, of: JSONValue.self, options: CallOptions(idempotent: true, instance: device))
        }
        return read(items, of: device, link: link)
    }

    /// A terminal's two directions.
    func terminal(_ device: String, _ request: JSON) async throws -> (send: @Sendable (JSON) async throws -> Void, frames: AsyncThrowingStream<JSON, Error>) {
        var target = device, service = RemoteService.terminals, method = "attach", request = request
        if case .through(let host)? = routes[device] {
            var fields = request.object
            fields["peer_device_id"] = .string(device)
            (target, service, method, request) = (host, RemoteService.device, "lan_relay_terminal_attach", .object(fields))
        }
        let payload = JSONValue(request)
        let (call, link) = try await attempt(target, again: true) { [target, service, method] mesh -> DuplexCall<JSONValue, JSONValue> in
            try await mesh.duplex(service, method, payload, options: DuplexCallOptions(instance: target))
        }
        return ({ try await call.send(JSONValue($0)) }, read(call, of: target, link: link))
    }

    private func attempt<Value: Sendable>(_ device: String, again: Bool, _ work: @Sendable (Mesh) async throws -> Value) async throws -> (value: Value, link: UUID) {
        let first = try await link(device)
        do { return (try await work(first.mesh), first.id) } catch {
            guard let error = error as? MeshCallError else { throw RemoteError(error) }
            if try await settle(error, device: device, link: first.id), again || Self.neverArrived(error) {
                let second = try await link(device)
                do { return (try await work(second.mesh), second.id) } catch {
                    if let error = error as? MeshCallError { _ = try await settle(error, device: device, link: second.id) }
                    throw RemoteError(error)
                }
            }
            throw RemoteError(error)
        }
    }

    /// After a failed call: whether the tunnel itself went (it is let go then). Throws when the
    /// computer has forgotten this phone.
    private func settle(_ error: MeshCallError, device: String, link id: UUID) async throws -> Bool {
        if refused(error, device: device) {
            await forget(device)
            throw RemoteError(error.reason == nil ? MeshCallError(.unauthenticated, "", details: ["reason": "client_not_paired"]) : error)
        }
        guard error.code == .unavailable || (error.code == .unauthenticated && error.source == "router") else { return false }
        if links[device]?.id == id { await drop(device) }
        return true
    }

    /// The computer said it does not know this phone, or would not shake hands with its key.
    private func refused(_ error: MeshCallError, device: String) -> Bool {
        guard keys[device] != nil else { return false }
        if error.reason == "client_revoked" || error.reason == "client_not_paired" { return true }
        return error.source == "server" && error.reason == "e2e_handshake_failed"
    }

    private func forget(_ device: String) async {
        keys[device] = nil
        await drop(device)
        events.unpaired(device)
    }

    /// Failures from before the computer could have heard of the call.
    private static func neverArrived(_ error: MeshCallError) -> Bool {
        if error.code == .unauthenticated { return true }
        let text = error.message.lowercased()
        return error.code == .unavailable && ["could not connect", "client is closed", "not connected"].contains { text.contains($0) }
    }

    private nonisolated func read(_ items: ServerStream<JSONValue>, of device: String, link: UUID) -> AsyncThrowingStream<JSON, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await item in items { continuation.yield(JSON(item)) }
                    continuation.finish()
                } catch {
                    if let error = error as? MeshCallError {
                        do { _ = try await self.settle(error, device: device, link: link) } catch { continuation.finish(throwing: error); return }
                    }
                    continuation.finish(throwing: RemoteError(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func mapped(_ items: AsyncThrowingStream<JSON, Error>, _ pick: @escaping @Sendable (JSON) -> JSON) -> AsyncThrowingStream<JSON, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await item in items { continuation.yield(pick(item)) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Tunnels

    private func link(_ device: String) async throws -> Link {
        if let link = links[device], link.until.map({ $0 > .now }) ?? true { return link }
        if let opening = opening[device] { return try await opening.task.value }
        await drop(device)
        let id = UUID()
        let task = Task { try await self.open(device) }
        opening[device] = (id, task)
        defer { if opening[device]?.id == id { opening[device] = nil } }
        do {
            let link = try await task.value
            // Let go of while it was being opened: what it was opened for has changed.
            guard opening[device]?.id == id else { await link.mesh.close(); throw RemoteError(kind: .server, message: String(localized: "与电脑的连接中断")) }
            links[device] = link
            return link
        } catch let error as MeshCallError {
            if refused(error, device: device) {
                await forget(device)
                throw RemoteError(kind: .unpaired, code: "client_not_paired", message: String(localized: "这台电脑不认得这部手机，需要重新配对"))
            }
            throw RemoteError(error)
        } catch { throw RemoteError(error) }
    }

    private func options() -> MeshOptions {
        var metadata = ["aa-client-platform": "ios"]
        if let name = userName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { metadata["aa-client-user-name"] = String(name.prefix(64)) }
        return MeshOptions(callOptions: CallOptions(metadata: metadata))
    }

    private func open(_ device: String) async throws -> Link {
        if case .direct(let computer)? = routes[device] { return try await open(computer) }
        guard let client else { throw RemoteError(kind: .unauthorized, message: String(localized: "尚未登录")) }
        let key = keys[device]
        if key == nil, encrypted.contains(device) {
            throw RemoteError(kind: .unpaired, code: "client_not_paired", message: String(localized: "这台电脑开了端到端加密，要先和这部手机配对"))
        }
        if key != nil, !encrypted.contains(device) {
            throw RemoteError(kind: .rejected, code: "encryption_off", message: String(localized: "这台电脑关掉了端到端加密。在远程控制里确认后再连接"))
        }
        let value = try await client.control("open_tunnel", [
            "device_id": .string(device), "client_id": .string(identity.clientId), "e2e_key": key.map(JSON.string) ?? .null,
        ])
        guard let credential = value["credential"].string, let router = value["router_url"].string else { throw RemoteError.unreadable }
        if key != nil, !credential.hasPrefix("mtun_e2e.") {
            throw RemoteError(kind: .rejected, code: "encryption_off", message: String(localized: "服务器给出的连接没有加密，已停止连接"))
        }
        return try await connect(device, router: RemoteClient.socket(router), credential: credential, tunnel: value["tunnel_id"].string, key: key,
                                 until: RemoteTime.date(value["expires_at"]))
    }

    private func connect(_ device: String, router: String, credential: String, tunnel: String?, key: String?, until: Date?, at address: RemoteEndpoint? = nil) async throws -> Link {
        let grant = TunnelGrant(routerURL: router, credential: credential, instanceID: device, tunnelID: tunnel, e2eKey: key)
        let mesh = try Mesh(tunnel: grant, identity: key == nil ? nil : E2EIdentity(privateKey: identity.privateKey, instanceID: device), options: options())
        do { try await mesh.connect() } catch { await mesh.close(); throw error }
        return Link(mesh: mesh, until: until?.addingTimeInterval(-60), address: address)
    }

    /// Lets a tunnel go, and one being opened with it.
    func drop(_ device: String) async {
        opening[device] = nil
        guard let link = links.removeValue(forKey: device) else { return }
        await link.mesh.close()
    }

    /// The app is back in front: tunnels the system cut while it was away go at once, and the next
    /// call opens new ones.
    func check() async {
        await client?.check()
        await withTaskGroup(of: (String, UUID)?.self) { group in
            for (device, link) in links {
                group.addTask { await link.mesh.checkConnection(timeout: .seconds(3)) ? nil : (device, link.id) }
            }
            for await dead in group {
                if let (device, id) = dead, links[device]?.id == id { await drop(device) }
            }
        }
    }

    func closeAll() async {
        for device in Set(links.keys).union(opening.keys) { await drop(device) }
    }

    /// Where a direct computer is connected right now.
    func address(of device: String) -> RemoteEndpoint? { links[device]?.address }

    // MARK: Direct connections

    private func open(_ computer: RemoteDirectComputer) async throws -> Link {
        let key = keys[computer.id] ?? computer.publicKey
        let found = try await direct.find(computer.endpoints, first: computer.lastGood, deviceId: computer.id, publicKey: key)
        var offset = skew[computer.id] ?? 0
        for attempt in 0..<2 {
            let timestamp = Int64(Date().timeIntervalSince1970 * 1000) + offset
            let nonce = Base64URL.encode(Base64URL.random(18))
            let proof = try RemoteDirectProof.make(privateKey: identity.privateKey, hostKey: key, deviceId: computer.id, clientKey: identity.publicKey,
                                                   timestamp: timestamp, nonce: nonce)
            let (status, value) = try await direct.post(found.endpoint, "/lan/tunnel/open", [
                "client_pub": .string(identity.publicKey), "timestamp_ms": .number(Double(timestamp)), "nonce": .string(nonce), "proof": .string(proof),
            ])
            if status == 401, value["error"].string == "timestamp_skew", attempt == 0, let theirs = value["server_time_ms"].double {
                // The two clocks differ: by the computer's own from here on.
                offset = Int64(theirs) - Int64(Date().timeIntervalSince1970 * 1000)
                skew[computer.id] = offset
                continue
            }
            if value["error"].string == "client_not_paired" {
                await forget(computer.id)
                throw RemoteError(kind: .unpaired, code: "client_not_paired", message: String(localized: "这台电脑不认得这部手机，需要重新配对"))
            }
            guard status == 200, let credential = value["credential"].string, credential.hasPrefix("mtun_e2e."),
                  value["device_id"].string == computer.id, value["e2e_public_key"].string == key else {
                throw RemoteDirectHTTP.failure(status, value)
            }
            let link = try await connect(computer.id, router: "ws://\(found.endpoint.label)" + (value["ws_path"].string ?? "/mesh"), credential: credential,
                                         tunnel: value["tunnel_id"].string, key: key, until: RemoteTime.date(value["expires_at"]), at: found.endpoint)
            events.reached(computer.id, found.endpoint, value["endpoints"].array.compactMap(RemoteEndpoint.init))
            return link
        }
        throw RemoteError(kind: .server, message: String(localized: "与电脑的连接中断"))
    }

    // MARK: Pairing

    /// Asks a computer of the account to pair, and waits for someone there to allow it.
    func requestPairing(with device: String, label: String) async throws -> RemotePairingOffer {
        guard let client else { throw RemoteError(kind: .unauthorized, message: String(localized: "尚未登录")) }
        return try await requestPairing(device: device, label: label) { step, pairing, fields in
            var request = fields
            request["device_id"] = .string(device)
            request["pairing_id"] = .string(pairing)
            return try await client.control("pairing_" + step, .object(request))
        }
    }

    /// The same with a computer found at its own address.
    func requestPairing(with computer: RemoteDirectComputer, at endpoint: RemoteEndpoint, label: String) async throws -> RemotePairingOffer {
        var offer = try await requestPairing(device: computer.id, label: label, clientKey: "client_pub") { [direct] step, pairing, fields in
            var request = fields
            request["pairing_id"] = .string(pairing)
            let (status, value) = try await direct.post(endpoint, "/lan/pair/" + step, .object(request))
            guard status == 200 else { throw RemoteDirectHTTP.failure(status, value) }
            return value
        }
        // The key its greeting named is the one the code was worked out with.
        guard offer.publicKey == computer.publicKey else { throw Self.pairingFailure("invalidated") }
        offer.computer = computer
        return offer
    }

    private func requestPairing(device: String, label: String, clientKey field: String = "c_pub",
                                _ ask: @Sendable (_ step: String, _ pairing: String, _ fields: [String: JSON]) async throws -> JSON) async throws -> RemotePairingOffer {
        let pairing = RemotePairingCode.newId(), nonce = Base64URL.random(32)
        guard let mine = Base64URL.key(identity.publicKey) else { throw RemoteError.unreadable }
        let commit = RemotePairingCode.commit(deviceId: device, pairingId: pairing, clientKey: mine, clientNonce: nonce)
        var answer = try await ask("start", pairing, [field: .string(identity.publicKey), "client_label": .string(String(label.prefix(80))), "commit": .string(commit), "platform": "ios"])
        while answer["status"].string == "awaiting_allow" {
            try await Task.sleep(for: .milliseconds(800))
            answer = try await ask("status", pairing, [:])
        }
        if answer["status"].string == "pending_reveal", answer["d_pub"].string == nil { answer = try await ask("status", pairing, [:]) }
        guard answer["status"].string == "pending_reveal", let key = answer["d_pub"].string, let theirs = Base64URL.key(key),
              let deviceNonce = answer["nonce_d"].string.flatMap(Base64URL.key) else { throw Self.pairingFailure(answer["status"].string) }
        let revealed = try await ask("reveal", pairing, ["nonce_c": .string(Base64URL.encode(nonce))])
        guard ["awaiting_approval", "approved"].contains(revealed["status"].string) else { throw Self.pairingFailure(revealed["status"].string) }
        let code = RemotePairingCode.code(deviceId: device, pairingId: pairing, clientKey: mine, deviceKey: theirs, clientNonce: nonce, deviceNonce: deviceNonce)
        return RemotePairingOffer(deviceId: device, pairingId: pairing, code: code, publicKey: key)
    }

    /// Waits for the computer to take the code, then opens the encrypted tunnel with the key the
    /// code vouched for. That the server calls the pairing approved proves nothing; that the
    /// handshake works does.
    func finishPairing(_ offer: RemotePairingOffer) async throws {
        var status: String? = "awaiting_approval"
        while status == "awaiting_approval" {
            try await Task.sleep(for: .milliseconds(800))
            if let endpoint = offer.computer?.lastGood {
                let (code, value) = try await direct.post(endpoint, "/lan/pair/status", ["pairing_id": .string(offer.pairingId)])
                guard code == 200 else { throw RemoteDirectHTTP.failure(code, value) }
                status = value["status"].string
            } else {
                guard let client else { throw RemoteError(kind: .unauthorized, message: String(localized: "尚未登录")) }
                status = try await client.control("pairing_status", ["device_id": .string(offer.deviceId), "pairing_id": .string(offer.pairingId)])["status"].string
            }
        }
        guard status == "approved" else { throw Self.pairingFailure(status) }
        try await verify(offer.deviceId, key: offer.publicKey, computer: offer.computer)
    }

    /// Pairs at once with the one-time token of a scanned code.
    func pair(scanned code: RemoteDirectCode, token: String, label: String) async throws -> RemoteDirectComputer {
        let found = try await direct.find(code.endpoints, deviceId: code.deviceId, publicKey: code.publicKey)
        let (status, value) = try await direct.post(found.endpoint, "/lan/pair/start", [
            "pairing_id": .string(RemotePairingCode.newId()), "client_pub": .string(identity.publicKey), "client_label": .string(String(label.prefix(80))),
            "platform": "ios", "pair_token": .string(token),
        ])
        guard status == 200, value["status"].string == "approved" else { throw RemoteDirectHTTP.failure(status, value) }
        let computer = found.computer(named: code.name, knownAt: code.endpoints)
        try await verify(computer.id, key: code.publicKey, computer: computer)
        return computer
    }

    /// The computer of a scanned code, if it lets this phone in already: its key is in the code, so
    /// that the handshake works is proof enough. (A key only heard from an address proves nothing.)
    func known(_ code: RemoteDirectCode) async -> RemoteDirectComputer? {
        guard let found = try? await direct.find(code.endpoints, deviceId: code.deviceId, publicKey: code.publicKey) else { return nil }
        let computer = found.computer(named: code.name, knownAt: code.endpoints)
        do { try await verify(computer.id, key: code.publicKey, computer: computer) } catch { return nil }
        return computer
    }

    /// The computer that answers at one of these addresses.
    func find(_ endpoints: [RemoteEndpoint], code: RemoteDirectCode? = nil) async throws -> (computer: RemoteDirectComputer, endpoint: RemoteEndpoint) {
        let found = try await direct.find(endpoints, deviceId: code?.deviceId, publicKey: code?.publicKey)
        return (found.computer(named: code?.name, knownAt: endpoints), found.endpoint)
    }

    private func verify(_ device: String, key: String, computer: RemoteDirectComputer?) async throws {
        let before = (key: keys[device], route: routes[device], encrypted: encrypted.contains(device))
        await drop(device)
        keys[device] = key
        encrypted.insert(device)
        if let computer { routes[device] = .direct(computer) }
        do { _ = try await call(device, RemoteService.device, "info", timeout: .seconds(20)) } catch {
            keys[device] = before.key
            routes[device] = before.route
            if !before.encrypted { encrypted.remove(device) }
            await drop(device)
            throw error
        }
    }

    private static func pairingFailure(_ status: String?) -> RemoteError {
        let message = switch status {
        case "rejected": String(localized: "电脑上拒绝了这次配对")
        case "expired": String(localized: "配对已超时，请重新开始")
        default: String(localized: "配对没有通过校验，请重新开始")
        }
        return RemoteError(kind: .rejected, code: status, message: message)
    }
}

/// The few requests a computer answers at its own address before there is a tunnel.
struct RemoteDirectHTTP: Sendable {
    struct Found: Sendable {
        let endpoint: RemoteEndpoint
        let hello: JSON

        func computer(named name: String?, knownAt endpoints: [RemoteEndpoint]) -> RemoteDirectComputer {
            RemoteDirectComputer(
                id: hello["device_id"].string ?? "", name: hello["device_name"].string ?? name ?? endpoint.host, platform: hello["platform"].string,
                publicKey: hello["e2e_public_key"].string ?? "",
                endpoints: RemoteEndpoint.unique([endpoint] + endpoints + hello["endpoints"].array.compactMap(RemoteEndpoint.init)),
                lastGood: endpoint, accountDeviceId: hello["cloud_device_id"].string)
        }
    }

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        // A proxy set for the internet does not lead to a computer next door.
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    func post(_ endpoint: RemoteEndpoint, _ path: String, _ body: JSON) async throws -> (status: Int, value: JSON) {
        try await send(endpoint, path, body: body, timeout: 8)
    }

    private func send(_ endpoint: RemoteEndpoint, _ path: String, body: JSON?, timeout: TimeInterval) async throws -> (status: Int, value: JSON) {
        guard let url = endpoint.http?.appending(path: path) else { throw RemoteError(kind: .invalid, message: String(localized: "电脑地址无效")) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(JSONValue(body))
        }
        do {
            let (data, response) = try await session.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, (try? JSON.parse(data)) ?? .null)
        } catch {
            if RemoteError(error).kind == .cancelled { throw error }
            throw Self.unreachable
        }
    }

    /// The first address that answers as the right computer. The one that worked last gets a head
    /// start; a quarter of a second later the rest are tried beside it. An address that now belongs
    /// to another computer does not count.
    func find(_ endpoints: [RemoteEndpoint], first: RemoteEndpoint? = nil, deviceId: String? = nil, publicKey: String? = nil) async throws -> Found {
        let ordered = Array(RemoteEndpoint.unique((first.map { [$0] } ?? []) + endpoints).prefix(8))
        guard !ordered.isEmpty else { throw RemoteError(kind: .invalid, message: String(localized: "电脑地址无效")) }
        return try await withThrowingTaskGroup(of: Found?.self) { group in
            for (index, endpoint) in ordered.enumerated() {
                group.addTask {
                    if index > 0 { try await Task.sleep(for: .milliseconds(250)) }
                    guard let (status, hello) = try? await send(endpoint, "/lan/hello", body: nil, timeout: 4), status == 200,
                          hello["protocol_version"].int == 1, let id = hello["device_id"].string, let key = hello["e2e_public_key"].string,
                          deviceId == nil || deviceId == id, publicKey == nil || publicKey == key else { return nil }
                    return Found(endpoint: endpoint, hello: hello)
                }
            }
            while let found = try await group.next() {
                if let found { group.cancelAll(); return found }
            }
            throw Self.unreachable
        }
    }

    static var unreachable: RemoteError {
        RemoteError(kind: .offline, code: "unreachable", message: String(localized: "连不上这台电脑。请确认它开着，手机和它在同一个网络或同一个 Tailscale 里，并且电脑上允许了局域网连接"))
    }

    static func failure(_ status: Int, _ value: JSON) -> RemoteError {
        switch value["error"].string {
        case "invalid_pair_token": RemoteError(kind: .rejected, code: "invalid_pair_token", message: String(localized: "二维码已过期或已经用过，请在电脑上刷新后重新扫描"))
        case "pairing_rejected": RemoteError(kind: .rejected, message: String(localized: "电脑上拒绝了这次配对"))
        case "pairing_expired": RemoteError(kind: .rejected, message: String(localized: "配对已超时，请重新开始"))
        case let code: RemoteError(kind: status >= 500 ? .server : .rejected, status: status, code: code,
                                   message: value["message"].string ?? String(localized: "电脑没有接受这次连接（\(status)）"))
        }
    }
}
