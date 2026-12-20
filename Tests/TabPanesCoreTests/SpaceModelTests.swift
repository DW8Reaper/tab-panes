import Testing
@testable import TabPanesCore

@Suite("SpaceModel")
struct SpaceModelTests {
    let left = SpaceKey(displayUUID: "A", spaceUUID: "1")
    let right = SpaceKey(displayUUID: "B", spaceUUID: "2")

    func model() -> SpaceModel {
        var model = SpaceModel()
        model.update(left, to: ColumnStacks(columnCount: 2, stacks: [[10, 11], [12]]))
        model.update(right, to: ColumnStacks(columnCount: 2, stacks: [[20], []]))
        return model
    }

    @Test("assign moves a window out of every other space, focuses and claims")
    func assignAcrossSpaces() throws {
        var model = model()
        let target = try #require(model[right]?.paneID(at: 1))
        let assigned = model.assign(11, to: target, in: right)
        let left = try #require(assigned)
        #expect(left == [self.left])
        #expect(model[self.left]?.allWindows == [10, 12])
        #expect(model[right]?.windows(inPane: target) == [11])
        #expect(model[right]?.activeWindow(inPane: target) == 11)
        #expect(model.focusedPane[right] == target)
        #expect(model.claims[11] == right)
        #expect(model.owner(of: 11) == right)
    }

    @Test("assign to a pane the space does not have changes nothing")
    func assignRefused() {
        var model = model()
        let before = model
        let refused = model.assign(10, to: PaneID.generate(), in: right)
        #expect(refused == nil)
        #expect(model == before)
    }

    @Test("detach removes from every space and drops the claim")
    func detach() throws {
        var model = model()
        let target = try #require(model[right]?.paneID(at: 0))
        model.assign(12, to: target, in: right)
        let first = model.detach(12)
        #expect(first)
        #expect(model.owner(of: 12) == nil)
        #expect(model.claims[12] == nil)
        let again = model.detach(12)
        #expect(!again)
    }

    @Test("claims release only where the predicate agrees")
    func claimRelease() throws {
        var model = model()
        model.assign(10, to: try #require(model[right]?.paneID(at: 1)), in: right)
        model.assign(20, to: try #require(model[left]?.paneID(at: 1)), in: left)
        model.releaseClaims { windowID, _ in windowID == 10 }
        #expect(model.claims == [20: left])
        model.releaseAllClaims()
        #expect(model.claims.isEmpty)
    }

    @Test("closing the focused pane drops the focus; other edits keep it")
    func focusRepair() throws {
        var model = model()
        let second = try #require(model[left]?.paneID(at: 1))
        model.focus(second, in: left)
        model.modify(left) { $0.promote(10) }
        #expect(model.focusedPane[left] == second)
        model.modify(left) { $0.closePane(second) }
        #expect(model.focusedPane[left] == nil)
    }

    @Test("effective focus: explicit, else front-most window's pane, else first pane")
    func effectiveFocus() throws {
        var model = model()
        let first = try #require(model[left]?.paneID(at: 0))
        let second = try #require(model[left]?.paneID(at: 1))
        #expect(model.effectiveFocusedPane(for: left, zOrder: [99, 12, 10]) == second)
        #expect(model.effectiveFocusedPane(for: left, zOrder: []) == first)
        model.focus(first, in: left)
        #expect(model.effectiveFocusedPane(for: left, zOrder: [12]) == first)
        var empty = SpaceModel()
        empty.update(right, to: ColumnStacks(columnCount: 2))
        #expect(empty.effectiveFocusedPane(for: right, zOrder: []) == nil)
    }

    @Test("forgetting departed displays keeps their membership")
    func forgetFocus() throws {
        var model = model()
        model.focus(try #require(model[right]?.paneID(at: 0)), in: right)
        model.forgetFocus(onDisplaysOtherThan: ["A"])
        #expect(model.focusedPane[right] == nil)
        #expect(model[right] != nil)
    }

    @Test("location searches every space")
    func location() {
        #expect(model().location(of: 20)?.key == right)
        #expect(model().location(of: 11)?.tabNumber == 2)
        #expect(model().location(of: 99) == nil)
    }
}
