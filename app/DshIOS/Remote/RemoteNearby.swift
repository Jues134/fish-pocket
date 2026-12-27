import Foundation
import Network
import SwiftUI

/// Computers on the same network that let themselves be found: each says its name and where it
/// listens over Bonjour. Found is not trusted: connecting to one still pairs with it, with the code
/// both screens show.
@MainActor
@Observable
final class RemoteNearby {
    struct Computer: Identifiable, Hashable {
        let id: String
        let deviceId: String?
        let name: String
        let platform: String?
        let port: Int
        fileprivate let service: NWEndpoint
    }

    private(set) var computers: [Computer] = []
    /// The system was told not to let the app look at the local network.
    private(set) var denied = false
    @ObservationIgnored private var browser: NWBrowser?

    static let type = "_agents-anywhere._tcp"

    func start() {
        stop()
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.type, domain: nil), using: NWParameters())
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: self?.denied = false
                case .waiting(let error), .failed(let error):
                    // `kDNSServiceErr_PolicyDenied`: 设置 › 隐私 › 本地网络 is off for the app.
                    if case .dns(let code) = error, code == -65570 { self?.denied = true }
                default: break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { result -> Computer? in
                guard case .service(let name, let type, let domain, _) = result.endpoint else { return nil }
                var words: [String: String] = [:]
                if case .bonjour(let record) = result.metadata { words = record.dictionary }
                let given = words["name"] ?? ""
                return Computer(id: "\(name)|\(type)|\(domain)", deviceId: words["id"], name: given.isEmpty ? name : given, platform: words["plat"],
                                port: words["p"].flatMap(Int.init) ?? RemoteEndpoint.defaultPort, service: result.endpoint)
            }
            MainActor.assumeIsolated { self?.computers = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    /// Where a found computer is: the system turns its name into an address when it is connected to.
    static func address(of computer: Computer) async -> RemoteEndpoint? {
        let connection = NWConnection(to: computer.service, using: .tcp)
        defer { connection.cancel() }
        return await withTaskGroup(of: RemoteEndpoint?.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    let once = Once(continuation)
                    connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            guard case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint else { return once.give(nil) }
                            // The interface at the end (`%en0`) is this phone's, not part of the address, except for a link-local one.
                            var text = "\(host)"
                            if !text.lowercased().hasPrefix("fe80"), let cut = text.firstIndex(of: "%") { text = String(text[..<cut]) }
                            once.give(RemoteEndpoint(host: text, port: Int(port.rawValue), kind: "lan"))
                        case .failed, .cancelled: once.give(nil)
                        default: break
                        }
                    }
                    connection.start(queue: .global(qos: .userInitiated))
                }
            }
            group.addTask { try? await Task.sleep(for: .seconds(6)); connection.cancel(); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<RemoteEndpoint?, Never>?
        init(_ continuation: CheckedContinuation<RemoteEndpoint?, Never>) { self.continuation = continuation }
        func give(_ value: RemoteEndpoint?) {
            lock.withLock { defer { continuation = nil }; return continuation }?.resume(returning: value)
        }
    }
}
