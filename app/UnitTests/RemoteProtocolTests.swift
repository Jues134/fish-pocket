import Foundation

// What a phone and a computer work out on their own when they connect (`Remote/RemoteProtocol.swift`):
// the code both screens show, the proof a direct connection opens with, the codes and addresses a
// user scans or types. The vectors are Agents Anywhere's (`contracts/aa-v3`). Run with
// `scripts/test-swift-units.sh`.

@main
enum RemoteProtocolTests {
    static func main() {
        var failures = 0
        func expect<T: Equatable>(_ value: T, _ wanted: T, _ what: String) {
            if value == wanted { print("ok   \(what)") } else { failures += 1; print("FAIL \(what): \(value) ≠ \(wanted)") }
        }
        func bytes(from first: UInt8) -> Data { Data((0..<32).map { first + $0 }) }

        // The pairing code.
        let device = "dev-550e8400-e29b-41d4-a716-446655440000", pairing = "pair-0194f1a0-7b2c-7000-8000-000000000001"
        expect(Base64URL.encode(Data(hex: "c01fea6c08796b94fd5053b0f969f2574a7d9ec76176b5f066782f373ed39f78")),
               RemotePairingCode.commit(deviceId: device, pairingId: pairing, clientKey: bytes(from: 0x00), clientNonce: bytes(from: 0x40)), "commitment")
        expect(RemotePairingCode.code(deviceId: device, pairingId: pairing, clientKey: bytes(from: 0x00), deviceKey: bytes(from: 0x20),
                                      clientNonce: bytes(from: 0x40), deviceNonce: bytes(from: 0x60)), "S3ZN-05XV", "code")
        // Lengths count UTF-8 bytes.
        expect(RemotePairingCode.code(deviceId: "设备-α-🖥️", pairingId: "配对-β-🔑", clientKey: bytes(from: 0xA1), deviceKey: bytes(from: 0xB1),
                                      clientNonce: bytes(from: 0xC1), deviceNonce: bytes(from: 0xD1)), "2KX9-MBQ5", "code of names beyond ASCII")

        // The proof of a direct connection.
        expect(try? RemoteDirectProof.make(
            privateKey: "XasIfmJKikt54X-Lg4AO5m87sSkmGLb9HC-LJ_-I4Os", hostKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
            deviceId: "550e8400-e29b-41d4-a716-446655440000", clientKey: "3p7bfXt9wbTTW2HC7OQ1Nz-DQ8hbeGdNrfx-FG-IK08",
            timestamp: 1_797_334_000_000, nonce: "nonce-test-0001-abcdefghijklmnop"), "ikbeCXAuk5CRyqT-CtGCS7_eZ7Uo7xLqf0ePxkNOd-k", "direct proof")

        // Keys.
        expect(Base64URL.decode("AAEC_-8").map { [UInt8]($0) }, [0, 1, 2, 0xFF, 0xEF], "base64url without padding")
        expect(Base64URL.key("AAEC") == nil, true, "a key of another length")

        // Addresses.
        func typed(_ text: String) -> String? { RemoteEndpoint(typed: text)?.label }
        expect(typed("192.0.2.5"), "192.0.2.5:17420", "address alone")
        expect(typed(" 192.0.2.5:9000 "), "192.0.2.5:9000", "address and port")
        expect(typed("http://mac.example/lan"), "mac.example:17420", "pasted as a link")
        expect(typed("[fd7a::1]:9000"), "[fd7a::1]:9000", "IPv6 and port")
        expect(typed("fd7a::1"), "[fd7a::1]:17420", "IPv6 alone")
        expect(typed("192.0.2.5:port"), nil, "a port that is no number")
        expect(typed(""), nil, "nothing")

        // The code a computer shows for a direct connection.
        let key = "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo"
        let code = RemoteDirectCode(scanned: "aa-lan://v1?id=dev-1&pk=\(key)&p=17421&h=192.0.2.5,198.51.100.9&n=Study%20Mac&t=once")
        expect(code?.deviceId, "dev-1", "scanned id")
        expect(code?.endpoints.map(\.label), ["192.0.2.5:17421", "198.51.100.9:17421"], "scanned addresses")
        expect(code?.name, "Study Mac", "scanned name")
        expect(code?.token, "once", "scanned one-time word")
        expect(RemoteDirectCode(scanned: "aa-lan://v1?id=dev-1&pk=short&h=192.0.2.5") == nil, true, "a key that is none")
        expect(RemoteDirectCode(scanned: "https://example.com/?id=dev-1&pk=\(key)&h=192.0.2.5") == nil, true, "another link")

        if failures > 0 { print("\(failures) failed"); exit(1) }
    }
}

private extension Data {
    init(hex: String) {
        self.init(stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! })
    }
}
