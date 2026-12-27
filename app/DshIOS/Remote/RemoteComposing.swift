import Foundation
import Observation

/// What the input of a remote conversation (`RemoteComposer`) writes into: a session that is there
/// (`RemoteSessionModel`), or one about to be made on a computer (`RemoteNewSession`).
@MainActor
protocol RemoteComposing: AnyObject, Observable {
    /// 按住说话 in the input: the words go as the message.
    var voice: VoiceInput { get }
    var draft: String { get set }
    var attachments: [RemoteUpload] { get set }
    /// What the draft points at with `@`, as it was picked.
    var mentions: [RemoteMention] { get set }
    /// Text quoted from the conversation, sent ahead of the draft.
    var quotes: [String] { get }
    /// Bumped to ask the input for the keyboard.
    var quoteRequest: Int { get }
    var commands: [RemoteCommand] { get }

    var deviceId: String { get }
    /// The folder on the computer that files are named from.
    var cwd: String? { get }
    /// The session written to, which `@` leaves out; nil while there is none.
    var sessionId: String? { get }

    /// What can be chosen, attached and run is known.
    var loaded: Bool { get }
    /// The computer has been out of reach for longer than a moment.
    var struggling: Bool { get }
    var busy: Bool { get }
    /// The message is on its way and nothing can change until it has gone.
    var sending: Bool { get }
    var canSend: Bool { get }
    /// Sending is taken, and waits for the connection.
    var sendWaits: Bool { get }
    var canSteer: Bool { get }
    var canQueue: Bool { get }
    var canAttach: Bool { get }
    var canChoose: Bool { get }
    var canCommand: Bool { get }
    var canInterrupt: Bool { get }

    func removeQuote(at index: Int)
    func loadCommands() async
    func send(_ wish: RemoteSessionModel.Delivery) async
    func interrupt() async
}

extension RemoteComposing {
    var sending: Bool { false }

    func send() async { await send(.auto) }

    /// Commands the draft's `/…` could be, while it is still only the command's name.
    func suggestions(for text: String) -> [RemoteCommand] {
        guard let slash = RemoteSlash(text), slash.commandLike, slash.rest.isEmpty else { return [] }
        return commands.filter { $0.matches(slash.command) }
    }
}
