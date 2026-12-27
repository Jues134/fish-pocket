import Foundation

/// A file a remote message carries. The computer keeps it: what travels with the message is its path.
struct RemoteAttachment: Identifiable, Hashable {
    enum Source: Hashable {
        /// A message this phone just sent.
        case local(Data)
        /// On the computer, at this path.
        case device(path: String)
    }

    var id: String
    var name: String
    var mediaType: String
    var size: Int?
    var source: Source
    /// Pointed at in the project, rather than sent along.
    var reference = false

    var isImage: Bool {
        if mediaType.lowercased().hasPrefix("image/") { return true }
        return ["png", "apng", "jpg", "jpeg", "gif", "webp", "avif", "heic", "heif", "tiff", "bmp"]
            .contains((name as NSString).pathExtension.lowercased())
    }

    init?(_ part: JSON) {
        guard let path = part["path"].string, !path.isEmpty else { return nil }
        id = path
        name = part["name"].string ?? part["label"].string ?? RemoteFileLinks.displayName(path)
        mediaType = part["media_type"].string ?? "application/octet-stream"
        size = part["size_bytes"].int
        source = .device(path: path)
        reference = part["type"].string == "file_ref"
    }

    init(upload: RemoteUpload, id: String) {
        self.id = id
        name = upload.name
        mediaType = upload.mediaType
        size = upload.data.count
        source = .local(upload.data)
    }
}

/// What a message is made of: texts, quoted snippets, files by path.
enum RemoteParts {
    static func read(_ parts: JSON, command: JSON = .null) -> (text: String, attachments: [RemoteAttachment]) {
        var texts: [String] = [], attachments: [RemoteAttachment] = []
        for part in parts.array {
            switch part["type"].string {
            case "text":
                // What a message points at reads as `@名字`; how the agent gets there is not for reading.
                if let text = part["text"].string, !text.isEmpty { texts.append(RemoteMentions.read(text)?.text ?? text) }
            case "snippet":
                texts.append("```\(part["language"].string ?? "")\n\(part["text"].string ?? "")\n```")
            case "attachment", "file_ref":
                if let file = RemoteAttachment(part) { attachments.append(file) }
            default: break
            }
        }
        var text = texts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if let name = command["name"].string {
            let arguments = command["args"].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let line = "/" + (name.hasPrefix("/") ? String(name.dropFirst()) : name) + (arguments.isEmpty ? "" : " " + arguments)
            if text != line, !text.hasPrefix(line + "\n") { text = text.isEmpty || text == arguments ? line : line + "\n\n" + text }
        }
        return (text, attachments)
    }

    static func mentions(_ parts: JSON) -> [RemoteMention] {
        parts.array.flatMap { $0["type"].string == "text" ? RemoteMentions.read($0["text"].string ?? "")?.mentions ?? [] : [] }
    }
}
