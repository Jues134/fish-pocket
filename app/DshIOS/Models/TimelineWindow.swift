import CoreGraphics

/// Where a conversation page is drawn from. Keep its identity as messages arrive at
/// either end: a reply must not evict a row, and fetching a page must not draw all of it.
struct TimelineWindow: Equatable {
    private(set) var session: String?
    private(set) var first: String?
    private var place = Start(row: 0)

    /// How much is drawn at a time, in ordinary rows. Only look at the rows in this part,
    /// even when the reader has fetched a lot of history.
    static let part = 16

    /// The first row drawn, and how much of the start of it is not: an agent's long turn says dozens
    /// of things on the way and takes steps between them, each about an ordinary row's work to draw.
    struct Start: Equatable {
        var row: Int
        var skip = 0

        /// Nothing read is left to draw.
        var isTop: Bool { row == 0 && skip == 0 }
    }

    /// What a row costs to draw, in ordinary rows, and whether it can be drawn from inside it.
    struct Size: Equatable {
        var weight = 1
        var cuts = false
    }

    static func back(from end: Start, size: (Int) -> Size) -> Start {
        // The rest of the row the last part began in.
        if end.skip > part + slack { return Start(row: end.row, skip: end.skip - part) }
        var at = Start(row: end.row), total = end.skip
        while at.row > 0, total < part {
            at.row -= 1
            let size = size(at.row), room = part - total
            if size.cuts, size.weight > room + slack {
                at.skip = size.weight - room
                break
            }
            total += size.weight
        }
        return at
    }

    /// A little over a part is drawn with it, not left for one of its own.
    private static let slack = part / 4

    func start(in ids: [String], session: String, size: (Int) -> Size) -> Start {
        guard session == self.session, let first else { return Self.back(from: Start(row: ids.count), size: size) }
        if let current = ids.firstIndex(of: first) { return Start(row: current, skip: place.skip) }
        // A bubble can be renamed, a Bot turn hidden, or a fresh snapshot shorter.
        let latest = Self.back(from: Start(row: ids.count), size: size)
        return place.row < latest.row ? Start(row: place.row) : latest
    }

    mutating func hold(_ start: Start, in ids: [String], session: String) {
        guard ids.indices.contains(start.row) else { return }
        self.session = session
        first = ids[start.row]
        place = start
    }

    /// Still drawn from there: nothing moved it while a part above was made ready.
    func isAt(_ start: Start, in ids: [String], session: String) -> Bool {
        session == self.session && ids.indices.contains(start.row) && first == ids[start.row] && place.skip == start.skip
    }

    /// A jump can reveal an earlier row, never discard one already on screen.
    mutating func reveal(through id: String, in ids: [String], session: String, size: (Int) -> Size) {
        guard session == self.session, let first, let target = ids.firstIndex(of: id) else { return }
        let current = ids.firstIndex(of: first) ?? place.row
        guard target < current || (target == current && place.skip > 0) else { return }
        // Include a part above the destination, or landing on the top trigger immediately
        // prepends rows during the jump (iOS 17).
        hold(Self.back(from: Start(row: target), size: size), in: ids, session: session)
    }

    /// Where the reader was when a fold replaced the page. A group round can be several
    /// screens tall and its replies wrap differently on the two displays.
    struct Place {
        let window: TimelineWindow
        let row: String
        let fraction: CGFloat

        /// `spacing`: between the rows, as they were laid out.
        init?(window: TimelineWindow, frames: [String: CGRect], center: CGFloat, spacing: CGFloat) {
            // Share the gap equally when the center falls between rows.
            let halfGap = spacing / 2
            guard let (id, frame) = frames.first(where: {
                $0.value.height > 0 && center >= $0.value.minY - halfGap && center < $0.value.maxY + halfGap
            }) else { return nil }
            self.window = window
            row = id
            fraction = min(1, max(0, (center - frame.minY) / frame.height))
        }

        func center(in frame: CGRect) -> CGFloat { frame.minY + frame.height * fraction }
    }
}
