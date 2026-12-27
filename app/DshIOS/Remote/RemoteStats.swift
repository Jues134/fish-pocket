import SwiftUI

/// What usage statistics say about remote control: which of its features are used, how they end,
/// and where the app sends people on to. Names and counts only: no server address, computer,
/// session, file or anything written goes into them.
enum RemoteStats {
    /// `remote.<what>`, with how it went or where it was done from.
    static func record(_ what: String, _ props: [String: JSON] = [:]) { Telemetry.record("remote." + what, props) }

    /// How an attempt ended: `remote.<what>` when it worked, `remote.<what>.failed` with the kind of error when not.
    static func ended(_ what: String, _ failure: Error? = nil, _ props: [String: JSON] = [:]) {
        guard let failure else { return record(what, props) }
        let error = RemoteError(failure)
        guard error.kind != .cancelled else { return }
        var props = props
        props["kind"] = .string("\(error.kind)")
        if let status = error.status { props["status"] = .number(Double(status)) }
        Telemetry.record("remote." + what + ".failed", props)
    }

    /// An agent by its own id where it is one everybody has; one the user added is only `custom`.
    static func agent(_ type: String) -> JSON { .string(RemoteAgentKind.known(type) ? type.lowercased() : "custom") }
}

/// The ways out of the app from remote control: Agents Anywhere's website, its download page, its
/// own iOS app in the App Store, its repository. Each one opened is counted, with the page it was on.
enum RemoteExit: String {
    case site, download, app, repository
    /// The sign-in page of the account's server, in the browser.
    case login
    /// A page an agent's entry names (how to get it), and the page its sign-in opens.
    case agentSite = "agent-site", agentLogin = "agent-login"
    /// A page a question of the agent asks to visit.
    case request
    /// A web page running on the computer.
    case preview

    var url: URL? {
        switch self {
        case .site: RemoteStore.Links.site
        case .download: RemoteStore.Links.download
        case .app: RemoteStore.Links.app
        case .repository: RemoteStore.Links.repository
        case .login, .agentSite, .agentLogin, .request, .preview: nil
        }
    }

    /// `remote.out.download`, `from`: `welcome`.
    func count(from place: String, _ props: [String: JSON] = [:]) {
        var props = props
        props["from"] = .string(place)
        Telemetry.record("remote.out." + rawValue, props)
    }
}
