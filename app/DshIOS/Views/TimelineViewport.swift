import SwiftUI

/// A page opens with the latest part of its timeline (#385). Only the list observes the
/// boundary. Kept here so a jump in the parent can reveal its destination before scrolling.
@MainActor @Observable
final class TimelineViewport {
    var window = TimelineWindow()
    /// The rows drawn are shorter than the page: there is nothing to scroll, so no place to keep,
    /// and the trigger at the top is in view without the reader going up to it.
    @ObservationIgnored var short = false
    /// When the conversation's rows were first drawn here.
    @ObservationIgnored private var openedAt: CFTimeInterval = 0
    /// The scroll view the timeline is in (`ScrollViewFinder`), to keep the reader's place.
    @ObservationIgnored weak var scrollView: UIScrollView?
    @ObservationIgnored private var sizeWatch: NSKeyValueObservation?
    /// Only on Duo. Frames are relative to the content, so scrolling does not rewrite them.
    /// Take the row under the center when scrolling stops, or at the fold if still moving.
    @ObservationIgnored var frames: [String: CGRect] = [:]
    @ObservationIgnored var restoring: TimelineWindow.Place?
    @ObservationIgnored var rested: TimelineWindow.Place?

    var readingPlace: TimelineWindow.Place? {
        guard let scroll = scrollView, !atEnd else { return nil }
        let center = scroll.bounds.inset(by: scroll.adjustedContentInset).midY
        return TimelineWindow.Place(window: window, frames: frames, center: center, spacing: ReadingType.current.rowSpacing)
    }

    func restorePlace() {
        guard let place = restoring ?? rested else { return }
        defer { restoring = nil }
        guard let scroll = scrollView, let frame = frames[place.row],
              !scroll.isTracking, !scroll.isDecelerating else { return }
        rested = place
        if restoring != nil { openedAt = CACurrentMediaTime() }
        let inset = scroll.adjustedContentInset
        let delta = place.center(in: frame) - scroll.bounds.inset(by: inset).midY
        let end = scroll.contentSize.height + inset.bottom - scroll.bounds.height
        scroll.contentOffset.y = max(-inset.top, min(end, scroll.contentOffset.y + delta))
    }

    /// The scroll view is at the end of the timeline, as `BottomFollow` counts it.
    var atEnd: Bool {
        guard let scroll = scrollView else { return false }
        let distance = scroll.contentSize.height + scroll.adjustedContentInset.bottom - (scroll.contentOffset.y + scroll.bounds.height)
        return distance <= BottomFollow.threshold
    }

    /// Rows drawn above the reader leave what is on screen where it is: as they grow the timeline,
    /// the scroll view moves on by as much. Done in UIKit as the new height is set, before the
    /// frame is drawn, and whether a finger is on the timeline or not: scrolling to the row
    /// afterwards (`TimelineScroll.keep`) came a frame late and did not hold while the reader was
    /// dragging, and the page showed the new rows' top. Moved by the growth, not to a place: a
    /// fling going on goes on. Once: the watch is ended at the first growth, not left to run on
    /// and hold the place against the reader's own scrolling (it was, for a second, through
    /// every layout, and a fling stopped dead at each part).
    func addAbove(_ change: () -> Void) {
        guard !short, let scroll = scrollView else { return change() }
        endWatch()
        let height = scroll.contentSize.height
        let watch = scroll.observe(\.contentSize, options: [.new]) { [weak self] scroll, _ in
            MainActor.assumeIsolated {
                let grown = scroll.contentSize.height - height
                guard grown > 0 else { return }
                self?.endWatch()
                scroll.contentOffset.y += grown
            }
        }
        sizeWatch = watch
        change()
        Task { @MainActor [weak self, weak watch] in
            // Nothing grew (the part was already drawn): no later change is taken for it.
            try? await Task.sleep(for: .seconds(1))
            if let self, let watch, self.sizeWatch === watch { self.endWatch() }
        }
    }

    private func endWatch() {
        sizeWatch?.invalidate()
        sizeWatch = nil
    }

    /// The timeline has been on screen long enough for its first layout to have settled at the end.
    var settled: Bool { restoring == nil && window.session != nil && CACurrentMediaTime() - openedAt > 0.6 }

    func hold(_ start: TimelineWindow.Start, in ids: [String], session: String) {
        if window.session != session {
            endWatch()
            openedAt = CACurrentMediaTime()
        }
        window.hold(start, in: ids, session: session)
    }
}

/// Older messages arrive by themselves as the top of the timeline comes near (C-11), a spinner
/// meanwhile: the rows loaded but not drawn yet (`TimelineWindow`), then the session's older
/// pages. Within two screens above the visible part: drawn there, they are in place before the reader
/// gets to them. Not `onAppear`: this stack is not lazy, so that fires on the first layout
/// wherever the reader is, and every page loaded would load the next.
struct LoadOlderTrigger: View {
    let session: String
    /// The first row read, drawn or not.
    let oldest: String?
    let viewport: TimelineViewport
    /// Where drawing begins, under this: the row, and how much of it is left out.
    let drawn: [String]
    let load: () async -> Void
    @Environment(\.timelineScroll) private var scroll
    @State private var near = false

    var body: some View {
        ProgressView()
            .controlSize(.small)
            .frame(maxWidth: .infinity, minHeight: 36)
            // Two screens ahead: a fling covers one before the part above is drawn, and would stop at
            // the top of the rows drawn.
            .onGeometryChange(for: Bool.self) { proxy in
                proxy.frame(in: .global).maxY > scroll.top - 2 * (proxy.bounds(of: .scrollView)?.height ?? 0)
            } action: { near = $0 }
            // Again for each part and page: one that leaves the top near needs the next.
            .task(id: near ? [session, oldest ?? ""] + drawn : nil) {
                guard near else { return }
                // A moment first, for where this is now: the part just drawn above has moved it up,
                // and `near` is still what it was before (drawn at once, every part was drawn in
                // turn as a group opened). Longer while the page opens: the first layout has this
                // near until the bottom anchor takes hold. Not that long later: a fling would reach
                // the top of the rows drawn before the next part.
                try? await Task.sleep(for: .milliseconds(viewport.settled ? 80 : 300))
                guard !Task.isCancelled, near else { return }
                await load()
            }
            .accessibilityLabel("正在加载更早的消息")
    }
}

/// How much of the page the rows drawn fill.
struct TimelineFill: Equatable {
    var height: CGFloat
    var room: CGFloat
}

/// Finds the scroll view a timeline is in, for `TimelineViewport.addAbove`.
struct ScrollViewFinder: UIViewRepresentable {
    let viewport: TimelineViewport

    func makeUIView(context: Context) -> Finder {
        let view = Finder()
        view.isUserInteractionEnabled = false
        view.target = viewport
        return view
    }

    func updateUIView(_ view: Finder, context: Context) {
        view.target = viewport
        view.find()
    }

    final class Finder: UIView {
        weak var target: TimelineViewport?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            find()
        }

        func find() {
            var view = superview
            while let current = view {
                if let scroll = current as? UIScrollView {
                    target?.scrollView = scroll
                    return
                }
                view = current.superview
            }
        }
    }
}
