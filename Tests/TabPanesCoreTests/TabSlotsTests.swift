import CoreGraphics
import Testing
@testable import TabPanesCore

@Suite("TabSlots")
struct TabSlotsTests {
    /// Three 40 pt tabs with 4 pt gaps: 0–40, 44–84, 88–128.
    let drawn = (0..<3).map { CGRect(x: CGFloat($0) * 44, y: 0, width: 40, height: 22) }

    @Test("a slot is the number of drawn tabs whose middle is left of the pointer")
    func slotUnderPointer() {
        #expect(TabSlots.slot(atX: -5, drawn: drawn, total: 3) == 0)
        #expect(TabSlots.slot(atX: 19, drawn: drawn, total: 3) == 0)
        #expect(TabSlots.slot(atX: 21, drawn: drawn, total: 3) == 1)
        #expect(TabSlots.slot(atX: 70, drawn: drawn, total: 3) == 2)
        #expect(TabSlots.slot(atX: 500, drawn: drawn, total: 3) == 3)
    }

    @Test("past the last drawn tab is the gap after it, not past the hidden ones")
    func hiddenTabsComeAfter() {
        #expect(TabSlots.slot(atX: 500, drawn: drawn, total: 7) == 3)
        #expect(TabSlots.slot(atX: 70, drawn: drawn, total: 7) == 2)
        #expect(TabSlots.slot(atX: 10, drawn: [], total: 7) == 7)
        // An empty header: the only slot there is.
        #expect(TabSlots.slot(atX: 10, drawn: [], total: 0) == 0)
    }

    @Test("tabs hidden before the drawn ones are counted")
    func hiddenTabsBefore() {
        #expect(TabSlots.slot(atX: -5, drawn: drawn, first: 4, total: 9) == 4)
        #expect(TabSlots.slot(atX: 70, drawn: drawn, first: 4, total: 9) == 6)
        #expect(TabSlots.slot(atX: 500, drawn: drawn, first: 4, total: 9) == 7)
        #expect(TabSlots.indicatorX(slot: 4, drawn: drawn, first: 4, spacing: 4, emptyX: 6) == -2)
        #expect(TabSlots.indicatorX(slot: 6, drawn: drawn, first: 4, spacing: 4, emptyX: 6) == 86)
        #expect(TabSlots.indicatorX(slot: 7, drawn: drawn, first: 4, spacing: 4, emptyX: 6) == 130)
    }

    @Test("the bar sits in the gap before its tab, after the last, or at the empty spot")
    func indicator() {
        #expect(TabSlots.indicatorX(slot: 0, drawn: drawn, spacing: 4, emptyX: 6) == -2)
        #expect(TabSlots.indicatorX(slot: 2, drawn: drawn, spacing: 4, emptyX: 6) == 86)
        #expect(TabSlots.indicatorX(slot: 3, drawn: drawn, spacing: 4, emptyX: 6) == 130)
        #expect(TabSlots.indicatorX(slot: 9, drawn: drawn, spacing: 4, emptyX: 6) == 130)
        #expect(TabSlots.indicatorX(slot: 0, drawn: [], spacing: 4, emptyX: 6) == 6)
    }

    @Test("a drop changes nothing onto its own body or beside itself, and otherwise does")
    func noOpDrops() {
        let stacks = ColumnStacks(columnCount: 2, stacks: [[1, 2, 3], [4]])
        let own = stacks.paneIDs[0], other = stacks.paneIDs[1]
        #expect(stacks.dropChangesNothing(2, to: own, slot: nil))
        #expect(stacks.dropChangesNothing(2, to: own, slot: 1))
        #expect(stacks.dropChangesNothing(2, to: own, slot: 2))
        #expect(!stacks.dropChangesNothing(2, to: own, slot: 0))
        #expect(!stacks.dropChangesNothing(2, to: own, slot: 3))
        #expect(!stacks.dropChangesNothing(2, to: other, slot: nil))
        #expect(!stacks.dropChangesNothing(2, to: other, slot: 0))
    }
}
