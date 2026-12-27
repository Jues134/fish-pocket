import CryptoKit
import Foundation

/// What the account keeps in Agents Anywhere's cloud drive: files on their way between the phone
/// and its computers, kept for a few days. The bytes go straight to the store the server names,
/// never through the server.
struct RemoteDriveFile: Identifiable, Hashable {
    let id: String
    var name: String
    /// Where it is in the drive: `/报告/终稿.pdf`.
    var path: String
    /// What a computer opens it by: `drive:/…`.
    var ref: String
    var size: Int
    var mediaType: String?
    /// Encrypted before it was sent, with a key the server never had: it cannot be opened here.
    var sealed: Bool
    /// The drive looks after it itself: a message's attachment on its way.
    var managed: Bool
    /// `pending` while it is still being sent, then `ready`.
    var status: String
    var expires: Date?

    init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        path = json["path"].string ?? ""
        sealed = (json["encryption_mode"].string ?? "none") != "none"
        // What was encrypted before it was sent has no name here, only the server's number for it.
        let given = sealed ? json["filename"].string ?? "" : json["name"].string ?? json["filename"].string ?? ""
        name = !given.isEmpty ? given : sealed ? String(localized: "加密的附件") : String(localized: "未命名文件")
        ref = json["ref"].string ?? ""
        size = json["size_bytes"].int ?? 0
        mediaType = json["mime_type"].string
        managed = json["managed"].bool ?? false
        status = json["status"].string ?? "ready"
        expires = RemoteTime.date(json["expires_at"])
    }

    var ready: Bool { status == "ready" }
}

struct RemoteDriveFolder: Identifiable, Hashable {
    let id: String
    var name: String
    var path: String
    /// One of the drive's own, which stays as it is.
    var system: Bool

    init?(_ json: JSON) {
        guard let id = json["id"].string, let path = json["path"].string else { return nil }
        self.id = id
        self.path = path
        name = json["name"].string ?? RemoteFileLinks.displayName(path)
        system = json["system"].bool ?? json["managed"].bool ?? false
    }
}

struct RemoteDriveQuota: Hashable {
    var enabled: Bool
    var used: Int
    /// Negative: no limit.
    var total: Int
    var mostPerFile: Int

    init(_ json: JSON) {
        enabled = json["enabled"].bool ?? true
        used = json["used_bytes"].int ?? 0
        total = json["quota_bytes"].int ?? 0
        mostPerFile = json["max_file_bytes"].int ?? 0
    }

    var fraction: Double? { total > 0 ? min(1, Double(used) / Double(total)) : nil }
}

/// A link anyone can download one file with, until it runs out.
struct RemoteDriveShare: Identifiable, Hashable {
    let id: String
    let url: URL
    let expires: Date?
    let downloads: Int

    init?(_ json: JSON) {
        guard let id = json["id"].string, let url = json["url"].string.flatMap(URL.init(string:)) else { return nil }
        self.id = id
        self.url = url
        expires = RemoteTime.date(json["expires_at"])
        downloads = json["download_count"].int ?? 0
    }
}

/// The drive's calls, on the account's server.
struct RemoteDrive {
    let client: RemoteClient

    /// The most the phone sends at once: it has the file in hand while it does.
    static let most = 200 * 1024 * 1024

    func quota() async throws -> RemoteDriveQuota { RemoteDriveQuota(try await client.get("/drive/quota")) }

    func list(_ path: String, offset: Int = 0) async throws -> (folders: [RemoteDriveFolder], files: [RemoteDriveFile], total: Int, quota: RemoteDriveQuota?) {
        let value = try await client.get(RemoteClient.path("/drive/entries", ["path": path, "limit": "200", "offset": offset > 0 ? "\(offset)" : nil]))
        return (value["folders"].array.compactMap(RemoteDriveFolder.init), value["files"].array.compactMap(RemoteDriveFile.init),
                value["total_files"].int ?? 0, value["quota"].isNull ? nil : RemoteDriveQuota(value["quota"]))
    }

    func makeFolder(_ path: String) async throws { try await client.post("/drive/folders", ["path": .string(path)]) }
    func move(_ file: RemoteDriveFile, to path: String) async throws { try await client.patch("/drive/files/" + RemoteClient.escaped(file.id), ["path": .string(path)]) }
    func move(_ folder: RemoteDriveFolder, to path: String) async throws { try await client.patch("/drive/folders/" + RemoteClient.escaped(folder.id), ["path": .string(path)]) }
    func delete(_ file: RemoteDriveFile) async throws { try await client.delete("/drive/files/" + RemoteClient.escaped(file.id)) }
    func delete(_ folder: RemoteDriveFolder) async throws { try await client.delete("/drive/folders/" + RemoteClient.escaped(folder.id)) }

    func shares(of file: RemoteDriveFile) async throws -> [RemoteDriveShare] {
        try await client.get("/drive/files/\(RemoteClient.escaped(file.id))/share-links")["links"].array.compactMap(RemoteDriveShare.init)
    }

    func share(_ file: RemoteDriveFile, for seconds: Int) async throws -> RemoteDriveShare {
        let value = try await client.post("/drive/files/\(RemoteClient.escaped(file.id))/share-links", ["expires_in_seconds": .number(Double(seconds))])
        guard let link = RemoteDriveShare(value) else { throw RemoteError.unreadable }
        return link
    }

    func stop(_ share: RemoteDriveShare, of file: RemoteDriveFile) async throws {
        try await client.delete("/drive/files/\(RemoteClient.escaped(file.id))/share-links/\(RemoteClient.escaped(share.id))")
    }

    /// Where a file is fetched from for the next few minutes.
    func address(of id: String) async throws -> (url: String, headers: [String: String]) {
        let value = try await client.get("/drive/files/\(RemoteClient.escaped(id))/download-url")["download"]
        guard let url = value["url"].string else { throw RemoteError.unreadable }
        return (url, value["headers"].object.compactMapValues(\.string))
    }

    /// A copy of the file on the phone.
    func download(_ file: RemoteDriveFile) async throws -> URL {
        let place = try await address(of: file.id)
        guard let url = URL(string: place.url) else { throw RemoteError.unreadable }
        var request = URLRequest(url: url)
        for (name, value) in place.headers { request.setValue(value, forHTTPHeaderField: name) }
        do {
            let (copy, response) = try await URLSession.shared.download(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode, 200..<300 ~= status else {
                throw RemoteError(kind: .server, message: String(localized: "文件没有下载下来，请稍后再试"))
            }
            let folder = FileManager.default.temporaryDirectory.appending(path: "remote-files/\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appending(path: file.name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_"))
            try FileManager.default.moveItem(at: copy, to: target)
            return target
        } catch { throw RemoteError(error) }
    }

    /// What is told about a file that is sent.
    struct Sending {
        var name: String?
        var mediaType: String?
        var folder: String
        /// The nonce it was encrypted with, where it was.
        var nonce: String?
        /// `mobile`, or `attachment` for a message's file on its way to `deviceId`.
        var source = "mobile"
        var deviceId: String?
        var deviceName: String?
    }

    /// Sends `data` to the drive: asks for a place, puts it there, says it is done. What went wrong
    /// half-way is taken back, so it does not sit in the account's space.
    func upload(_ data: Data, _ about: Sending, progress: (@Sendable (Double) -> Void)? = nil) async throws -> String {
        let digest = await Task.detached { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }.value
        var body: [String: JSON] = [
            "purpose": "transfer", "size_bytes": .number(Double(data.count)), "sha256": .string(digest), "folder": .string(about.folder), "on_conflict": "rename",
            "encryption_mode": about.nonce == nil ? "none" : "ephemeral_key", "source_kind": .string(about.source),
        ]
        if let name = about.name { body["filename"] = .string(name) }
        if let type = about.mediaType { body["mime_type"] = .string(type) }
        if let nonce = about.nonce { body["encryption_nonce"] = .string(nonce) }
        if let id = about.deviceId { body["source_device_id"] = .string(id) }
        if let name = about.deviceName { body["source_device_name"] = .string(name) }
        let made = try await client.post("/drive/uploads", .object(body))
        guard let id = made["file"]["id"].string, let url = made["upload"]["url"].string.flatMap(URL.init(string:)) else { throw RemoteError.unreadable }
        do {
            var request = URLRequest(url: url)
            request.httpMethod = made["upload"]["method"].string ?? "PUT"
            request.timeoutInterval = 600
            for (name, value) in made["upload"]["headers"].object { request.setValue(value.string, forHTTPHeaderField: name) }
            let (_, response) = try await URLSession.shared.upload(for: request, from: data, delegate: UploadProgress { progress?($0) })
            guard let answer = response as? HTTPURLResponse, 200..<300 ~= answer.statusCode else {
                throw RemoteError(kind: .server, message: String(localized: "文件没有传到云盘，请稍后再试"))
            }
            var done: [String: JSON] = [:]
            if let tag = answer.value(forHTTPHeaderField: "ETag") { done["etag"] = .string(tag) }
            try await client.post("/drive/files/\(id)/complete", .object(done))
            return id
        } catch {
            let problem = RemoteError(error)
            let client = client
            // On its own: the upload may have been cancelled, and the place is to be given back all the same.
            Task.detached { _ = try? await client.delete("/drive/files/\(id)?reason=\(problem.kind == .cancelled ? "cancelled" : "failed")") }
            throw problem
        }
    }

    private final class UploadProgress: NSObject, URLSessionTaskDelegate, Sendable {
        let said: @Sendable (Double) -> Void
        init(_ said: @escaping @Sendable (Double) -> Void) { self.said = said }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            if totalBytesExpectedToSend > 0 { said(Double(totalBytesSent) / Double(totalBytesExpectedToSend)) }
        }
    }
}

/// A message's file on its way to the computer it is for.
enum RemoteAttachmentUpload {
    /// What a call to the computer carries; more goes by way of the drive.
    static let direct = 10 * 1024 * 1024

    /// The largest file that can go to this computer. Only the account's computers reach its drive.
    @MainActor static func most(for deviceId: String) -> Int {
        let store = RemoteStore.shared
        return store.device(deviceId)?.link == .account && store.driveOffered ? RemoteDrive.most : direct
    }

    /// Puts the file on the computer; the message part that names it there.
    @MainActor
    static func send(_ file: RemoteUpload, to deviceId: String, session: String?, progress: (@Sendable (Double) -> Void)? = nil) async throws -> JSON {
        let store = RemoteStore.shared
        let saved: JSON
        if file.data.count <= direct {
            var request: [String: JSON] = ["filename": .string(file.name), "data_base64": .string(file.data.base64EncodedString())]
            if let session { request["session_id"] = .string(session) }
            saved = try await store.links.call(deviceId, RemoteService.device, "save_attachment", .object(request), timeout: .seconds(120))
        } else {
            guard let client = store.client, let device = store.device(deviceId), device.link == .account else {
                throw RemoteError(kind: .invalid, message: String(localized: "直接连接的电脑一次最多收 10 MB 的文件"))
            }
            let drive = RemoteDrive(client: client)
            var about = RemoteDrive.Sending(name: file.name, mediaType: file.mediaType, folder: "/Transfers", source: "attachment", deviceId: deviceId, deviceName: device.name)
            var request: [String: JSON] = ["filename": .string(file.name)]
            var data = file.data
            if device.encrypted {
                // Sealed with a key only the computer is told, over its own encrypted connection:
                // neither the server nor the store learns the file or its name.
                let plain = data
                let sealed = try await Task.detached { try RemoteSeal(plain) }.value
                data = sealed.data
                (about.name, about.mediaType, about.nonce) = (nil, nil, sealed.nonce)
                request["aes_gcm_key_base64url"] = .string(sealed.key)
                request["iv_base64url"] = .string(sealed.nonce)
            }
            let id = try await drive.upload(data, about, progress: progress)
            request["download_url"] = .string(try await drive.address(of: id).url)
            request["sha256_hex"] = .string(await Task.detached { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }.value)
            // Once the computer has it, or could not take it, the copy on the way there is of no use to anyone.
            defer { Task.detached { _ = try? await client.delete("/drive/files/" + RemoteClient.escaped(id)) } }
            saved = try await store.links.call(deviceId, RemoteService.device, "fetch_drive_file", .object(request), timeout: .seconds(600))
            RemoteStats.record("send.large")
        }
        guard let path = saved["path"].string else { throw RemoteError.unreadable }
        return ["type": "attachment", "path": .string(path), "media_type": .string(file.mediaType), "name": .string(file.name), "size_bytes": .number(Double(file.data.count))]
    }
}

/// A file encrypted once, with a key made for it: AES-GCM, the tag after the ciphertext.
struct RemoteSeal {
    let data: Data
    let key: String
    let nonce: String

    init(_ plain: Data) throws {
        let key = SymmetricKey(size: .bits256), nonce = AES.GCM.Nonce()
        let box = try AES.GCM.seal(plain, using: key, nonce: nonce)
        data = box.ciphertext + box.tag
        self.key = Self.text(key.withUnsafeBytes { Data($0) })
        self.nonce = Self.text(Data(nonce))
    }

    private static func text(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
