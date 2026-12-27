import SwiftUI
import UniformTypeIdentifiers

/// The bytes behind a remote file, read off its computer a piece at a time.
enum RemoteFileFetch {
    private static let piece = 4 << 20

    @MainActor
    static func data(_ attachment: RemoteAttachment, deviceId: String?, cwd: String?) async throws -> Data {
        switch attachment.source {
        case .local(let data): data
        case .device(let path): try await device(path: path, root: cwd, deviceId: deviceId)
        }
    }

    /// The whole file, or its first `limit` bytes.
    @MainActor
    static func device(path: String, root: String?, deviceId: String?, limit: Int? = nil) async throws -> Data {
        try await read(path: path, root: root, deviceId: deviceId, limit: limit).data
    }

    @MainActor
    static func read(path: String, root: String?, deviceId: String?, limit: Int?) async throws -> (data: Data, size: Int) {
        guard let deviceId, !deviceId.isEmpty else {
            throw RemoteError(kind: .invalid, message: String(localized: "不知道这个文件在哪台电脑上"))
        }
        let store = RemoteStore.shared
        guard store.device(deviceId)?.usable ?? false, let links = store.links else {
            throw RemoteError(kind: .offline, message: String(localized: "电脑离线，暂时打不开电脑上的文件"))
        }
        let path = RemoteFileLinks.resolve(path, root: root)
        var data = Data(), size = 0
        while true {
            try Task.checkCancellation()
            let most = min(piece, limit.map { $0 - data.count } ?? piece)
            let value = try await links.call(deviceId, RemoteService.device, "fs_read", [
                "file_path": .string(path), "offset_bytes": .number(Double(data.count)), "max_bytes": .number(Double(most)),
            ], timeout: .seconds(90))
            let content = value["content"].string ?? ""
            guard let bytes = value["encoding"].string == "base64" ? Data(base64Encoded: content) : Data(content.utf8) else { throw RemoteError.unreadable }
            size = value["size_bytes"].int ?? 0
            data.append(bytes)
            // Text comes whole characters at a time, so what was read is the computer's to say.
            let read = value["bytes_read"].int ?? bytes.count
            if value["eof"].bool ?? true || read == 0 || data.count >= (limit ?? .max) { return (data, size) }
        }
    }

    /// A copy on the phone for Quick Look, named so it picks the right viewer.
    static func temporaryCopy(_ data: Data, name: String, mediaType: String?) throws -> URL {
        var file = (name as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "_")
        if file.isEmpty || file == "." || file == ".." { file = "file" }
        if (file as NSString).pathExtension.isEmpty, let mediaType, let ext = UTType(mimeType: mediaType)?.preferredFilenameExtension {
            file += ".\(ext)"
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "remote-files/\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: file)
        try data.write(to: url)
        return url
    }
}
