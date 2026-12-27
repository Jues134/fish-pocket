import Foundation

@main
struct TurnPartsTests {
    static func main() {
        // Words stay where they were said; the steps between them are one group each.
        expect(TurnPart.split([.said, .step, .step, .said, .step, .said]),
               [.said(0), .steps([1, 2]), .said(3), .steps([4]), .said(5)], "words part the steps")
        // A turn of steps and one answer is what it was: one group, then the answer.
        expect(TurnPart.split([.step, .step, .said, .said]), [.steps([0, 1]), .said(2), .said(3)], "one group, then the answer")
        // Blank text between two calls neither shows nor parts them.
        expect(TurnPart.split([.step, .blank, .step, .blank]), [.steps([0, 2])], "blank text")
        expect(TurnPart.split([.blank]), [], "nothing to show")
        expect(TurnPart.split([]), [], "an empty turn")
        // Stopped at a step: the group is the end of the turn.
        expect(TurnPart.split([.said, .step]), [.said(0), .steps([1])], "ends on a step")

        expect(TurnPart.hasLine(steps: 1, last: false), false, "one step says itself")
        expect(TurnPart.hasLine(steps: 2, last: false), true, "two fold")
        expect(TurnPart.hasLine(steps: 1, last: true), true, "the last carries how the turn ended")

        expect([0, 1, 2, 3, 80].map(TurnPart.weight(parts:)), [1, 1, 1, 2, 79], "weight")
        // A long turn drawn from inside it; its end always shows.
        expect([0, 3, 7, 9].map { TurnPart.start(parts: 8, skip: $0) }, [0, 3, 7, 7], "drawn from inside")
        expect(TurnPart.start(parts: 0, skip: 4), 0, "an empty turn has no inside")
        print("TurnPartsTests passed")
    }

    static func expect<T: Equatable>(_ value: T, _ wanted: T, _ what: String) {
        guard value == wanted else { print("FAILED \(what): \(value), wanted \(wanted)"); exit(1) }
    }
}
