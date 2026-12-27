import SwiftUI
import UIKit

/// How the text of a conversation is set: a reply, the user's bubbles, and the text views that stand
/// in for them (`RenderedText`, `InlineSelection`, 「选择文本」). All of it from here, so that no passage
/// is set in two ways and nothing moves when its text is picked. Every space is a share of the
/// text's own size, and grows with it, in whole points: at a fraction `Text` and the text view that
/// takes its place while picking round to different pixels, and the lines stir as it does.
@MainActor
struct ReadingType {
    /// A line of running text, over the size of the text. Chinese fills its square, with neither word
    /// spaces nor short letters to let the light in: at the 1.4 that suits English its lines run together.
    private static let leading: CGFloat = 1.7
    /// Large headings and code: shorter lines, which need less.
    private static let tight: CGFloat = 1.5

    /// The text's own size.
    let size: CGFloat
    /// What goes between the lines of running text.
    let lineSpacing: CGFloat
    private let spacings: [UIFont.TextStyle: CGFloat]
    private let codeSpacings: [UIFont.TextStyle: CGFloat]

    /// Between the lines of text in this style.
    func lineSpacing(_ style: UIFont.TextStyle) -> CGFloat { spacings[style] ?? lineSpacing }

    /// Between the lines of code in this style.
    func codeSpacing(_ style: UIFont.TextStyle) -> CGFloat { codeSpacings[style] ?? lineSpacing }

    /// Whether a passage may be too tall for a `TextRenderer` (`setAsPicked`): what one draws is a single
    /// picture, and one taller than the GPU takes (16,384 pixels, about 190 lines on a phone) isn't drawn at
    /// all: the page is blank there. Plain `Text` is drawn in pieces, however tall. By a guess at its
    /// lines, well short of the limit: a passage wrongly called tall only sets its lines a little otherwise.
    func isTall(_ text: String, _ style: UIFont.TextStyle) -> Bool {
        let breaks = text.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        // About 48 letters or 16 Chinese characters to a line at the usual size, fewer at a larger one.
        let lines = CGFloat(breaks) + CGFloat(text.utf8.count) * size / 816
        return lines * (size + lineSpacing(style)) > 2500
    }

    /// Between the items of a list: clear of the space between lines, short of that between paragraphs.
    /// (`Text` puts line spacing between its own lines only, so a space around text has it added.)
    var itemSpacing: CGFloat { (size * 0.5).rounded() + lineSpacing }

    /// How far each step of a list is set in: under the words of the item above.
    var listIndent: CGFloat { size.rounded() }
    var markSpacing: CGFloat { (size * 0.45).rounded() }

    /// From the bar beside a quote to its words.
    var quoteIndent: CGFloat { (size * 0.7).rounded() }

    /// Between a table's columns and its rows, and from its edges.
    var columnSpacing: CGFloat { (size * 1.2).rounded() }
    var tableRowSpacing: CGFloat { (size * 0.65).rounded() }
    var tableInset: CGFloat { (size * 0.75).rounded() }

    /// Between the blocks of a reply. A heading stands apart from what is over it and close to what it heads.
    func gap(_ above: MarkdownBlock, _ below: MarkdownBlock) -> CGFloat {
        let share: CGFloat = switch (above, below) {
        case (_, .heading(let level, _)): level <= 2 ? 1.75 : 1.25
        case (.heading(let level, _), _): level <= 2 ? 0.6 : 0.25
        case (.rule, _), (_, .rule): 1.5
        // One list, its items written with blank lines between them.
        case (.list, .list): 0.5
        default: 1
        }
        // Half a line's spacing for each side that is text: against a code block or a table there is one.
        return (size * share + CGFloat((above.isText ? 1 : 0) + (below.isText ? 1 : 0)) * lineSpacing / 2).rounded()
    }

    /// Between paragraphs: a reply's words said one step after another.
    var paragraphSpacing: CGFloat { size.rounded() + lineSpacing }

    /// Between the rows of a timeline: more than between two paragraphs of one reply.
    var rowSpacing: CGFloat { (size * 1.65).rounded() }

    private static var made: [DynamicTypeSize: ReadingType] = [:]

    /// At this text size. Kept: every block of every reply asks.
    static func at(_ dynamicType: DynamicTypeSize) -> ReadingType {
        if let kept = made[dynamicType] { return kept }
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicType))
        func font(_ style: UIFont.TextStyle) -> UIFont { .preferredFont(forTextStyle: style, compatibleWith: traits) }
        func spacing(_ font: UIFont, _ leading: CGFloat) -> CGFloat { max(0, (font.pointSize * leading - font.lineHeight).rounded()) }
        let type = ReadingType(
            size: font(.body).pointSize, lineSpacing: spacing(font(.body), leading),
            spacings: [.title2: spacing(font(.title2), tight), .title3: spacing(font(.title3), tight),
                       .headline: spacing(font(.headline), leading), .callout: spacing(font(.callout), tight)],
            codeSpacings: Dictionary(uniqueKeysWithValues: [.subheadline, .footnote].map { style in
                (style, spacing(.monospacedSystemFont(ofSize: font(style).pointSize, weight: .regular), tight))
            })
        )
        made[dynamicType] = type
        return type
    }

    /// At the size set on this phone, for text set by UIKit.
    static var current: ReadingType {
        at(DynamicTypeSize(UIApplication.shared.preferredContentSizeCategory) ?? .large)
    }
}

extension MarkdownBlock {
    /// Lines of text, not a box or a picture.
    var isText: Bool {
        switch self {
        case .heading, .paragraph, .list, .quote: true
        case .code, .table, .rule, .math, .image: false
        }
    }
}

extension View {
    /// The words of a message of the user's, in its bubble (`userBubble`): set as a reply is.
    func bubbleText() -> some View { modifier(BubbleText()) }
}

private struct BubbleText: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        content
            .font(.body)
            .lineSpacing(ReadingType.at(dynamicTypeSize).lineSpacing)
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .userBubble()
    }
}
