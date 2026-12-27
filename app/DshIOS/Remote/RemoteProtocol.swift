import CryptoKit
import Foundation
import Security

/// The rules of Agents Anywhere v3 that have to come out byte for byte as its other ends compute
/// them: the code both screens show while a phone and an encrypted computer are paired, the proof a
/// paired phone gives a computer it reaches directly, and the QR code that computer shows. Written
/// from the project's protocol notes (`docs/v3/lan-mode-spec.md`) and checked against its published
/// vectors (`RemoteProtocolTests`).

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var text = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        return Data(base64Encoded: text)
    }

    /// A 32-byte key or nonce.
    static func key(_ text: String) -> Data? {
        guard let data = decode(text), data.count == 32 else { return nil }
        return data
    }

    static func random(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            bytes = (0..<count).map { _ in UInt8.random(in: .min ... .max) }
        }
        return Data(bytes)
    }
}

/// Pairing with an encrypted computer. The phone commits to a nonce before it sees the computer's,
/// then both work out the same eight characters from the two keys and the two nonces: a server in
/// the middle that swapped a key would make the two screens differ.
enum RemotePairingCode {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func newId() -> String { "pair_" + Base64URL.encode(Base64URL.random(16)) }

    static func commit(deviceId: String, pairingId: String, clientKey: Data, clientNonce: Data) -> String {
        Base64URL.encode(digest(["aa-v3/sas/commit", deviceId, pairingId], [clientKey, clientNonce]))
    }

    /// `XXXX-XXXX`, the first 40 bits in Crockford's Base32.
    static func code(deviceId: String, pairingId: String, clientKey: Data, deviceKey: Data, clientNonce: Data, deviceNonce: Data) -> String {
        let bytes = [UInt8](digest(["aa-v3/sas/code", deviceId, pairingId], [clientKey, deviceKey, clientNonce, deviceNonce]))
        let bits = bytes.prefix(5).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let letters = (0..<8).map { alphabet[Int(bits >> (35 - 5 * UInt64($0)) & 31)] }
        return String(letters[0..<4]) + "-" + String(letters[4..<8])
    }

    /// Texts framed by their length, then the raw 32-byte values.
    private static func digest(_ texts: [String], _ values: [Data]) -> Data {
        var framed = Data()
        for text in texts {
            let bytes = Data(text.utf8)
            withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { framed.append(contentsOf: $0) }
            framed.append(bytes)
        }
        values.forEach { framed.append($0) }
        return Data(SHA256.hash(data: framed))
    }
}

/// One address a computer answers direct connections at.
struct RemoteEndpoint: Codable, Hashable {
    static let defaultPort = 17420

    var host: String
    var port: Int
    /// `lan`, `vpn`, `mdns`, or `custom` for one the user typed.
    var kind: String

    init(host: String, port: Int, kind: String) {
        self.host = host
        self.port = port
        self.kind = kind
    }

    init?(_ json: JSON) {
        guard let host = json["host"].string, !host.isEmpty, let port = json["port"].int, 1...65535 ~= port else { return nil }
        self.init(host: host, port: port, kind: json["kind"].string ?? "lan")
    }

    /// What someone types or a QR code lists: `192.0.2.42`, `mac.example:17420`, `[fd7a::1]:17420`,
    /// `http://198.51.100.9:17420`.
    init?(typed text: String, port defaultPort: Int = defaultPort, kind: String = "custom") {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = text.range(of: "://") {
            guard ["http", "https", "ws", "wss"].contains(text[..<scheme.lowerBound].lowercased()) else { return nil }
            text = String(text[scheme.upperBound...])
        }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        var host = text, port = defaultPort
        if text.hasPrefix("[") {
            guard let end = text.firstIndex(of: "]") else { return nil }
            host = String(text[text.index(after: text.startIndex)..<end])
            let rest = text[text.index(after: end)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let number = Int(rest.dropFirst()) else { return nil }
                port = number
            }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            guard let number = Int(text[text.index(after: colon)...]) else { return nil }
            host = String(text[..<colon])
            port = number
        }
        guard !host.isEmpty, !host.contains(where: \.isWhitespace), 1...65535 ~= port else { return nil }
        self.init(host: host, port: port, kind: kind)
    }

    /// `192.0.2.42:17420`, an IPv6 address in brackets.
    var label: String { (host.contains(":") ? "[\(host)]" : host) + ":\(port)" }
    var http: URL? { URL(string: "http://" + label) }

    /// Each address once, in order.
    static func unique(_ endpoints: [RemoteEndpoint]) -> [RemoteEndpoint] {
        var seen: Set<String> = []
        return endpoints.filter { seen.insert($0.label.lowercased()).inserted }
    }
}

/// A computer reached at its own address, on the same network or over a VPN such as Tailscale:
/// no account and no server in between, and always end-to-end encrypted.
struct RemoteDirectComputer: Codable, Hashable {
    var id: String
    var name: String
    var platform: String?
    var publicKey: String
    var endpoints: [RemoteEndpoint]
    /// The address that worked last, tried first.
    var lastGood: RemoteEndpoint?
    /// The same computer's id on its account, when it is signed in to one.
    var accountDeviceId: String?
}

/// The QR code (or link) a computer shows for a direct connection: `aa-lan://v1?id=…&pk=…&p=…&h=…`.
/// With `token`, good once and for a few minutes, the phone is paired by scanning it.
struct RemoteDirectCode: Hashable {
    var deviceId: String
    var publicKey: String
    var endpoints: [RemoteEndpoint]
    var name: String?
    var token: String?

    init?(scanned text: String) {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "aa-lan", parts.host?.lowercased() == "v1" else { return nil }
        func item(_ name: String) -> String? {
            let value = parts.queryItems?.last { $0.name == name }?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }
        let port = item("p").flatMap(Int.init) ?? RemoteEndpoint.defaultPort
        guard let id = item("id"), let key = item("pk"), Base64URL.key(key) != nil, let hosts = item("h") else { return nil }
        endpoints = RemoteEndpoint.unique(hosts.split(separator: ",").compactMap { RemoteEndpoint(typed: String($0), port: port, kind: "lan") })
        guard !endpoints.isEmpty else { return nil }
        deviceId = id
        publicKey = key
        name = item("n")
        token = item("t")
    }
}

/// What a paired phone sends a computer for a direct connection: an HMAC only the holder of its
/// private key (or the computer) can make, over the time and a nonce so that it works once.
enum RemoteDirectProof {
    static func make(privateKey: String, hostKey: String, deviceId: String, clientKey: String, timestamp: Int64, nonce: String) throws -> String {
        guard let mine = Base64URL.key(privateKey), let theirs = Base64URL.key(hostKey) else { throw CocoaError(.coderInvalidValue) }
        let shared = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: mine)
            .sharedSecretFromKeyAgreement(with: .init(rawRepresentation: theirs))
        var seed = Data("aa-lan-tunnel-v1\0".utf8)
        shared.withUnsafeBytes { seed.append(contentsOf: $0) }
        let key = SymmetricKey(data: Data(SHA256.hash(data: seed)))
        let message = Data("\(deviceId)\n\(clientKey)\n\(timestamp)\n\(nonce)".utf8)
        return Base64URL.encode(Data(HMAC<SHA256>.authenticationCode(for: message, using: key)))
    }
}
