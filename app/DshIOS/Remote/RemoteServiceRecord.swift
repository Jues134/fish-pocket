import CryptoKit
import Foundation

/// How a model service is spoken to.
enum RemoteModelFormat: String, CaseIterable, Identifiable, Codable {
    case anthropic = "anthropic-messages"
    case gemini = "google-generative-ai"
    case chat = "openai-completions"
    case responses = "openai-responses"
    var id: Self { self }

    var name: String {
        switch self {
        case .anthropic: "Anthropic Messages"
        case .gemini: "Google Generative AI"
        case .chat: "OpenAI Chat Completions"
        case .responses: "OpenAI Responses"
        }
    }
}

/// A model service the user set up for the agents on computers: an address, a key, the models it
/// has. Kept with the account, where every computer of it can use it, or on one computer only.
/// Plain Foundation: `scripts/test-swift-units.sh` tests what is written to the account.
struct RemoteModelService: Identifiable, Hashable {
    struct Endpoint: Hashable {
        var format: RemoteModelFormat
        var address: String
        /// Its own key, where it is not the service's.
        var key: String?
        var enabled = true
    }

    struct Model: Hashable, Identifiable {
        var id: String
        var name: String?
        /// The ways it can be asked; none named means all of them.
        var formats: [RemoteModelFormat] = []
        var reasoning: String?
        var enabled = true
        var source = "manual"
    }

    enum Place: Hashable { case account, computer(String) }

    let id: String
    var name: String
    var place: Place
    var endpoints: [Endpoint]
    var models: [Model]
    /// The key, when it is read back: the account's list has it, a computer never gives it out.
    var key: String
    var hasKey: Bool
    var preview: String?
    /// Encrypted with the account's PIN: only Agents Anywhere's own apps open it.
    var locked = false
    var mode = "manual"
    var updated: Date?

    static func newId() -> String {
        "ap_" + String(Int(Date().timeIntervalSince1970 * 1000), radix: 36) + "_" + (0..<12).map { _ in String("0123456789abcdef".randomElement()!) }.joined()
    }

    /// The addresses without `https://`, for a line under the name.
    var hosts: String {
        var seen: [String] = []
        for endpoint in endpoints where endpoint.enabled {
            if let host = URL(string: endpoint.address)?.host(), !seen.contains(host) { seen.append(host) }
        }
        return seen.count > 1 ? "\(seen[0]) +\(seen.count - 1)" : seen.first ?? ""
    }

    func models(for format: RemoteModelFormat) -> [Model] { models.filter { $0.enabled && ($0.formats.isEmpty || $0.formats.contains(format)) } }

    // MARK: The account's record

    /// What tells two versions of a record apart: the first 32 digits of the SHA-256 of its JSON,
    /// written exactly as Agents Anywhere's other apps write it.
    var digest: String {
        let endpoints = endpoints.map { (format: $0.format.rawValue, address: Self.trimmed($0.address), key: ($0.key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) }.sorted { $0.format < $1.format }
            .map { "{\"format\":\(Self.json($0.format)),\"base_url\":\(Self.json($0.address)),\"api_key\":\(Self.json($0.key))}" }
        let models = models.map { model in
            "{\"id\":\(Self.json(model.id.trimmingCharacters(in: .whitespacesAndNewlines))),\"name\":\(Self.json((model.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines))),"
                + "\"formats\":[\(model.formats.map(\.rawValue).sorted().map(Self.json).joined(separator: ","))],\"reasoning\":\(Self.json(model.reasoning ?? "")),"
                + "\"enabled\":\(model.enabled),\"source\":\(Self.json(model.source))}"
        }
        let text = "{\"schema_version\":2,\"model_mode\":\(Self.json(mode)),\"name\":\(Self.json(name.trimmingCharacters(in: .whitespacesAndNewlines))),"
            + "\"api_key\":\(Self.json(key.trimmingCharacters(in: .whitespacesAndNewlines))),\"endpoints\":[\(endpoints.joined(separator: ","))],\"model_entries\":[\(models.joined(separator: ","))]}"
        return String(SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    static func trimmed(_ address: String) -> String {
        var address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while address.hasSuffix("/") { address.removeLast() }
        return address
    }

    /// A string as JavaScript's `JSON.stringify` writes it.
    private static func json(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case let scalar where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
