import Testing
@testable import TabPanesCore

/// Named panes, so a nested expectation reads as a shape rather than a list of
/// UUIDs.
private let a = PaneID("a")
private let b = PaneID("b")
private let c = PaneID("c")
private let d = PaneID("d")
private let e = PaneID("e")

private func row(_ children: PaneNode..., fractions: [Double] = []) -> PaneNode {
    .split(
        axis: .horizontal,
        fractions: LayoutEngine.normalizedFractions(fractions, count: children.count),
        children: children
    )
}

private func stack(_ children: PaneNode..., fractions: [Double] = []) -> PaneNode {
    .split(
        axis: .vertical,
        fractions: LayoutEngine.normalizedFractions(fractions, count: children.count),
        children: children
    )
}

/// The fractions of the split at `path`, for asserting that an insert took its
/// half from the right pane and left everything else alone.
private func fractions(_ tree: PaneNode, at path: [Int] = []) -> [Double]? {
    guard case .split(_, let fractions, _) = tree.node(at: path) else { return nil }
    return fractions
}

@Suite("PaneNode")
struct PaneNodeTests {
    @Test("leaves walk depth first, children in order — left to right then top to bottom")
    func flatLeafOrder() {
        // a | (b over c) | d — reading order is a, b, c, d.
        let tree = row(.leaf(a), stack(.leaf(b), .leaf(c)), .leaf(d))
        #expect(tree.leafIDs == [a, b, c, d])
        #expect(PaneNode.leaf(a).leafIDs == [a])
    }

    @Test("depth, containment and the top-level column count")
    func shape() {
        #expect(PaneNode.leaf(a).depth == 1)
        #expect(row(.leaf(a), stack(.leaf(b), .leaf(c))).depth == 3)
        #expect(row(.leaf(a), .leaf(b)).contains(b))
        #expect(!row(.leaf(a), .leaf(b)).contains(c))

        // What the status icon describes. A root that splits into rows has one
        // column, however many rows it has.
        #expect(PaneNode.leaf(a).topLevelColumnCount == 1)
        #expect(row(.leaf(a), .leaf(b), .leaf(c)).topLevelColumnCount == 3)
        #expect(stack(.leaf(a), .leaf(b)).topLevelColumnCount == 1)

        // Only a tree the "N columns" menu could have produced is flat.
        #expect(PaneNode.leaf(a).isFlatColumns)
        #expect(row(.leaf(a), .leaf(b)).isFlatColumns)
        #expect(!row(.leaf(a), stack(.leaf(b), .leaf(c))).isFlatColumns)
        #expect(!stack(.leaf(a), .leaf(b)).isFlatColumns)
    }

    @Test("locating a leaf gives its parent's path and its index there")
    func location() {
        let tree = row(.leaf(a), stack(.leaf(b), .leaf(c)))
        func at(_ id: PaneID) -> String? {
            tree.location(of: id).map { "\($0.path)/\($0.index)" }
        }
        #expect(at(a) == "[]/0")
        #expect(at(b) == "[1]/0")
        #expect(at(c) == "[1]/1")
        // The root leaf has no parent, and neither does a pane that is not there.
        #expect(tree.location(of: d) == nil)
        #expect(PaneNode.leaf(a).location(of: a) == nil)
    }

    // MARK: - Inserting

    @Test("a matching parent axis inserts a sibling; a mismatched one wraps")
    func insertShape() {
        // Parent already splits on this axis: the new pane joins it as a sibling.
        var sibling = row(.leaf(a), .leaf(b))
        let insertedSibling = sibling.insertLeaf(after: a, axis: .horizontal, id: c)
        #expect(insertedSibling == .inserted)
        #expect(sibling.leafIDs == [a, c, b])

        // It does not: `a` is wrapped in a new split of its own, so the new pane
        // divides only `a`'s box and `b` is untouched.
        var wrapped = row(.leaf(a), .leaf(b))
        let insertedWrapped = wrapped.insertLeaf(after: a, axis: .vertical, id: c)
        #expect(insertedWrapped == .inserted)
        #expect(wrapped == row(stack(.leaf(a), .leaf(c)), .leaf(b)))

        // The whole tree being one leaf is the wrap case too — this is how the very
        // first split happens.
        var single = PaneNode.leaf(a)
        let insertedSingle = single.insertLeaf(after: a, axis: .horizontal, id: b)
        #expect(insertedSingle == .inserted)
        #expect(single == row(.leaf(a), .leaf(b)))

        // A pane that is not in the tree is refused, not silently appended.
        var absent = row(.leaf(a), .leaf(b))
        let before = absent
        let refused = absent.insertLeaf(after: e, axis: .horizontal, id: c)
        #expect(refused == .refused)
        #expect(absent == before)
    }

    @Test("the new pane takes half of the pressed pane's share and no other moves")
    func insertFractions() {
        // Widths the user dragged: 0.5 / 0.2 / 0.3.
        var tree = row(.leaf(a), .leaf(b), .leaf(c), fractions: [0.5, 0.2, 0.3])
        let inserted = tree.insertLeaf(after: b, axis: .horizontal, id: d)
        #expect(inserted == .inserted)
        #expect(tree.leafIDs == [a, b, d, c])
        let shares = fractions(tree)!
        // b halves; the new pane takes the other half; a and c keep exactly what
        // they had, which is the whole point of splitting only the pressed pane.
        #expect(abs(shares[0] - 0.5) < 0.0001)
        #expect(abs(shares[1] - 0.1) < 0.0001)
        #expect(abs(shares[2] - 0.1) < 0.0001)
        #expect(abs(shares[3] - 0.3) < 0.0001)
        #expect(abs(shares.reduce(0, +) - 1) < 0.0001)
    }

    @Test("caps are per split node and per axis, and a refusal changes nothing")
    func caps() {
        // A horizontal split takes four children; the fifth is refused.
        var columns = row(.leaf(a), .leaf(b), .leaf(c), .leaf(d))
        let beforeColumns = columns
        let fifthColumn = columns.insertLeaf(after: a, axis: .horizontal, id: e)
        #expect(fifthColumn == .atCapacity)
        #expect(columns == beforeColumns)

        // A vertical one takes three; the fourth is refused.
        var rows = stack(.leaf(a), .leaf(b), .leaf(c))
        let beforeRows = rows
        let fourthRow = rows.insertLeaf(after: a, axis: .vertical, id: d)
        #expect(fourthRow == .atCapacity)
        #expect(rows == beforeRows)

        // The cap is *local*: a full row of columns can still be split into rows,
        // and nested splits can put more than four panes side by side in aggregate.
        var nested = row(.leaf(a), .leaf(b), .leaf(c), .leaf(d))
        let nestedInsert = nested.insertLeaf(after: a, axis: .vertical, id: e)
        #expect(nestedInsert == .inserted)
        #expect(nested.leafIDs.count == 5)
    }

    @Test("depth is capped, so wrapping cannot nest without end")
    func depthCap() {
        // Alternate axes so every step wraps rather than joining a sibling.
        var tree = PaneNode.leaf(a)
        var axis = PaneAxis.horizontal
        var outcome = PaneInsertOutcome.inserted
        var inserted = 0
        while outcome == .inserted, inserted < 20 {
            let next = PaneID("p\(inserted)")
            outcome = tree.insertLeaf(after: a, axis: axis, id: next)
            if outcome == .inserted { inserted += 1 }
            axis = axis == .horizontal ? .vertical : .horizontal
        }
        #expect(outcome == .atCapacity)
        #expect(tree.depth == PaneNode.maximumDepth)
    }

    // MARK: - Removing

    @Test("removing a leaf hands its share to the neighbour that takes its place")
    func removeFractions() {
        let tree = row(.leaf(a), .leaf(b), .leaf(c), fractions: [0.5, 0.2, 0.3])
        // The middle pane's width goes to the one before it.
        let withoutMiddle = tree.removingLeaf(b)!
        #expect(withoutMiddle.leafIDs == [a, c])
        #expect(abs(fractions(withoutMiddle)![0] - 0.7) < 0.0001)

        // The first pane's goes to the one after it, there being nothing before.
        let withoutFirst = tree.removingLeaf(a)!
        #expect(withoutFirst.leafIDs == [b, c])
        #expect(abs(fractions(withoutFirst)![0] - 0.7) < 0.0001)
    }

    @Test("a parent left with one child collapses into it")
    func collapse() {
        // Closing one of two rows leaves the column, not a column containing a
        // one-row split. That is what makes recursion tidy up after itself.
        let tree = row(stack(.leaf(a), .leaf(b)), .leaf(c), fractions: [0.6, 0.4])
        let collapsed = tree.removingLeaf(b)!
        #expect(collapsed == row(.leaf(a), .leaf(c), fractions: [0.6, 0.4]))

        // All the way back to a bare leaf.
        #expect(row(.leaf(a), .leaf(b)).removingLeaf(b) == .leaf(a))
    }

    @Test("the last pane and an unknown pane both refuse")
    func removeRefusals() {
        #expect(PaneNode.leaf(a).removingLeaf(a) == nil)
        #expect(row(.leaf(a), .leaf(b)).removingLeaf(e) == nil)
    }

    // MARK: - Fractions

    @Test("fractions can be set at a path and reset everywhere")
    func fractionEditing() {
        var tree = row(.leaf(a), stack(.leaf(b), .leaf(c)))
        let setRoot = tree.setFractions([0.8, 0.2], at: [])
        let setNested = tree.setFractions([0.25, 0.75], at: [1])
        #expect(setRoot)
        #expect(setNested)
        #expect(abs(fractions(tree)![0] - 0.8) < 0.0001)
        #expect(abs(fractions(tree, at: [1])![0] - 0.25) < 0.0001)
        // A path that is not a split cannot carry fractions.
        let setLeaf = tree.setFractions([0.5, 0.5], at: [0])
        #expect(!setLeaf)

        // Reset reaches every level, not just the root.
        let even = tree.withEqualFractions()
        #expect(fractions(even)! == [0.5, 0.5])
        #expect(fractions(even, at: [1])! == [0.5, 0.5])
    }
}

@Suite("ColumnStacks structure")
struct ColumnStacksStructureTests {
    @Test("inserting a pane adds an empty one and disturbs no membership")
    func insertPane() {
        var stacks = ColumnStacks(tree: row(.leaf(a), .leaf(b)), panes: [a: [1, 2], b: [3]], active: [a: 2])
        let firstInsert = stacks.insertPane(after: a, axis: .horizontal)
        #expect(firstInsert == .inserted)
        #expect(stacks.paneCount == 3)
        #expect(stacks.windows(inPane: a) == [1, 2])
        #expect(stacks.activeWindow(inPane: a) == 2)
        // The new pane is the *next* one in flat order and starts empty, ready to
        // be filled by a drop or by `shift`.
        let fresh = stacks.paneIDs[1]
        #expect(stacks.windows(inPane: fresh).isEmpty)
        #expect(stacks.activeWindow(inPane: fresh) == nil)

        // Splitting the other way nests, and still touches nothing.
        let secondInsert = stacks.insertPane(after: b, axis: .vertical)
        #expect(secondInsert == .inserted)
        #expect(stacks.windows(inPane: b) == [3])
        #expect(stacks.paneIDs.count == 4)
    }

    @Test("a capped insert leaves the model exactly as it was")
    func insertAtCapacity() {
        var stacks = ColumnStacks(columnCount: 4, stacks: [[1], [2], [3], [4]])
        let before = stacks
        let capped = stacks.insertPane(after: stacks.paneIDs[0], axis: .horizontal)
        #expect(capped == .atCapacity)
        #expect(stacks == before)
    }

    @Test("closing a pane merges its tabs into the previous leaf, or the next")
    func closePane() {
        // Two rows in the left column, a single pane on the right:
        //   a over b | c
        var stacks = ColumnStacks(
            tree: row(stack(.leaf(a), .leaf(b)), .leaf(c)),
            panes: [a: [1], b: [2, 3], c: [4]],
            active: [a: 1, b: 3, c: 4]
        )
        // Closing the *lower* row sends its tabs up: for a row the previous leaf in
        // flat order is the row above.
        let closedB = stacks.closePane(b)
        #expect(closedB)
        #expect(stacks.windows(inPane: a) == [1, 2, 3])
        // The pane that absorbed them keeps its own raised tab.
        #expect(stacks.activeWindow(inPane: a) == 1)
        // And the split collapsed, so the column is a single pane again.
        #expect(stacks.tree == row(.leaf(a), .leaf(c)))
    }

    @Test("closing the first leaf sends its tabs to the next one")
    func closeFirstLeaf() {
        var stacks = ColumnStacks(
            tree: row(stack(.leaf(a), .leaf(b)), .leaf(c)),
            panes: [a: [1], b: [2], c: [3]]
        )
        // The top row has nothing before it, so its tabs go down.
        let closedA = stacks.closePane(a)
        #expect(closedA)
        #expect(stacks.windows(inPane: b) == [2, 1])
        #expect(stacks.tree == row(.leaf(b), .leaf(c)))
    }

    @Test("closing a whole column sends its tabs to the column on its left")
    func closeColumn() {
        var stacks = ColumnStacks(columnCount: 3, stacks: [[1], [2], [3]], active: [1, 2, 3])
        let middle = stacks.paneIDs[1]
        let closedMiddle = stacks.closePane(middle)
        #expect(closedMiddle)
        #expect(stacks.stacks == [[1, 2], [3]])
        #expect(stacks.activeWindow(inColumn: 0) == 1)
    }

    @Test("closing a nested pane hands its tabs to the pane before it in reading order")
    func closeNestedPane() {
        // a | (b over c over d) — closing c is the middle row of the right column.
        var stacks = ColumnStacks(
            tree: row(.leaf(a), stack(.leaf(b), .leaf(c), .leaf(d))),
            panes: [a: [1], b: [2], c: [3], d: [4]]
        )
        let closedC = stacks.closePane(c)
        #expect(closedC)
        #expect(stacks.windows(inPane: b) == [2, 3])
        #expect(stacks.tree.leafIDs == [a, b, d])
        // b took both c's tabs *and* c's share of the column — the pane that absorbs
        // the tabs and the sibling that takes its place are the same one here.
        #expect(fractions(stacks.tree, at: [1])!.map { ($0 * 100).rounded() } == [67, 33])

        // Closing the *first* row of that column crosses out of it: the previous
        // leaf in reading order is the column to the left.
        let closedTopRow = stacks.closePane(b)
        #expect(closedTopRow)
        #expect(stacks.windows(inPane: a) == [1, 2, 3])
        #expect(stacks.tree == row(.leaf(a), .leaf(d)))
    }

    @Test("the only pane cannot be closed, which is why the button is hidden")
    func closeLastPane() {
        var stacks = ColumnStacks(tree: .leaf(a), panes: [a: [1, 2]])
        let before = stacks
        #expect(!stacks.canClose(a))
        let refusedLast = stacks.closePane(a)
        #expect(!refusedLast)
        #expect(stacks == before)
        // And a pane that is not there is refused too.
        let refusedUnknown = stacks.closePane(e)
        #expect(!refusedUnknown)
    }

    @Test("the flat order walks a nested tree in reading order, through empty panes")
    func flatOrderAcrossNesting() {
        // a:[1,2] | (b:[3] over c:[] over d:[4]) — reading order is 1,2,3,4.
        var stacks = ColumnStacks(
            tree: row(.leaf(a), stack(.leaf(b), .leaf(c), .leaf(d))),
            panes: [a: [1, 2], b: [3], c: [], d: [4]]
        )
        #expect(stacks.allWindows == [1, 2, 3, 4])

        var visited: [WindowID] = [1]
        while let next = stacks.adjacentWindow(to: visited.last!, forward: true) {
            visited.append(next)
        }
        #expect(visited == [1, 2, 3, 4])
        // Backwards, and stopping at both ends rather than wrapping.
        #expect(stacks.adjacentWindow(to: 4, forward: false) == 3)
        #expect(stacks.adjacentWindow(to: 1, forward: false) == nil)
        #expect(stacks.adjacentWindow(to: 4, forward: true) == nil)

        // `shift` crosses out of a column into the row below the next one, and —
        // unlike focus — lands in the *empty* pane on the way.
        let shiftedDown = stacks.shift(3, forward: true)
        #expect(shiftedDown)
        #expect(stacks.windows(inPane: b).isEmpty)
        #expect(stacks.windows(inPane: c) == [3])
        #expect(stacks.activeWindow(inPane: c) == 3)
        // And out of the top row of a column back into the column beside it.
        let shiftedBack = stacks.shift(3, forward: false)
        #expect(shiftedBack)
        #expect(stacks.windows(inPane: b) == [3])
        let shiftedAcross = stacks.shift(3, forward: false)
        #expect(shiftedAcross)
        #expect(stacks.windows(inPane: a) == [1, 2, 3])
        // Off the far end refuses.
        let offTheEnd = stacks.shift(1, forward: false)
        #expect(!offTheEnd)
    }
}
