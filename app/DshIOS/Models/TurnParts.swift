import Foundation

/// How the turn of a session is laid out: what the agent said stays out, in the order it said it,
/// and the steps it took between two things it said are one group that folds. The agent's words
/// often say what it did and why; folded away with the steps they were easy to miss.
/// Plain Foundation: `scripts/test-swift-units.sh` tests it.
enum TurnPart: Equatable {
    /// A block of the reply: words, a voice message, a picture.
    case said(Int)
    /// The steps (reasoning, tool calls) between two of those, by their places in the turn.
    case steps([Int])

    /// Where it begins in the turn: what it is known by while more steps join it.
    var first: Int {
        switch self {
        case .said(let index): index
        case .steps(let indices): indices[0]
        }
    }

    enum Role {
        case said, step
        /// Nothing to see (a text of blank lines between two calls): it does not part the steps.
        case blank
    }

    static func split(_ roles: [Role]) -> [TurnPart] {
        var parts: [TurnPart] = [], steps: [Int] = []
        func close() {
            if !steps.isEmpty { parts.append(.steps(steps)) }
            steps = []
        }
        for (index, role) in roles.enumerated() {
            switch role {
            case .blank: continue
            case .step: steps.append(index)
            case .said:
                close()
                parts.append(.said(index))
            }
        }
        close()
        return parts
    }

    /// Whether a group has a line of its own over its steps, which folds them. One step says what
    /// it was by itself. The turn's last group always has the line: it says what the turn is doing
    /// while it runs, and how it ended and how long it took once it is over.
    static func hasLine(steps: Int, last: Bool) -> Bool { last || steps > 1 }

    /// What a turn of so many parts costs to draw, in ordinary rows (`TimelineWindow`): steps and
    /// an answer are one, as they always were; a long turn is about one for each part.
    static func weight(parts: Int) -> Int { max(1, parts - 1) }

    /// Where drawing begins with the first `skip` parts left out: a long turn is drawn some parts
    /// at a time. Its end always shows.
    static func start(parts: Int, skip: Int) -> Int { max(0, min(skip, parts - 1)) }
}
