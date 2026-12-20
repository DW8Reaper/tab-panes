import CoreGraphics

/// Which of a pane's tabs its header draws, and how wide.
///
/// Tabs share the header equally, shrinking from the maximum width to the minimum. Once
/// even minimum-width tabs do not fit, a run of them is drawn and the rest are behind an
/// overflow button **at the end they are hidden past**. One button for both ends was
/// tried: on the last tab it sat at the right, listing tabs that were to the left.
/// **Every tab is in one or the other**: a window with neither looks
/// like the app lost it.
///
/// How many fit is *counted*, and the width follows from the count. The header used to
/// compute a width that filled it exactly and then test each tab's far edge against the
/// limit, and rounding alone put the last one a hair past it — the newest window had no
/// tab at 13, 14, 15 or 21 tabs on a 1728 pt display.
public struct TabStrip: Equatable, Sendable {
    public struct Metrics: Sendable {
        public let minimumTabWidth: CGFloat
        public let maximumTabWidth: CGFloat
        public let spacing: CGFloat
        /// One overflow button, taken out of the row only where there is one.
        public let overflowWidth: CGFloat

        public init(minimumTabWidth: CGFloat, maximumTabWidth: CGFloat, spacing: CGFloat, overflowWidth: CGFloat) {
            self.minimumTabWidth = minimumTabWidth
            self.maximumTabWidth = maximumTabWidth
            self.spacing = spacing
            self.overflowWidth = overflowWidth
        }

        /// How many minimum-width tabs fit. The hundredth of a point is for a row that
        /// fits exactly, which rounding must not turn into one that does not.
        fileprivate func capacity(in width: CGFloat, minimum: CGFloat) -> Int {
            max(0, Int(((width + spacing + 0.01) / (minimum + spacing)).rounded(.down)))
        }

        fileprivate func tabWidth(count: Int, in width: CGFloat) -> CGFloat {
            guard count > 0 else { return 0 }
            return min(maximumTabWidth, (width - spacing * CGFloat(count - 1)) / CGFloat(count))
        }
    }

    /// The drawn tabs, as a range of the pane's own order. Always consecutive, so the
    /// order on screen is the order the keyboard walks.
    public let visible: Range<Int>
    public let tabWidth: CGFloat
    public let hiddenBefore: Int
    /// Also every tab of a header too narrow to draw one: a single button stands for all.
    public let hiddenAfter: Int
    /// False only in a header too narrow for a button.
    public let hasRoomForButtons: Bool

    /// - Parameters:
    ///   - active: the pane's active tab, which is always drawn if any tab is.
    ///   - previousStart: where the strip was last scrolled to. It moves from there only
    ///     as far as `active` needs, so clicking a drawn tab never shifts the row under
    ///     the pointer.
    public init(count: Int, active: Int?, available: CGFloat, previousStart: Int, metrics: Metrics) {
        let button = metrics.overflowWidth + metrics.spacing
        let besideOne = available - button
        let besideTwo = besideOne - button
        // A single tab goes below the user's minimum rather than disappear from a narrow
        // pane, down to the smallest width the setting itself allows.
        let minimum = min(
            metrics.minimumTabWidth,
            max(LayoutMetrics.tabWidthRange.lowerBound, besideTwo)
        )
        hasRoomForButtons = available >= metrics.overflowWidth

        if count <= metrics.capacity(in: available, minimum: minimum) {
            visible = 0..<count
            tabWidth = metrics.tabWidth(count: count, in: available)
            hiddenBefore = 0
            hiddenAfter = 0
            return
        }
        // Scrolled to either end there is one button; anywhere between, two.
        let atAnEnd = min(metrics.capacity(in: besideOne, minimum: minimum), count - 1)
        let between = min(metrics.capacity(in: besideTwo, minimum: minimum), atAnEnd)
        guard between > 0 else {
            visible = 0..<0
            tabWidth = 0
            hiddenBefore = 0
            hiddenAfter = count
            return
        }

        func drawn(from start: Int) -> Range<Int> {
            // An end is taken as soon as it shows everything the middle would have: its
            // missing button's room goes to a tab rather than to hiding one. The far end
            // first: with few tabs over, it starts where the near one would also do, and
            // a strip already there has to stay there.
            if start >= count - atAnEnd { return (count - atAnEnd)..<count }
            if start + between <= atAnEnd { return 0..<atAnEnd }
            return start..<(start + between)
        }
        var run = drawn(from: max(0, previousStart))
        if let active, !run.contains(active) {
            run = drawn(from: active < run.lowerBound ? active : active - between + 1)
        }
        visible = run
        hiddenBefore = run.lowerBound
        hiddenAfter = count - run.upperBound
        tabWidth = metrics.tabWidth(
            count: run.count,
            in: hiddenBefore > 0 && hiddenAfter > 0 ? besideTwo : besideOne
        )
    }
}
