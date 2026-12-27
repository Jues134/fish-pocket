// Run with scripts/test-swift-units.sh.
import CoreGraphics

@main
enum TimelineWindowTests {
    static func main() {
        var window = TimelineWindow()
        let ids = (0..<60).map(String.init)
        func start(_ rows: [String], _ session: String = "chat") -> Int {
            let start = window.start(in: rows, session: session) { _ in .init() }
            precondition(start.skip == 0)
            return start.row
        }
        func hold(_ row: Int, _ rows: [String], _ session: String) { window.hold(.init(row: row), in: rows, session: session) }
        func reveal(_ id: String, _ rows: [String], _ session: String) { window.reveal(through: id, in: rows, session: session) { _ in .init() } }

        precondition(start([]) == 0)
        precondition(start(["one"]) == 0)
        precondition(start(ids) == 44)
        // Group rounds alternate one prompt and four members' replies.
        precondition(window.start(in: ids, session: "group") { .init(weight: $0.isMultiple(of: 2) ? 1 : 4) } == .init(row: 53))

        hold(start(ids), ids, "chat")
        let longer = ids + ["new message", "reply"]
        precondition(start(longer) == 44, "new replies must not evict rows")
        for expected in [28, 12, 0] {
            let previous = TimelineWindow.back(from: .init(row: start(longer))) { _ in .init() }
            precondition(previous == .init(row: expected))
            hold(previous.row, longer, "chat")
        }
        let older = (-50..<0).map(String.init) + longer
        precondition(start(older) == 50, "fetching a page must not render the whole page")
        reveal("-18", older, "chat")
        precondition(start(older) == 16, "leave a part above a jump across the page boundary")
        reveal("43", older, "chat")
        reveal("missing", older, "chat")
        precondition(start(older) == 16, "jumping down must not remove earlier rows")
        reveal("-42", older, "chat")
        precondition(start(older) == 0, "a jump close to the beginning includes the first row")

        // On Duo the page itself is replaced. Keep the part of a tall round being read
        // even when the wider page shifts the round up and makes it shorter.
        let frames = ["-42": CGRect(x: 0, y: 800, width: 320, height: 1200),
                      "-41": CGRect(x: 0, y: 2020, width: 320, height: 60)]
        let place = TimelineWindow.Place(window: window, frames: frames, center: 1700, spacing: 20)!
        precondition(place.window.first == "-50" && place.row == "-42")
        precondition(place.center(in: CGRect(x: 0, y: 400, width: 500, height: 800)) == 1000)
        precondition(TimelineWindow.Place(window: window, frames: frames, center: 2009, spacing: 20)?.fraction == 1)
        precondition(TimelineWindow.Place(window: window, frames: frames, center: 2010, spacing: 20)?.fraction == 0)
        precondition(TimelineWindow.Place(window: window, frames: frames, center: 200, spacing: 20) == nil)

        precondition(start(ids, "other") == 44, "same row ids in another conversation")
        hold(44, ids, "other")
        reveal("2", ids, "chat")
        precondition(start(ids, "other") == 44, "late jump from the previous conversation")
        precondition(start(Array(ids.prefix(20)), "other") == 4, "shorter snapshot")
        hold(0, ["bubble"], "new")
        precondition(start(ids, "new") == 0, "the first bubble changed its id")

        // An agent's long turns: each thing said counts, and one is drawn from inside it.
        let turns = ["ask", "short", "ask again", "long"]
        let sizes: [TimelineWindow.Size] = [.init(), .init(weight: 5, cuts: true), .init(), .init(weight: 40, cuts: true)]
        var long = TimelineWindow()
        var at = long.start(in: turns, session: "agent") { sizes[$0] }
        precondition(at == .init(row: 3, skip: 24), "the latest part of the turn, not all of it")
        long.hold(at, in: turns, session: "agent")
        precondition(long.start(in: turns + ["next"], session: "agent") { ($0 < 4 ? sizes[$0] : .init()) } == at, "a reply evicts nothing")
        var drawn = [at]
        while !at.isTop {
            let above = TimelineWindow.back(from: at) { sizes[$0] }
            precondition(long.isAt(at, in: turns, session: "agent") && !long.isAt(above, in: turns, session: "agent"))
            long.hold(above, in: turns, session: "agent")
            at = long.start(in: turns, session: "agent") { sizes[$0] }
            precondition(at == above)
            drawn.append(at)
        }
        precondition(drawn == [.init(row: 3, skip: 24), .init(row: 3, skip: 8), .init(row: 0)])
        // A little over a part comes whole; a round of a group is not cut.
        precondition(TimelineWindow.back(from: .init(row: 1)) { _ in .init(weight: 20, cuts: true) } == .init(row: 0))
        precondition(TimelineWindow.back(from: .init(row: 1)) { _ in .init(weight: 21, cuts: true) } == .init(row: 0, skip: 5))
        precondition(TimelineWindow.back(from: .init(row: 1)) { _ in .init(weight: 40) } == .init(row: 0))
        // A jump to the turn that is drawn in part shows its beginning.
        long = TimelineWindow()
        long.hold(.init(row: 3, skip: 24), in: turns, session: "agent")
        long.reveal(through: "long", in: turns, session: "agent") { sizes[$0] }
        precondition(long.start(in: turns, session: "agent") { sizes[$0] } == .init(row: 0))
        print("ok   timeline opens, grows, pages, jumps and switches sessions")
    }
}
