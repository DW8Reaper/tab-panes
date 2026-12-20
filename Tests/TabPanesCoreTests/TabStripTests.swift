import CoreGraphics
import Testing
@testable import TabPanesCore

@Suite("TabStrip")
struct TabStripTests {
    let metrics = TabStrip.Metrics(minimumTabWidth: 60, maximumTabWidth: 220, spacing: 4, overflowWidth: 34)

    private func strip(_ count: Int, active: Int? = nil, available: CGFloat, start: Int = 0) -> TabStrip {
        TabStrip(count: count, active: active, available: available, previousStart: start, metrics: metrics)
    }

    /// The reported bug: the row was clipped by testing `x + width <= limit` on a width
    /// computed to fill it exactly, so rounding alone dropped the last tab — at 13, 14,
    /// 15, 21… tabs on a 1728 pt display, with a hundred points to spare on each.
    @Test("every tab is drawn or counted at the end it is hidden past, whatever the numbers")
    func nothingVanishes() {
        for available in stride(from: CGFloat(34), through: 2600, by: 17.3) {
            for count in 1...60 {
                for (active, start) in [(0, 0), (count - 1, 0), (count / 2, 0), (count / 2, count), (count / 3, count / 4)] {
                    let strip = strip(count, active: active, available: available, start: start)
                    #expect(strip.hiddenBefore + strip.visible.count + strip.hiddenAfter == count)
                    #expect(strip.visible.isEmpty || strip.visible.contains(active))
                    #expect(strip.visible.isEmpty || strip.visible.lowerBound == strip.hiddenBefore)
                    let drawn = CGFloat(strip.visible.count)
                    let buttons = CGFloat((strip.hiddenBefore > 0 ? 1 : 0) + (strip.hiddenAfter > 0 ? 1 : 0))
                    let used = drawn * strip.tabWidth + buttons * metrics.overflowWidth
                        + max(0, drawn + buttons - 1) * metrics.spacing
                    #expect(used <= available + 0.01, "\(count) tabs in \(available)")
                    #expect(strip.visible.isEmpty || strip.tabWidth >= 44 - 0.01)
                    // Settled: laying it out again from where it landed, with any drawn
                    // tab active, moves nothing. A click must not shift the row.
                    for other in strip.visible {
                        let again = self.strip(count, active: other, available: available, start: strip.visible.lowerBound)
                        #expect(again == strip)
                    }
                }
            }
        }
    }

    @Test("13 tabs on a 1728 pt display are all drawn")
    func reportedCase() {
        let strip = strip(13, active: 12, available: 1611)
        #expect(strip.visible == 0..<13)
        #expect(strip.hiddenBefore + strip.hiddenAfter == 0)
    }

    @Test("tabs shrink between the maximum and the minimum, then overflow")
    func shrinkThenOverflow() {
        #expect(strip(1, available: 1000).tabWidth == 220)
        // Exactly ten minimum-width tabs: 10 × 60 + 9 × 4.
        #expect(strip(10, available: 636).visible == 0..<10)
        #expect(strip(10, available: 636).tabWidth == 60)
        // One more takes a button's room as well: (636 − 38 + 4) / 64 = 9.
        #expect(strip(11, available: 636).visible == 0..<9)
    }

    @Test("a button only at an end with tabs hidden past it")
    func buttons() {
        // Nine fit beside one button, eight between two.
        let left = strip(20, active: 0, available: 636)
        #expect(left.visible == 0..<9 && left.hiddenBefore == 0 && left.hiddenAfter == 11)
        let middle = strip(20, active: 12, available: 636)
        #expect(middle.visible == 5..<13 && middle.hiddenBefore == 5 && middle.hiddenAfter == 7)
        let right = strip(20, active: 19, available: 636)
        #expect(right.visible == 11..<20 && right.hiddenBefore == 11 && right.hiddenAfter == 0)
    }

    @Test("the strip slides only as far as the active tab needs")
    func slides() {
        #expect(strip(20, active: 8, available: 636).visible == 0..<9)
        #expect(strip(20, active: 9, available: 636).visible == 2..<10)
        #expect(strip(20, active: 4, available: 636, start: 5).visible == 4..<12)
        // One step from an end there is nothing to hide behind its button.
        #expect(strip(20, active: 1, available: 636, start: 5).visible == 0..<9)
        #expect(strip(20, active: 18, available: 636, start: 5).visible == 11..<20)
    }

    @Test("closing tabs never leaves the strip scrolled past its end")
    func clamps() {
        #expect(strip(12, active: 11, available: 636, start: 11).visible == 3..<12)
        #expect(strip(12, active: nil, available: 636, start: 11).visible == 3..<12)
        // Everything fits again: back to the beginning.
        #expect(strip(5, active: 4, available: 636, start: 11).visible == 0..<5)
    }

    @Test("one tab goes below a large minimum rather than disappear")
    func narrowPaneWithWideTabs() {
        let wide = TabStrip.Metrics(minimumTabWidth: 220, maximumTabWidth: 220, spacing: 4, overflowWidth: 34)
        let strip = TabStrip(count: 5, active: 2, available: 200, previousStart: 0, metrics: wide)
        #expect(strip.visible == 2..<3)
        #expect(strip.tabWidth == 124)
        #expect(strip.hiddenBefore == 2 && strip.hiddenAfter == 2)
    }

    @Test("too narrow for a tab is one button for all of them, then nothing")
    func narrow() {
        let button = strip(3, active: 1, available: 40, start: 2)
        #expect(button.visible == 0..<0)
        #expect(button.hasRoomForButtons && button.hiddenBefore == 0 && button.hiddenAfter == 3)
        #expect(!strip(3, active: 1, available: 20).hasRoomForButtons)
        #expect(strip(0, available: 636).visible.isEmpty)
        #expect(strip(0, available: 636).hiddenAfter == 0)
    }

    @Test("a minimum width outside the range is drawn at the nearest end of it")
    func minimumWidthIsClamped() {
        #expect(LayoutMetrics(minimumTabWidth: 0).effectiveMinimumTabWidth == 44)
        #expect(LayoutMetrics(minimumTabWidth: 100).effectiveMinimumTabWidth == 100)
        #expect(LayoutMetrics(minimumTabWidth: 900).effectiveMinimumTabWidth == 220)
    }
}
