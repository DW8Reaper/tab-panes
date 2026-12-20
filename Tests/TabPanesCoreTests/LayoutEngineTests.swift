import CoreGraphics
import Testing
@testable import TabPanesCore

/// A 1920×1080 display with a 25pt menu bar, expressed in AX coordinates
/// (top-left origin, y down) as the engine expects.
private let display = CGRect(x: 0, y: 25, width: 1920, height: 1055)
/// No outer padding and no *configured* gap. Two or more columns still get
/// `minimumDividerGap` between them — the floor that gives the divider somewhere
/// to live — so the multi-column expectations below account for `gap`, and are
/// written in terms of it rather than of whatever it happens to be today.
private let noPadding = LayoutMetrics(tabBarHeight: 28, columnGap: 0, outerPadding: 0)
private let gap = LayoutEngine.minimumDividerGap

@Suite("LayoutEngine")
struct LayoutEngineTests {
    @Test("one column fills the usable area")
    func singleColumn() {
        let result = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 1, metrics: noPadding))
        #expect(result.panes.count == 1)
        #expect(result.panes[0].rect == display)
        #expect(result.panes[0].tabBarRect == CGRect(x: 0, y: 25, width: 1920, height: 28))
        // The window sits *below* the tab bar: AX y grows downwards.
        #expect(result.panes[0].windowFrame == CGRect(x: 0, y: 53, width: 1920, height: 1027))
    }

    @Test("two equal columns tile the width exactly")
    func twoColumns() {
        let result = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 2, metrics: noPadding))
        let half = ((display.width - gap) / 2).rounded()
        #expect(result.panes.map(\.rect.width) == [half, display.width - half - gap])
        #expect(result.panes[0].rect.minX == 0)
        #expect(result.panes[1].rect.minX == half + gap)
        #expect(result.panes.last!.rect.maxX == display.maxX)
    }

    @Test("three columns absorb rounding remainder in the last column")
    func threeColumns() {
        let odd = CGRect(x: 0, y: 0, width: 1001, height: 800)
        let result = LayoutEngine.compute(LayoutInput(visibleFrame: odd, columnCount: 3, metrics: noPadding))
        #expect(result.panes.count == 3)
        // Exactly one gap between neighbours, no overlaps, and the tiling is
        // exact despite (1001 − 24) / 3.
        #expect(result.panes[0].rect.maxX + gap == result.panes[1].rect.minX)
        #expect(result.panes[1].rect.maxX + gap == result.panes[2].rect.minX)
        #expect(result.panes.last!.rect.maxX == odd.maxX)
        #expect(result.panes.reduce(0) { $0 + $1.rect.width } == odd.width - gap * 2)
    }

    @Test("gaps and outer padding are honoured")
    func gapsAndPadding() {
        // 4 is below the divider floor, so the floor is what actually gets used.
        let metrics = LayoutMetrics(tabBarHeight: 30, columnGap: 4, outerPadding: 6)
        let result = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 2, metrics: metrics))
        #expect(result.panes[0].rect.minX == 6)
        #expect(result.panes[0].rect.maxX + gap == result.panes[1].rect.minX)
        #expect(result.panes[1].rect.maxX == display.maxX - 6)
        #expect(result.panes[0].rect.minY == display.minY + 6)
        #expect(result.panes[0].windowFrame.minY == display.minY + 6 + 30)

        // A configured gap above the floor is used as-is.
        let wide = LayoutMetrics(tabBarHeight: 30, columnGap: 24, outerPadding: 6)
        let spaced = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 2, metrics: wide))
        #expect(spaced.panes[0].rect.maxX + 24 == spaced.panes[1].rect.minX)
    }

    @Test("the minimum divider gap applies to 2 and 3 columns but not to 1")
    func minimumDividerGapFloor() {
        // One column has no divider, so nothing is reserved and it fills the
        // usable width exactly.
        let single = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 1, metrics: noPadding))
        #expect(single.panes[0].rect.width == display.width)
        #expect(single.dividers.isEmpty)

        for count in 2...3 {
            let result = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: count, metrics: noPadding))
            for (left, right) in zip(result.panes, result.panes.dropFirst()) {
                #expect(right.rect.minX - left.rect.maxX == gap)
            }
        }
    }

    @Test("there is one divider per adjacent pair, filling the gap at full height")
    func dividerRects() {
        let metrics = LayoutMetrics(tabBarHeight: 28, columnGap: 0, outerPadding: 8)
        let usable = LayoutEngine.usableArea(display, metrics: metrics)
        let result = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 3, metrics: metrics))

        #expect(result.dividers.map(\.index) == [0, 1])
        for divider in result.dividers {
            #expect(divider.axis == .horizontal)
            // The root split, so an empty path and the whole usable area.
            #expect(divider.path == [])
            #expect(divider.nodeRect == usable)
            // Exactly the gap, so the grab band can never sit over a window.
            #expect(divider.rect.minX == result.panes[divider.index].rect.maxX)
            #expect(divider.rect.maxX == result.panes[divider.index + 1].rect.minX)
            #expect(divider.rect.width == gap)
            #expect(divider.rect.minY == usable.minY)
            #expect(divider.rect.height == usable.height)
        }
    }

    // MARK: - Recursive tiling

    /// `a | (b over c)` — one column beside a column split into two rows. Enough
    /// nesting to prove every rule at depth without being unreadable.
    private func nested(
        metrics: LayoutMetrics,
        rootFractions: [Double] = [],
        rowFractions: [Double] = []
    ) -> (result: LayoutResult, a: PaneID, b: PaneID, c: PaneID) {
        let a = PaneID("a"), b = PaneID("b"), c = PaneID("c")
        let result = LayoutEngine.compute(LayoutInput(
            visibleFrame: display,
            tree: .split(
                axis: .horizontal,
                fractions: LayoutEngine.normalizedFractions(rootFractions, count: 2),
                children: [
                    .leaf(a),
                    .split(
                        axis: .vertical,
                        fractions: LayoutEngine.normalizedFractions(rowFractions, count: 2),
                        children: [.leaf(b), .leaf(c)]
                    ),
                ]
            ),
            metrics: metrics
        ))
        return (result, a, b, c)
    }

    @Test("a nested tree tiles without overlap, and the rows fill only their column")
    func recursiveTiling() {
        let (result, a, b, c) = nested(metrics: noPadding)
        let usable = LayoutEngine.usableArea(display, metrics: noPadding)
        let left = result.pane(a)!, top = result.pane(b)!, bottom = result.pane(c)!

        // Panes come back in reading order.
        #expect(result.panes.map(\.paneID) == [a, b, c])

        // The two rows divide the *right column's* box only — they share its x
        // range exactly and never reach into the left column.
        #expect(top.rect.minX == bottom.rect.minX)
        #expect(top.rect.width == bottom.rect.width)
        #expect(top.rect.minX == left.rect.maxX + gap)
        #expect(top.rect.maxX == usable.maxX)
        #expect(left.rect.height == usable.height)

        // They tile that column's height exactly: one gap between them, no overlap,
        // and the pair spans the full height.
        #expect(bottom.rect.minY - top.rect.maxY == gap)
        #expect(top.rect.minY == usable.minY)
        #expect(bottom.rect.maxY == usable.maxY)
        #expect(top.rect.height + bottom.rect.height == usable.height - gap)

        // No two panes overlap at all.
        for (first, second) in [(left, top), (left, bottom), (top, bottom)] {
            #expect(first.rect.intersection(second.rect).isEmpty)
        }
    }

    @Test("every pane's windows sit below that pane's own tab bar")
    func headerPerLeaf() {
        let metrics = LayoutMetrics(tabBarHeight: 30, columnGap: 0, outerPadding: 8, headerBottomSpacing: 4)
        let (result, _, b, c) = nested(metrics: metrics)
        for pane in result.panes {
            #expect(pane.tabBarRect.minY == pane.rect.minY)
            #expect(pane.tabBarRect.height == 30)
            #expect(pane.tabBarRect.width == pane.rect.width)
            #expect(pane.windowFrame.minY == pane.tabBarRect.maxY + 4)
            #expect(pane.windowFrame.maxY == pane.rect.maxY)
        }
        // The lower row gets a header of its own, part way down the column — the
        // whole difference from one header per column.
        #expect(result.pane(c)!.tabBarRect.minY > result.pane(b)!.windowFrame.minY)
    }

    @Test("fractions are honoured at depth, independently per node")
    func nestedFractions() {
        let (result, a, b, c) = nested(
            metrics: noPadding, rootFractions: [0.75, 0.25], rowFractions: [0.3, 0.7]
        )
        let usable = LayoutEngine.usableArea(display, metrics: noPadding)
        // (the width less one gap) × 0.75, rounded.
        #expect(result.pane(a)!.rect.width == ((usable.width - gap) * 0.75).rounded())
        // The rows split their column's height 30/70 — the root's fractions have no
        // say over it.
        let pool = usable.height - gap
        #expect(abs(result.pane(b)!.rect.height - pool * 0.3) <= 1)
        #expect(abs(result.pane(c)!.rect.height - pool * 0.7) <= 1)
    }

    @Test("there is one divider per adjacent sibling pair at every level")
    func nestedDividers() {
        let (result, a, b, c) = nested(metrics: noPadding)
        #expect(result.dividers.count == 2)

        // The nested split's divider is emitted while tiling that child, so it comes
        // first; both carry the axis and the path of the node they belong to.
        let row = result.dividers.first { $0.axis == .vertical }!
        let column = result.dividers.first { $0.axis == .horizontal }!
        #expect(column.path == [])
        #expect(row.path == [1])

        // A row divider fills the gap across its column's width — the same "the band
        // is exactly the gap" guarantee, on the other axis.
        #expect(row.rect.minY == result.pane(b)!.rect.maxY)
        #expect(row.rect.maxY == result.pane(c)!.rect.minY)
        #expect(row.rect.height == gap)
        #expect(row.rect.minX == result.pane(b)!.rect.minX)
        #expect(row.rect.width == result.pane(b)!.rect.width)

        // And it subdivides its own node's box, not the whole usable area — which is
        // what stops a nested drag from computing widths against the display.
        #expect(row.nodeRect == result.pane(b)!.rect.union(result.pane(c)!.rect))
        #expect(column.rect.minX == result.pane(a)!.rect.maxX)
        #expect(column.rect.width == gap)
    }

    @Test("dragging a row divider trades height, clamped the same way")
    func dragRowDivider() {
        let (result, _, b, c) = nested(metrics: noPadding)
        let divider = result.dividers.first { $0.axis == .vertical }!
        let node = divider.nodeRect

        // Drop it a quarter of the way down its column.
        let target = node.minY + node.height / 4
        let dropped = LayoutEngine.fractions(
            divider.fractions,
            afterDraggingDivider: 0,
            to: target,
            axis: .vertical,
            in: node,
            metrics: noPadding
        )
        #expect(dropped[0] < 0.5)
        #expect(abs(dropped.reduce(0, +) - 1) < 0.0001)

        // The layout that comes back agrees with where it was dropped.
        let (after, _, _, _) = nested(metrics: noPadding, rowFractions: dropped)
        #expect(abs(after.dividers.first { $0.axis == .vertical }!.rect.midY - target) <= 1)
        // And the column beside it is untouched: only this node's children traded.
        #expect(after.pane(b)!.rect.minX == result.pane(b)!.rect.minX)
        #expect(after.pane(c)!.rect.width == result.pane(c)!.rect.width)

        // Dragged off the top, it clamps rather than collapsing the upper row.
        let clamped = LayoutEngine.fractions(
            divider.fractions,
            afterDraggingDivider: 0,
            to: -5000,
            axis: .vertical,
            in: node,
            metrics: noPadding
        )
        #expect(abs(clamped[0] - LayoutEngine.minimumFraction) < 0.0001)

        // The preview range agrees with what the commit will accept, as on x.
        let range = LayoutEngine.dividerRange(
            divider.fractions, index: 0, axis: .vertical, in: node, metrics: noPadding
        )
        let bounds = try! #require(range)
        let atBound = LayoutEngine.fractions(
            divider.fractions, afterDraggingDivider: 0, to: bounds.lowerBound,
            axis: .vertical, in: node, metrics: noPadding
        )
        #expect(abs(atBound[0] - clamped[0]) < 0.0001)
    }

    @Test("the two header spacings are independent")
    func headerSpacings() {
        // Space above the header pushes the header down but not the windows past
        // it; space below the header separates it from the windows it labels.
        let metrics = LayoutMetrics(
            tabBarHeight: 30,
            columnGap: 0,
            outerPadding: 10,
            headerTopSpacing: 12,
            headerBottomSpacing: 6
        )
        let result = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 1, metrics: metrics))
        let column = result.panes[0]
        // 25 (menu bar) + 10 outer + 12 above the header
        #expect(column.tabBarRect.minY == 47)
        #expect(column.tabBarRect.height == 30)
        // header bottom (77) + 6 below it
        #expect(column.windowFrame.minY == 83)
        // Windows still run to the bottom of the usable area.
        #expect(column.windowFrame.maxY == column.rect.maxY)
        // The column itself is unchanged: drop zones still cover the whole thing.
        #expect(column.rect.minY == 35)
    }

    @Test("header spacings default to nothing, preserving the compact layout")
    func headerSpacingDefaults() {
        let result = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 1, metrics: noPadding))
        #expect(result.panes[0].tabBarRect.minY == result.panes[0].rect.minY)
        #expect(result.panes[0].windowFrame.minY == result.panes[0].tabBarRect.maxY)
    }

    @Test("header spacings larger than the display never invert a rect")
    func headerSpacingsClamped() {
        let metrics = LayoutMetrics(
            tabBarHeight: 400,
            columnGap: 0,
            outerPadding: 0,
            headerTopSpacing: 900,
            headerBottomSpacing: 900
        )
        let small = CGRect(x: 0, y: 0, width: 800, height: 300)
        let column = LayoutEngine.compute(LayoutInput(visibleFrame: small, columnCount: 1, metrics: metrics)).panes[0]
        #expect(column.tabBarRect.height >= 0)
        #expect(column.windowFrame.height >= 0)
        #expect(column.windowFrame.maxY <= column.rect.maxY + 0.001)
    }

    @Test("fractions widen one column at the expense of the other")
    func fractions() {
        let result = LayoutEngine.compute(LayoutInput(
            visibleFrame: display, columnCount: 2, fractions: [0.7, 0.3], metrics: noPadding
        ))
        // (the width less one gap) × 0.7, rounded; the second column takes the rest.
        let wider = ((display.width - gap) * 0.7).rounded()
        #expect(result.panes[0].rect.width == wider)
        #expect(result.panes[1].rect.width == display.width - wider - gap)
    }

    @Test("mismatched or degenerate fractions fall back to equal columns")
    func fractionNormalisation() {
        #expect(LayoutEngine.normalizedFractions([], count: 2) == [0.5, 0.5])
        #expect(LayoutEngine.normalizedFractions([0.9], count: 2) == [0.5, 0.5])
        #expect(LayoutEngine.normalizedFractions([0, 0], count: 2) == [0.5, 0.5])
        // Sums are renormalised rather than trusted.
        let normalised = LayoutEngine.normalizedFractions([2, 2], count: 2)
        #expect(normalised == [0.5, 0.5])
        // A column can never be clamped below the minimum.
        let clamped = LayoutEngine.normalizedFractions([0.99, 0.01], count: 2)
        #expect(clamped[1] >= LayoutEngine.minimumFraction * 0.9)
    }

    @Test("column count is clamped to 1…4")
    func columnCountClamping() {
        #expect(LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 0)).panes.count == 1)
        #expect(LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 9)).panes.count == 4)
    }

    @Test("the active window comes from the column model, not tab order")
    func activeWindowSelection() {
        let stacks = ColumnStacks(columnCount: 2, stacks: [[1, 2, 3], [4]], active: [3, 4])
        let result = LayoutEngine.compute(LayoutInput(visibleFrame: display, stacks: stacks, metrics: noPadding))
        #expect(result.panes[0].windows == [1, 2, 3])
        #expect(result.panes[0].activeWindow == 3)
        #expect(result.panes[1].activeWindow == 4)

        // An active id that is not in the column falls back to the first tab
        // rather than leaving the column with nothing raised.
        let stale = LayoutEngine.compute(LayoutInput(
            visibleFrame: display, columnCount: 1, columns: [[7, 8]], activeWindows: [99], metrics: noPadding
        ))
        #expect(stale.panes[0].activeWindow == 7)
    }

    @Test("every window in a column gets the identical frame")
    func identicalFramesWithinColumn() {
        let result = LayoutEngine.compute(LayoutInput(
            visibleFrame: display,
            columnCount: 2,
            columns: [[1, 2, 3], [4]],
            metrics: noPadding
        ))
        // This is the core invariant of the design: switching tabs must never
        // change geometry, so all three windows share one rect.
        #expect(result.frame(for: 1) == result.frame(for: 2))
        #expect(result.frame(for: 2) == result.frame(for: 3))
        #expect(result.frame(for: 4) != result.frame(for: 1))
        #expect(result.placements.count == 4)
        #expect(result.panes[0].activeWindow == 1)
    }

    @Test("hit-testing maps points to panes, including the gaps")
    func hitTesting() {
        let metrics = LayoutMetrics(tabBarHeight: 28, columnGap: 20, outerPadding: 0)
        let result = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 3, metrics: metrics))
        func expectPane(_ point: CGPoint, _ index: Int) {
            #expect(LayoutEngine.paneID(at: point, in: result) == result.panes[index].paneID)
        }
        expectPane(CGPoint(x: 100, y: 500), 0)
        expectPane(CGPoint(x: 960, y: 500), 1)
        expectPane(CGPoint(x: 1800, y: 500), 2)
        // A point in the gap between panes 0 and 1 snaps to the nearer one.
        expectPane(CGPoint(x: result.panes[0].rect.maxX + 5, y: 500), 0)
        // Above the display's usable area there is no pane.
        #expect(LayoutEngine.paneID(at: CGPoint(x: 100, y: 0), in: result) == nil)
    }

    @Test("hit-testing discriminates on y, so a drop lands in the row it is over")
    func hitTestingRows() {
        // One column split into two rows: the whole point of resolving a drop by
        // pane rather than by column.
        let top = PaneID("top"), bottom = PaneID("bottom"), right = PaneID("right")
        let result = LayoutEngine.compute(LayoutInput(
            visibleFrame: display,
            tree: .split(axis: .horizontal, fractions: [0.5, 0.5], children: [
                .split(axis: .vertical, fractions: [0.5, 0.5], children: [.leaf(top), .leaf(bottom)]),
                .leaf(right),
            ]),
            metrics: noPadding
        ))
        let upper = result.pane(top)!.rect
        let lower = result.pane(bottom)!.rect
        #expect(LayoutEngine.paneID(at: CGPoint(x: upper.midX, y: upper.midY), in: result) == top)
        #expect(LayoutEngine.paneID(at: CGPoint(x: lower.midX, y: lower.midY), in: result) == bottom)
        // The row gap snaps to whichever row is nearer, rather than losing the drop.
        #expect(LayoutEngine.paneID(at: CGPoint(x: upper.midX, y: upper.maxY + 2), in: result) == top)
        #expect(LayoutEngine.paneID(at: CGPoint(x: upper.midX, y: lower.minY - 2), in: result) == bottom)
        // And a point on the other half of the display is still the single pane.
        #expect(LayoutEngine.paneID(at: CGPoint(x: 1800, y: lower.midY), in: result) == right)
    }

    @Test("a restored window always resolves to some pane, wherever it landed")
    func nearestPane() {
        func expectNearest(_ frame: CGRect, in result: LayoutResult, _ index: Int) {
            #expect(LayoutEngine.nearestPaneID(to: frame, in: result) == result.panes[index].paneID)
        }
        let single = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 1, metrics: noPadding))
        expectNearest(CGRect(x: -500, y: 40, width: 300, height: 300), in: single, 0)

        let two = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 2, metrics: noPadding))
        expectNearest(CGRect(x: 100, y: 100, width: 400, height: 400), in: two, 0)
        expectNearest(CGRect(x: 1400, y: 100, width: 400, height: 400), in: two, 1)

        let three = LayoutEngine.compute(LayoutInput(visibleFrame: display, columnCount: 3, metrics: noPadding))
        expectNearest(CGRect(x: 700, y: 100, width: 200, height: 400), in: three, 1)
        // Overlapping two panes unevenly: most of it wins, not the leading edge.
        expectNearest(CGRect(x: three.panes[1].rect.maxX - 40, y: 100, width: 400, height: 400), in: three, 2)

        // Entirely off the left of every pane, and entirely off the right: both
        // still resolve, to the first and last.
        expectNearest(CGRect(x: -900, y: 100, width: 400, height: 400), in: three, 0)
        expectNearest(CGRect(x: 3000, y: 100, width: 400, height: 400), in: three, 2)

        // The case `paneID(at:in:)` gives up on: a stale y off the bottom of a
        // display that came back shorter. The window still has to land somewhere.
        let belowTheBand = CGRect(x: 960, y: display.maxY + 200, width: 400, height: 400)
        #expect(LayoutEngine.paneID(at: CGPoint(x: belowTheBand.midX, y: belowTheBand.midY), in: three) == nil)
        expectNearest(belowTheBand, in: three, 1)

        // A point in the gap between two panes falls to the nearer centre.
        let gapped = LayoutEngine.compute(LayoutInput(
            visibleFrame: display,
            columnCount: 3,
            metrics: LayoutMetrics(tabBarHeight: 28, columnGap: 40, outerPadding: 0)
        ))
        expectNearest(CGRect(x: gapped.panes[0].rect.maxX + 4, y: 2000, width: 8, height: 8), in: gapped, 0)

        #expect(LayoutEngine.nearestPaneID(to: .zero, in: LayoutResult(panes: [], dividers: [])) == nil)
    }

    @Test("re-homing a window resolves the row it landed in, not just the column")
    func nearestPaneAcrossRows() {
        let top = PaneID("top"), bottom = PaneID("bottom")
        let result = LayoutEngine.compute(LayoutInput(
            visibleFrame: display,
            tree: .split(axis: .vertical, fractions: [0.5, 0.5], children: [.leaf(top), .leaf(bottom)]),
            metrics: noPadding
        ))
        let lower = result.pane(bottom)!.rect
        #expect(LayoutEngine.nearestPaneID(to: lower.insetBy(dx: 20, dy: 20), in: result) == bottom)
        // Off the bottom of the display entirely — nowhere near either row — still
        // lands in the nearer one rather than nowhere.
        #expect(LayoutEngine.nearestPaneID(
            to: CGRect(x: 400, y: display.maxY + 400, width: 200, height: 200), in: result
        ) == bottom)
    }

    @Test("a secondary display gets frames in its own coordinate range")
    func multiDisplay() {
        // A second display to the right of the primary, in AX coordinates.
        let secondary = CGRect(x: 1920, y: 0, width: 1440, height: 900)
        let result = LayoutEngine.compute(LayoutInput(visibleFrame: secondary, columnCount: 2, metrics: noPadding))
        #expect(result.panes[0].rect.minX == 1920)
        #expect(result.panes.last!.rect.maxX == 3360)
        #expect(result.panes[0].windowFrame.minY == 28)
    }

    /// These cases come from the Phase 0 spike run: Terminal quantised a
    /// 2533×1127 request to 2536×1120, and Firefox reported its old 1834×693
    /// frame because it applies AX resizes asynchronously. Neither is a drag, and
    /// treating them as one would eject the window from its column.
    @Test("a window that merely refused its exact frame is not detached")
    func clampedFramesAreNotDetachment() {
        let column = CGRect(x: 1266, y: 699, width: 2533, height: 1127)

        let terminalQuantised = CGRect(x: 1266, y: 699, width: 2536, height: 1120)
        #expect(!LayoutEngine.isDetached(windowFrame: terminalQuantised, from: column))

        let firefoxStillOldSize = CGRect(x: 1266, y: 705, width: 1834, height: 693)
        #expect(!LayoutEngine.isDetached(windowFrame: firefoxStillOldSize, from: column))

        // A window with a minimum size far smaller than the column still counts
        // as present, because all of it is inside.
        let small = CGRect(x: 1300, y: 750, width: 400, height: 300)
        #expect(!LayoutEngine.isDetached(windowFrame: small, from: column))
    }

    @Test("a window dragged off its column is detached")
    func draggedAwayIsDetachment() {
        let column = CGRect(x: 0, y: 0, width: 960, height: 1000)
        // Dragged to the other half of the display.
        #expect(LayoutEngine.isDetached(windowFrame: CGRect(x: 1000, y: 0, width: 900, height: 1000), from: column))
        // Half in, half out — past the 60% threshold, so it counts as leaving.
        #expect(LayoutEngine.isDetached(windowFrame: CGRect(x: 500, y: 0, width: 960, height: 1000), from: column))
        // Nudged slightly: still firmly in the column.
        #expect(!LayoutEngine.isDetached(windowFrame: CGRect(x: 40, y: 20, width: 900, height: 960), from: column))
        // A degenerate frame is not evidence of a drag either way; treat it as gone.
        #expect(LayoutEngine.isDetached(windowFrame: .null, from: column))
    }

    /// Firefox refused a column-sized height in the Phase 0 run, keeping 1834×693.
    /// Centring what it will accept keeps it wholly inside its column, so
    /// full-size column-mates still occlude it completely.
    @Test("a window too small for its column is centred inside it")
    func centringUndersizedWindows() {
        let column = CGRect(x: 1266, y: 699, width: 2533, height: 1127)
        let centred = LayoutEngine.centered(size: CGSize(width: 1834, height: 693), in: column)
        #expect(centred.width == 1834)
        #expect(centred.height == 693)
        #expect(abs(centred.midX - column.midX) <= 1)
        #expect(abs(centred.midY - column.midY) <= 1)
        // Wholly inside, which is what preserves full occlusion.
        #expect(column.contains(centred))
        #expect(!LayoutEngine.isDetached(windowFrame: centred, from: column))
    }

    @Test("centring clamps a size larger than the column")
    func centringOversizedWindows() {
        let column = CGRect(x: 0, y: 0, width: 500, height: 400)
        let clamped = LayoutEngine.centered(size: CGSize(width: 900, height: 900), in: column)
        #expect(clamped == column)
        // Degenerate sizes must not produce negative rects.
        let negative = LayoutEngine.centered(size: CGSize(width: -10, height: -10), in: column)
        #expect(negative.width == 0)
        #expect(negative.height == 0)
    }

    @Test("overlap fraction is a ratio of the window, not the column")
    func overlapFractionBasis() {
        let column = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let halfOutside = CGRect(x: 500, y: 0, width: 1000, height: 1000)
        #expect(abs(LayoutEngine.overlapFraction(windowFrame: halfOutside, paneRect: column) - 0.5) < 0.001)
        let fullyInside = CGRect(x: 100, y: 100, width: 200, height: 200)
        #expect(LayoutEngine.overlapFraction(windowFrame: fullyInside, paneRect: column) == 1.0)
    }

    // MARK: - Dragging a divider

    @Test("dragging a two-column divider splits the width where it was dropped")
    func dragTwoColumnDivider() {
        let usable = LayoutEngine.usableArea(display, metrics: noPadding)
        // Drop the divider centre a quarter of the way across.
        let dropped = LayoutEngine.fractions(
            [0.5, 0.5], afterDraggingDivider: 0, to: 480, axis: .horizontal, in: usable, metrics: noPadding
        )
        // The pool is the width less one gap, and the left column becomes everything
        // up to the divider's *centre*, i.e. half a gap short of 480.
        let pool = display.width - gap
        #expect(abs(dropped[0] - Double((480 - gap / 2) / pool)) < 0.0001)
        #expect(abs(dropped.reduce(0, +) - 1) < 0.0001)

        // And the layout that comes back agrees with where it was dropped.
        let result = LayoutEngine.compute(LayoutInput(
            visibleFrame: display, columnCount: 2, fractions: dropped, metrics: noPadding
        ))
        #expect(abs(result.dividers[0].rect.midX - 480) <= 1)
    }

    @Test("dragging the middle divider of three leaves the outer column alone")
    func dragMiddleDivider() {
        let metrics = LayoutMetrics(tabBarHeight: 28, columnGap: 0, outerPadding: 8)
        let usable = LayoutEngine.usableArea(display, metrics: metrics)
        let before = LayoutEngine.compute(LayoutInput(
            visibleFrame: display, columnCount: 3, metrics: metrics
        ))
        let dropped = LayoutEngine.fractions(
            [1.0 / 3, 1.0 / 3, 1.0 / 3], afterDraggingDivider: 1, to: 1500, axis: .horizontal, in: usable, metrics: metrics
        )
        let after = LayoutEngine.compute(LayoutInput(
            visibleFrame: display, columnCount: 3, fractions: dropped, metrics: metrics
        ))
        // Column 0 does not shift or resize: only the pair either side of the
        // dragged divider trade width, and their total is preserved.
        #expect(after.panes[0].rect == before.panes[0].rect)
        #expect(after.panes[1].rect.minX == before.panes[1].rect.minX)
        #expect(abs((after.panes[1].rect.width + after.panes[2].rect.width)
            - (before.panes[1].rect.width + before.panes[2].rect.width)) <= 1)
        #expect(abs(after.dividers[1].rect.midX - 1500) <= 1)
        #expect(abs(dropped.reduce(0, +) - 1) < 0.0001)
    }

    @Test("a divider dragged past the edge clamps at the minimum fraction")
    func dragClamping() {
        let usable = LayoutEngine.usableArea(display, metrics: noPadding)

        // Far off the left edge, well past negative.
        let left = LayoutEngine.fractions(
            [0.5, 0.5], afterDraggingDivider: 0, to: -5000, axis: .horizontal, in: usable, metrics: noPadding
        )
        #expect(abs(left[0] - LayoutEngine.minimumFraction) < 0.0001)
        #expect(left[0] > 0)
        #expect(abs(left.reduce(0, +) - 1) < 0.0001)

        // And off the right edge.
        let right = LayoutEngine.fractions(
            [0.5, 0.5], afterDraggingDivider: 0, to: 9000, axis: .horizontal, in: usable, metrics: noPadding
        )
        #expect(abs(right[1] - LayoutEngine.minimumFraction) < 0.0001)
        #expect(abs(right.reduce(0, +) - 1) < 0.0001)

        // Clamping only ever trades between the two adjacent columns, so a
        // three-column drag still leaves the far column untouched.
        let three = LayoutEngine.fractions(
            [1.0 / 3, 1.0 / 3, 1.0 / 3], afterDraggingDivider: 0, to: -5000, axis: .horizontal, in: usable, metrics: noPadding
        )
        #expect(abs(three[0] - LayoutEngine.minimumFraction) < 0.0001)
        #expect(abs(three[2] - 1.0 / 3) < 0.0001)
        #expect(abs(three.reduce(0, +) - 1) < 0.0001)
    }

    @Test("the drag range matches what the drag itself will accept")
    func dividerRangeMatchesClamp() {
        let usable = LayoutEngine.usableArea(display, metrics: noPadding)
        let range = LayoutEngine.dividerRange([0.5, 0.5], index: 0, axis: .horizontal, in: usable, metrics: noPadding)
        let bounds = try! #require(range)

        // Dropping exactly on a bound gives the clamped split, and dropping past
        // it gives the same answer — so the ghost line never promises more than
        // the commit will deliver.
        let atLower = LayoutEngine.fractions([0.5, 0.5], afterDraggingDivider: 0, to: bounds.lowerBound, axis: .horizontal, in: usable, metrics: noPadding)
        let pastLower = LayoutEngine.fractions([0.5, 0.5], afterDraggingDivider: 0, to: bounds.lowerBound - 300, axis: .horizontal, in: usable, metrics: noPadding)
        #expect(abs(atLower[0] - pastLower[0]) < 0.0001)
        #expect(abs(atLower[0] - LayoutEngine.minimumFraction) < 0.0001)

        // Nonsense indices have no range and change nothing.
        #expect(LayoutEngine.dividerRange([0.5, 0.5], index: 1, axis: .horizontal, in: usable, metrics: noPadding) == nil)
        #expect(LayoutEngine.dividerRange([1.0], index: 0, axis: .horizontal, in: usable, metrics: noPadding) == nil)
        #expect(LayoutEngine.fractions([0.5, 0.5], afterDraggingDivider: 3, to: 500, axis: .horizontal, in: usable, metrics: noPadding) == [0.5, 0.5])
    }

    @Test("a drag on a degenerate usable area changes nothing")
    func dragOnDegenerateArea() {
        // Narrower than one gap, so there is no pool left to trade at all — which is
        // what "degenerate" means here, hence the size follows the floor.
        let tiny = CGRect(x: 0, y: 0, width: gap, height: gap)
        let result = LayoutEngine.fractions([0.5, 0.5], afterDraggingDivider: 0, to: 4, axis: .horizontal, in: tiny, metrics: noPadding)
        #expect(result == [0.5, 0.5])
    }

    @Test("tiny displays never produce inverted rects")
    func degenerateDisplay() {
        let tiny = CGRect(x: 0, y: 0, width: 20, height: 20)
        let result = LayoutEngine.compute(LayoutInput(visibleFrame: tiny, columnCount: 3))
        for column in result.panes {
            #expect(column.rect.width >= 0)
            #expect(column.windowFrame.height >= 0)
        }
    }

    @Test("furniture sits above the frontmost tabbed window over its own panes")
    func furnitureAnchor() throws {
        let result = LayoutEngine.compute(LayoutInput(
            visibleFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
            stacks: ColumnStacks(columnCount: 2),
            metrics: LayoutMetrics()
        ))
        let divider = try #require(result.dividers.first)
        let left = divider.leadingRect, right = divider.trailingRect
        let dialog = CGRect(x: divider.rect.midX - 200, y: 300, width: 400, height: 200)
        let neighbours = [left, right]
        // The IntelliJ case: the dialog is in front, so the divider goes under it,
        // directly above the project window.
        #expect(FurnitureOrder.anchor(over: neighbours, in: [(9, dialog, false), (2, right, true), (1, left, true)]) == 2)
        // System Settings behind everything: irrelevant, the front pane window wins.
        #expect(FurnitureOrder.anchor(over: neighbours, in: [(1, left, true), (9, dialog, false)]) == 1)
        // A tabbed window of an unrelated pane is not an anchor.
        let elsewhere = CGRect(x: 2000, y: 0, width: 100, height: 100)
        #expect(FurnitureOrder.anchor(over: neighbours, in: [(5, elsewhere, true), (2, right, true)]) == 2)
        // Empty panes: nothing to sit above.
        #expect(FurnitureOrder.anchor(over: neighbours, in: [(9, dialog, false)]) == nil)
        // A header's anchor is its own pane's window.
        let pane = try #require(result.panes.last)
        #expect(FurnitureOrder.anchor(over: [pane.rect], in: [(1, left, true), (2, pane.windowFrame, true)]) == 2)
    }
}
