import Foundation
import MeshCall
import Security
import UIKit

/// What an Agents Anywhere server, or a computer behind it, answered instead of a result.
struct RemoteError: LocalizedError, Hashable {
    enum Kind {
        case offline, unauthorized, notFound, rejected, server, invalid, cancelled
        /// An encrypted computer that does not know this phone (yet, or any more).
        case unpaired
    }

    let kind: Kind
    var status: Int?
    var code: String?
    let message: String

    var errorDescription: String? { message }

    /// The request certainly changed nothing; anything else may have gone through.
    var definite: Bool { [.offline, .unauthorized, .notFound, .rejected, .unpaired].contains(kind) }
    /// Worth another try by itself, after a pause.
    var transient: Bool { kind == .offline || kind == .server }

    init(kind: Kind, status: Int? = nil, code: String? = nil, message: String) {
        self.kind = kind
        self.status = status
        self.code = code
        self.message = message
    }

    init(_ error: Error) {
        if let error = error as? RemoteError { self = error; return }
        if error is CancellationError { self.init(kind: .cancelled, message: String(localized: "已取消")); return }
        if let error = error as? MeshCallError { self.init(call: error); return }
        if let error = error as? URLError {
            switch error.code {
            case .cancelled: self.init(kind: .cancelled, message: String(localized: "已取消"))
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                self.init(kind: .offline, message: String(localized: "网络已断开"))
            default: self.init(kind: .server, message: String(localized: "与服务器的连接中断"))
            }
            return
        }
        // A WebSocket that drops reports it as a POSIX or CFNetwork error ("Socket is not
        // connected"), not a URLError. Whatever the transport says, it is worth another try.
        self.init(kind: .server, message: String(localized: "与服务器的连接中断"))
    }

    /// The error of a call over a tunnel. What the agent itself objects to comes with its own words;
    /// what the way there failed at is said in ours.
    private init(call error: MeshCallError) {
        let reason = error.reason ?? error.details["aap_code"]?.stringValue
        func make(_ kind: Kind, _ message: String) -> RemoteError { RemoteError(kind: kind, code: reason ?? error.code.rawValue, message: message) }
        if error.reason == "client_revoked" || error.reason == "client_not_paired" {
            self = make(.unpaired, String(localized: "这台电脑不认得这部手机，需要重新配对"))
            return
        }
        if error.code.rawValue == "device_offline" || error.reason == "device_offline" {
            self = make(.offline, String(localized: "电脑离线，打开电脑上的 Agents Anywhere 后再试"))
            return
        }
        // Deleted over there, or kept by an agent that was since taken off. The call's own code says
        // `invalid_argument`: what the agents' hub answered is in the details.
        if reason == "not_found" || error.code.rawValue == "not_found", error.message.hasPrefix("Session not found") {
            self = make(.notFound, String(localized: "这个会话已经不在电脑上了"))
            return
        }
        switch error.code {
        case .cancelled: self = make(.cancelled, String(localized: "已取消"))
        case .deadlineExceeded: self = make(.server, String(localized: "电脑没有在规定时间内回应"))
        case .unauthenticated where error.source == "router": self = make(.server, String(localized: "与电脑的连接中断"))
        case .unavailable: self = make(.server, String(localized: "与电脑的连接中断"))
        case .methodNotFound: self = make(.rejected, String(localized: "电脑上的 Agents Anywhere 版本较旧，不支持这个操作，请先更新它"))
        case .permissionDenied: self = make(.rejected, error.message)
        // Something broke over there, as opposed to a no: it may have gone through, and may work next time.
        case .internal: self = make(.server, String(localized: "电脑上的 Agents Anywhere 出错了"))
        case .protocolError: self = make(.invalid, String(localized: "电脑返回了无法识别的内容"))
        case .resourceExhausted where error.details["aap_code"]?.stringValue == "payload_too_large":
            self = make(.rejected, String(localized: "内容太大，电脑没有接受"))
        default: self = make(.rejected, error.message.isEmpty ? String(localized: "智能体没有接受这次操作") : error.message)
        }
    }

    /// `{code, detail}`, as its server writes it, or `{detail: {code, message}}`.
    static func server(status: Int, body: Data) -> RemoteError {
        let value = (try? JSONDecoder().decode(JSON.self, from: body)) ?? .null
        let detail = value["detail"].isNull ? value : value["detail"]
        let code = value["code"].string ?? detail["code"].string ?? detail["error"].string
        // Not its own words: a gateway in between, or an address that moved. That says nothing about
        // the sign-in or about what was asked for, and it may be itself again in a moment.
        if code == nil, [401, 403, 404].contains(status) { return RemoteError(kind: .server, status: status, message: unreadable.message) }
        let message = detail.string ?? detail["message"].string ?? detail.array.first?["msg"].string
            ?? HTTPURLResponse.localizedString(forStatusCode: status)
        let kind: Kind = switch status {
        case 401, 403: .unauthorized
        case 404, 410: .notFound
        case 408, 425, 429, 500...599: .server
        default: .rejected
        }
        return RemoteError(kind: kind, status: status, code: code, message: message)
    }

    static var unreadable: RemoteError { RemoteError(kind: .invalid, message: String(localized: "服务器返回了无法识别的内容")) }
    static var signedOut: RemoteError { RemoteError(kind: .unauthorized, status: 401, message: String(localized: "登录已失效，请重新登录")) }
}

// MARK: What stays on the phone

/// The sign-in an Agents Anywhere account leaves on this phone.
struct RemoteCredentials: Codable, Equatable {
    /// Where the server's API is: `https://v3.agents-anywhere.com/api/control`.
    var server: URL
    /// Good once: every renewal hands out the next one.
    var refreshToken: String
    var userId: String
    var name: String
    var email: String?
}

/// Remote control's secrets in the keychain: this device only, readable once it has been unlocked.
enum RemoteVault {
    private static let service = "com.wsw.dsh-ios.remote-control"

    enum Item: String {
        /// The account of Agents Anywhere v2, which v3 servers do not know.
        case retired = "credentials"
        case account = "v3-account"
        /// This phone as computers know it.
        case identity = "v3-identity"
        /// The keys of the encrypted computers paired with this phone.
        case pairings = "v3-pairings"
        /// The computers reached directly, without an account.
        case direct = "v3-direct"
        /// This phone as a device of the account, for computers to reach (`RemoteHost`).
        case host = "v3-host"
    }

    private static func query(_ item: Item) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: item.rawValue]
    }

    static func load<Value: Decodable>(_ item: Item, as type: Value.Type = Value.self) -> Value? {
        var query = query(item)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    static func save<Value: Encodable>(_ value: Value?, as item: Item) {
        guard let value, let data = try? JSONEncoder().encode(value) else {
            SecItemDelete(query(item) as CFDictionary)
            return
        }
        let update: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        // Replaced in place: a new refresh token must not be lost between a delete and an add.
        if SecItemUpdate(query(item) as CFDictionary, update as CFDictionary) == errSecItemNotFound {
            SecItemAdd(query(item).merging(update) { $1 } as CFDictionary, nil)
        }
    }

    static func has(_ item: Item) -> Bool { SecItemCopyMatching(query(item) as CFDictionary, nil) == errSecSuccess }
    static func remove(_ item: Item) { SecItemDelete(query(item) as CFDictionary) }
}

/// This phone, as the computers and servers it talks to tell it apart. The private key never
/// leaves it; an encrypted computer lets in the phones whose public key it was paired with.
struct RemoteIdentity: Codable, Hashable {
    let clientId: String
    let privateKey: String
    let publicKey: String

    static let mine: RemoteIdentity = {
        if let saved = RemoteVault.load(.identity, as: RemoteIdentity.self) { return saved }
        let pair = E2EKeyPair.generate()
        let made = RemoteIdentity(clientId: "ios_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                                  privateKey: pair.privateKey, publicKey: pair.publicKey)
        RemoteVault.save(made, as: .identity)
        return made
    }()

    /// What a computer calls this device: 「Fish Pocket · iPhone Duo」.
    @MainActor static var label: String { "Fish Pocket · " + model }
    /// What this is, to a person: the protocol's own kinds are all computers.
    @MainActor static var model: String { ProcessInfo.processInfo.isiOSAppOnMac ? "Mac" : ThisDevice.name }
}

// MARK: The account's server

/// What a server says about signing in to it.
struct RemoteServerConfig: Hashable {
    /// The API's address, which a server behind one domain keeps under `/api/control`.
    var server: URL
    /// Accounts live with a sign-in service: the browser does the signing in.
    var browser: Bool
}

/// A sign-in approved in the browser: the page to open and the secret to ask for its result with.
struct RemoteBrowserLogin: Hashable {
    var server: URL
    var page: URL
    var userCode: String
    var deviceCode: String
    var interval: Double
}

/// Requests to one Agents Anywhere v3 server: its HTTP API for the account, and its control
/// service (the account's computers, tunnels to them, pairing) over one connection to its router.
/// The server keeps no conversations: what the computers hold is read from them (`RemoteLink`).
actor RemoteClient {
    let server: URL
    private var credentials: RemoteCredentials?
    private var access: (token: String, until: Date)?
    private var renewal: Task<String, Error>?
    private var control: (mesh: Mesh, until: Date)?
    private var opening: Task<Mesh, Error>?
    private var closed = false
    private let session: URLSession
    /// The credentials changed (renewed), or are gone (nil: the server refused them for good).
    private let changed: @Sendable (RemoteCredentials?) -> Void

    static let controlService = "aa.v3.Control"

    init(server: URL, credentials: RemoteCredentials? = nil, changed: @escaping @Sendable (RemoteCredentials?) -> Void = { _ in }) {
        self.server = server
        self.credentials = credentials
        self.changed = changed
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        session = URLSession(configuration: configuration)
    }

    /// `host[:port][/path]`, with `https://` when no scheme was typed; nil when it is not an address.
    static func serverURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var parts = URLComponents(string: trimmed.contains("://") ? trimmed : "https://\(trimmed)"),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.host?.isEmpty == false else { return nil }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    /// The API behind an address someone typed, and how to sign in there. A bare domain may be the
    /// API itself or, as the cloud and the published setup have it, keep it under `/api/control`.
    static func resolve(_ address: URL) async throws -> RemoteServerConfig {
        var candidates = [address]
        if address.path.isEmpty { candidates = [address.appending(path: "api/control"), address] }
        var failure: RemoteError?
        for candidate in candidates {
            do {
                let value = try await RemoteClient(server: candidate).get("/auth/config", signed: false)
                guard let mode = value["auth_mode"].string else { throw RemoteError.unreadable }
                return RemoteServerConfig(server: candidate, browser: mode == "oidc")
            } catch {
                let error = RemoteError(error)
                if error.kind == .cancelled { throw error }
                failure = failure ?? error
            }
        }
        // A server of the previous generation answers on its own path: say what is wrong with it.
        if let old = try? await RemoteClient(server: address).get("/api/v2/health", signed: false), old["version"].string?.hasPrefix("2.") == true {
            throw RemoteError(kind: .invalid, code: "server_v2", message: String(localized: "这台服务器还是 Agents Anywhere 2，请先把它升级到 3"))
        }
        if failure?.kind == .offline { throw failure! }
        throw RemoteError(kind: .invalid, message: String(localized: "这个地址上没有找到 Agents Anywhere 服务器"))
    }

    // MARK: HTTP

    @discardableResult
    func get(_ path: String, signed: Bool = true) async throws -> JSON { try await send("GET", path, signed: signed) }

    @discardableResult
    func post(_ path: String, _ body: JSON = [:], signed: Bool = true) async throws -> JSON { try await send("POST", path, body: body, signed: signed) }

    @discardableResult
    func put(_ path: String, _ body: JSON) async throws -> JSON { try await send("PUT", path, body: body, signed: true) }

    @discardableResult
    func patch(_ path: String, _ body: JSON) async throws -> JSON { try await send("PATCH", path, body: body, signed: true) }

    @discardableResult
    func delete(_ path: String) async throws -> JSON { try await send("DELETE", path, signed: true) }

    /// `path?name=value…`, its values escaped; the empty ones are left out.
    static func path(_ path: String, _ query: [String: String?]) -> String {
        let pairs = query.compactMap { name, value in value.flatMap { $0.isEmpty ? nil : "\(name)=\(escaped($0))" } }.sorted()
        return pairs.isEmpty ? path : path + "?" + pairs.joined(separator: "&")
    }

    static func escaped(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text
    }

    /// The status with the answer, for the calls that speak through it (a sign-in still pending).
    private func raw(_ method: String, _ path: String, body: JSON?, token: String?) async throws -> (status: Int, data: Data) {
        guard let url = URL(string: server.absoluteString + path) else {
            throw RemoteError(kind: .invalid, message: String(localized: "服务器地址无效"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw RemoteError.unreadable }
            return (http.statusCode, data)
        } catch { throw RemoteError(error) }
    }

    private func send(_ method: String, _ path: String, body: JSON? = nil, signed: Bool) async throws -> JSON {
        var token = signed ? try await accessToken() : nil
        for attempt in 0..<2 {
            let (status, data) = try await raw(method, path, body: body, token: token)
            if status == 401, signed, attempt == 0 {
                access = nil
                token = try await accessToken()
                continue
            }
            guard 200..<300 ~= status else { throw RemoteError.server(status: status, body: data) }
            if data.isEmpty { return .null }
            guard let value = try? JSON.parse(data) else { throw RemoteError.unreadable }
            return value
        }
        throw RemoteError.signedOut
    }

    // MARK: Signing in

    /// Email and password, for a server that keeps its own accounts.
    func signIn(email: String, password: String) async throws -> RemoteCredentials {
        try adopt(try await post("/auth/login", [
            "email": .string(email), "password": .string(password), "client_id": .string(RemoteIdentity.mine.clientId), "client_platform": "ios",
        ], signed: false))
    }

    /// Asks for a page to approve the sign-in on, in a browser signed in to the account.
    func startBrowserLogin(name: String) async throws -> RemoteBrowserLogin {
        let value = try await post("/auth/device/start", ["access_level": "full", "client_name": .string(name), "platform": "ios"], signed: false)
        guard let code = value["device_code"].string, let page = (value["verification_uri_complete"].string ?? value["verification_uri"].string).flatMap(URL.init(string:)) else {
            throw RemoteError.unreadable
        }
        return RemoteBrowserLogin(server: server, page: page, userCode: value["user_code"].string ?? "", deviceCode: code, interval: max(1, value["interval"].double ?? 2))
    }

    /// Waits until the page has been answered. Throws when it was refused or ran out.
    func finish(_ login: RemoteBrowserLogin) async throws -> RemoteCredentials {
        while true {
            let (status, data) = try await raw("POST", "/auth/device/poll", body: ["device_code": .string(login.deviceCode)], token: nil)
            switch status {
            case 200: return try adopt(try JSON.parse(data))
            case 202, 400, 429, 500...599: try await Task.sleep(for: .seconds(login.interval))
            case 403: throw RemoteError(kind: .rejected, message: String(localized: "浏览器里拒绝了这次登录"))
            case 410: throw RemoteError(kind: .rejected, message: String(localized: "登录已超时，请重新开始"))
            default: throw RemoteError.server(status: status, body: data)
            }
        }
    }

    /// Asks the signed-in computer that showed a QR code to let this phone in; returns the secret
    /// its answer is read with.
    func requestLogin(_ code: RemoteLoginCode, name: String) async throws -> String {
        let value = try await post("/auth/mobile-login/request", [
            "user_id": .string(code.userId), "login_token": .string(code.token), "device_name": .string(name),
            "client_id": .string(RemoteIdentity.mine.clientId), "client_platform": "ios",
        ], signed: false)
        guard let secret = value["request_secret"].string else { throw RemoteError.unreadable }
        return secret
    }

    /// Waits for the confirmation on the computer. Throws when it is refused or runs out.
    func finish(_ code: RemoteLoginCode, secret: String) async throws -> RemoteCredentials {
        while true {
            try Task.checkCancellation()
            let status = try await post("/auth/mobile-login/status", ["login_token": .string(code.token), "request_secret": .string(secret)], signed: false)["status"].string
            switch status {
            case "approved":
                return try adopt(try await post("/auth/mobile-login/exchange", [
                    "user_id": .string(code.userId), "login_token": .string(code.token), "request_secret": .string(secret),
                ], signed: false))
            case "pending_web_confirm":
                try await Task.sleep(for: .milliseconds(1500))
            case "rejected":
                throw RemoteError(kind: .rejected, message: String(localized: "电脑上拒绝了这次登录"))
            case "expired":
                throw RemoteError(kind: .rejected, message: String(localized: "二维码已过期，请在电脑上刷新后重新扫描"))
            case "consumed":
                throw RemoteError(kind: .rejected, message: String(localized: "这个二维码已经用过了，请在电脑上刷新后重新扫描"))
            default:
                throw RemoteError(kind: .invalid, message: String(localized: "登录没有完成，请重新扫描"))
            }
        }
    }

    /// Tells the server this phone is done with the account. Nothing waits for it.
    func signOut() async {
        guard let refresh = credentials?.refreshToken else { return }
        credentials = nil
        _ = try? await post("/auth/logout", ["refresh_token": .string(refresh)], signed: false)
        await close()
    }

    // MARK: Tokens

    @discardableResult
    private func adopt(_ value: JSON) throws -> RemoteCredentials {
        guard let token = value["access_token"].string, let refresh = value["refresh_token"].string ?? credentials?.refreshToken,
              let userId = value["user"]["id"].string ?? credentials?.userId else { throw RemoteError.unreadable }
        access = (token, Date().addingTimeInterval(max(60, value["expires_in"].double ?? 900) - 45))
        let email = value["user"]["email"].string ?? credentials?.email
        let name = [value["user"]["display_name"].string, credentials?.name, email].compactMap { $0 }.first { !$0.isEmpty } ?? String(localized: "已登录")
        let next = RemoteCredentials(server: server, refreshToken: refresh, userId: userId, name: name, email: email)
        credentials = next
        return next
    }

    /// One renewal for all the requests that need a token together.
    private func accessToken() async throws -> String {
        if let access, access.until > .now { return access.token }
        if let renewal { return try await renewal.value }
        guard let refresh = credentials?.refreshToken else { throw RemoteError.signedOut }
        let task = Task { () throws -> String in
            let (status, data) = try await self.raw("POST", "/auth/refresh", body: ["refresh_token": .string(refresh)], token: nil)
            guard 200..<300 ~= status else { throw RemoteError.server(status: status, body: data) }
            let next = try self.adopt(try JSON.parse(data))
            // Saved before anything uses the token: the old one is good no more.
            self.changed(next)
            return self.access?.token ?? ""
        }
        renewal = task
        defer { renewal = nil }
        do { return try await task.value } catch let error as RemoteError where error.kind == .unauthorized && error.status == 401 {
            credentials = nil
            changed(nil)
            throw RemoteError.signedOut
        }
    }

    // MARK: The control service

    /// A call to the control service, made again on a new connection when the old one had gone.
    func control(_ method: String, _ request: JSON = [:]) async throws -> JSON {
        do {
            return try await call(method, request, on: mesh())
        } catch let error as MeshCallError where Self.lost(error) {
            await dropControl()
            do { return try await call(method, request, on: mesh()) } catch { throw RemoteError(error) }
        } catch { throw RemoteError(error) }
    }

    private func call(_ method: String, _ request: JSON, on mesh: Mesh) async throws -> JSON {
        let value = try await mesh.unary(Self.controlService, method, JSONValue(request), as: JSONValue.self, options: CallOptions(timeout: .seconds(20)))
        return JSON(value)
    }

    /// A stream of the control service; it ends with an error when the connection does.
    func controlStream(_ method: String, _ request: JSON = [:]) async throws -> ServerStream<JSONValue> {
        do {
            return try await mesh().serverStream(Self.controlService, method, JSONValue(request), of: JSONValue.self)
        } catch {
            await dropControl()
            throw RemoteError(error)
        }
    }

    private static func lost(_ error: MeshCallError) -> Bool {
        error.code == .unavailable || (error.code == .unauthenticated && error.source == "router")
    }

    private func mesh() async throws -> Mesh {
        if let control, control.until > .now { return control.mesh }
        if let opening { return try await opening.value }
        await dropControl()
        let task = Task { () throws -> Mesh in
            let value = try await self.post("/auth/router-token", ["client_id": .string(RemoteIdentity.mine.clientId), "platform": "ios"])
            let tokens = value["tokens"].array
            guard let token = tokens.first?["token"].string else { throw RemoteError.unreadable }
            let mesh = try Mesh(Router(urls: tokens.compactMap { $0["router_url"].string.map(Self.socket) }), options: MeshOptions(credentials: .bearer(token)))
            if self.closed { await mesh.close(); throw CancellationError() }
            self.control = (mesh, (RemoteTime.date(tokens[0]["expires_at"]) ?? .now.addingTimeInterval(900)).addingTimeInterval(-60))
            return mesh
        }
        opening = task
        defer { opening = nil }
        return try await task.value
    }

    private func dropControl() async {
        let old = control?.mesh
        control = nil
        await old?.close()
    }

    /// The app is back in front: a connection the system cut while it was away is let go at once.
    func check() async {
        guard let mesh = control?.mesh else { return }
        if await !mesh.checkConnection(timeout: .seconds(3)), control?.mesh === mesh { await dropControl() }
    }

    func close() async {
        closed = true
        await dropControl()
    }

    /// `https://…` as the router's clients want it.
    static func socket(_ address: String) -> String {
        if address.hasPrefix("https://") { return "wss://" + address.dropFirst(8) }
        if address.hasPrefix("http://") { return "ws://" + address.dropFirst(7) }
        return address
    }
}

/// The login a QR code on Agents Anywhere's web or desktop app carries.
struct RemoteLoginCode: Hashable {
    let server: URL
    let userId: String
    /// Whose account it is, as the computer names it.
    let account: String
    let token: String

    enum Reading: Hashable {
        case login(RemoteLoginCode)
        /// A code of Agents Anywhere 2, whose servers this app no longer talks to.
        case outdated
    }

    /// nil when the scanned text is not such a code.
    static func read(_ text: String) -> Reading? {
        guard let value = try? JSONDecoder().decode(JSON.self, from: Data(text.utf8)), value["type"].string == "agents-anywhere.mobile-login" else { return nil }
        guard value["version"].int == 3 else { return .outdated }
        guard let server = (value["serverUrl"].string ?? value["webOrigin"].string).flatMap(RemoteClient.serverURL(from:)),
              let userId = value["userId"].string, let token = value["loginToken"].string else { return nil }
        return .login(RemoteLoginCode(server: server, userId: userId, account: value["userLabel"].string ?? "", token: token))
    }
}

// MARK: JSON between the two libraries

extension JSON {
    /// What MeshCall decoded, as the app reads JSON. Numbers are doubles here, as everywhere in it.
    init(_ value: JSONValue) {
        switch value {
        case .null: self = .null
        case .bool(let value): self = .bool(value)
        case .int(let value): self = .number(Double(value))
        case .double(let value): self = .number(value)
        case .string(let value): self = .string(value)
        case .array(let values): self = .array(values.map(JSON.init))
        case .object(let fields): self = .object(fields.mapValues(JSON.init))
        }
    }
}

extension JSONValue {
    /// Whole numbers go out as integers: the computer's contracts ask for them.
    init(_ value: JSON) {
        switch value {
        case .null: self = .null
        case .bool(let value): self = .bool(value)
        case .number(let value): self = value.rounded() == value && abs(value) < 9e15 ? .int(Int64(value)) : .double(value)
        case .string(let value): self = .string(value)
        case .array(let values): self = .array(values.map(JSONValue.init))
        case .object(let fields): self = .object(fields.mapValues(JSONValue.init))
        }
    }
}
