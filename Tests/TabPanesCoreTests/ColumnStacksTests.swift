import Testing
@testable import TabPanesCore

/// Every expectation here is written against a **single-level horizontal tree** —
/// the shape every space had before splits existed. That is deliberate: it is the
/// proof that re-keying the model by `PaneID` and tiling recursively did not change
/// any behaviour. Nested trees are exercised in `PaneTreeTests`.
@Suite("ColumnStacks")
struct ColumnStacksTests {
    /// The pane at a position in flat leaf order — how a positional expectation
    /// addresses a pane now that panes have identity.
    private func pane(_ stacks: ColumnStacks, _ index: Int) -> PaneID {
        stacks.paneIDs[index]
    }

    @Test("initialising pads or folds stacks to the column count")
    func normalisation() {
        #expect(ColumnStacks(columnCount: 3, stacks: [[1]]).stacks == [[1], [], []])
        // Shrinking to two columns must not lose windows: the overflow lands in
        // the last column rather than vanishing.
        #expect(ColumnStacks(columnCount: 2, stacks: [[1], [2], [3, 4]]).stacks == [[1], [2, 3, 4]])
        #expect(ColumnStacks(columnCount: 0).paneCount == 1)
        #expect(ColumnStacks(columnCount: 9).paneCount == LayoutEngine.maximumColumnCount)
    }

    @Test("every non-empty pane has exactly one active window")
    func activeInvariant() {
        let stacks = ColumnStacks(columnCount: 2, stacks: [[1, 2], []])
        #expect(stacks.activeWindow(inColumn: 0) == 1)
        #expect(stacks.activeWindow(inColumn: 1) == nil)

        // An active window that is not in its pane is repaired, not trusted.
        let bogus = ColumnStacks(columnCount: 1, stacks: [[1, 2]], active: [99])
        #expect(bogus.activeWindow(inColumn: 0) == 1)
    }

    @Test("every leaf gets an entry and nothing else does")
    func paneEntryInvariant() {
        // The invariant that lets `panes` be compared directly: keys and leaves
        // agree, so two stacks with the same membership are equal whatever order
        // they were built in.
        let stacks = ColumnStacks(columnCount: 3, stacks: [[1]])
        #expect(Set(stacks.panes.keys) == Set(stacks.tree.leafIDs))
        // A pane the tree does not have is dropped rather than carried as a ghost.
        let stray = ColumnStacks(tree: .columns(1, ids: [PaneID("a")]), panes: [PaneID("b"): [7]])
        #expect(stray.panes == [PaneID("a"): []])
        #expect(stray.allWindows.isEmpty)
    }

    @Test("a window can only live in one pane")
    func noDuplicates() {
        var stacks = ColumnStacks(columnCount: 2, stacks: [[1, 2], [2, 3]])
        #expect(stacks.stacks == [[1, 2], [3]])
        stacks.assign(1, to: pane(stacks, 1))
        #expect(stacks.stacks == [[2], [3, 1]])
        #expect(stacks.pane(of: 1) == pane(stacks, 1))
    }

    @Test("assign appends and activates; append leaves the active tab alone")
    func assignAndAppend() {
        var stacks = ColumnStacks(columnCount: 2, stacks: [[1, 2], []])
        stacks.append(9, to: pane(stacks, 0))
        // Tab order is stable — 9 goes to the end, and 1 stays raised.
        #expect(stacks.windows(inColumn: 0) == [1, 2, 9])
        #expect(stacks.activeWindow(inColumn: 0) == 1)
        stacks.assign(7, to: pane(stacks, 0))
        #expect(stacks.windows(inColumn: 0) == [1, 2, 9, 7])
        #expect(stacks.activeWindow(inColumn: 0) == 7)
    }

    @Test("promote raises a window without reordering the tabs")
    func promote() {
        var stacks = ColumnStacks(columnCount: 1, stacks: [[1, 2, 3]])
        stacks.promote(3)
        // This is the property that keeps tabs from jumping around under the
        // pointer: order is untouched, only the active window changed.
        #expect(stacks.stacks == [[1, 2, 3]])
        #expect(stacks.activeWindow(inColumn: 0) == 3)
        stacks.promote(99)
        #expect(stacks.activeWindow(inColumn: 0) == 3)
    }

    @Test("the flat order walks every tab of every pane, left to right")
    func flatOrderWalk() {
        var stacks = ColumnStacks(columnCount: 2, stacks: [[1, 2, 3], [4, 5]])
        // A → B → C → D → E: the walk crosses the pane boundary rather than
        // cycling within pane 0.
        var visited: [WindowID] = [1]
        while let next = stacks.adjacentWindow(to: visited.last!, forward: true) {
            visited.append(next)
        }
        #expect(visited == [1, 2, 3, 4, 5])

        var back: [WindowID] = [5]
        while let previous = stacks.adjacentWindow(to: back.last!, forward: false) {
            back.append(previous)
        }
        #expect(back == [5, 4, 3, 2, 1])

        // Stops rather than wraps at both ends — the caller beeps.
        #expect(stacks.adjacentWindow(to: 1, forward: false) == nil)
        #expect(stacks.adjacentWindow(to: 5, forward: true) == nil)
        // A window that is in no pane has no neighbour.
        #expect(stacks.adjacentWindow(to: 99, forward: true) == nil)

        // Focus has nothing to visit in an empty pane, so it is skipped —
        // unlike `shift`, which can land a window there.
        stacks = ColumnStacks(columnCount: 3, stacks: [[1], [], [2]])
        #expect(stacks.adjacentWindow(to: 1, forward: true) == 2)
        #expect(stacks.adjacentWindow(to: 2, forward: false) == 1)
    }

    @Test("shift moves a window along the flat order, crossing panes")
    func shiftAlongFlatOrder() {
        // Within a pane it is a reorder, and the moved window stays raised.
        var stacks = ColumnStacks(columnCount: 2, stacks: [[1, 2, 3], [4, 5]], active: [1, 4])
        let reordered = stacks.shift(1, forward: true)
        #expect(reordered)
        #expect(stacks.stacks == [[2, 1, 3], [4, 5]])
        #expect(stacks.activeWindow(inColumn: 0) == 1)

        // Right off the end of pane 0 makes it the *first* tab of pane 1.
        var rightward = ColumnStacks(columnCount: 2, stacks: [[1, 2, 3], [4, 5]], active: [3, 4])
        let crossedRight = rightward.shift(3, forward: true)
        #expect(crossedRight)
        #expect(rightward.stacks == [[1, 2], [3, 4, 5]])
        #expect(rightward.activeWindow(inColumn: 1) == 3)
        // The vacated pane falls back to a tab it still has.
        #expect(rightward.activeWindow(inColumn: 0) == 2)

        // Left off the start of pane 1 makes it the *last* tab of pane 0.
        var leftward = ColumnStacks(columnCount: 2, stacks: [[1, 2, 3], [4, 5]], active: [1, 4])
        let crossedLeft = leftward.shift(4, forward: false)
        #expect(crossedLeft)
        #expect(leftward.stacks == [[1, 2, 3, 4], [5]])
        #expect(leftward.activeWindow(inColumn: 0) == 4)
        #expect(leftward.activeWindow(inColumn: 1) == 5)

        // An empty middle pane is a legitimate destination: dropping a window
        // into one is exactly how the user fills it.
        var empty = ColumnStacks(columnCount: 3, stacks: [[1], [], [2]], active: [1, nil, 2])
        let intoEmpty = empty.shift(1, forward: true)
        #expect(intoEmpty)
        #expect(empty.stacks == [[], [1], [2]])
        #expect(empty.activeWindow(inColumn: 0) == nil)
        #expect(empty.activeWindow(inColumn: 1) == 1)

        // Both ends refuse, and a window in no pane refuses too.
        var edges = ColumnStacks(columnCount: 2, stacks: [[1], [2]])
        let offLeft = edges.shift(1, forward: false)
        let offRight = edges.shift(2, forward: true)
        let unknown = edges.shift(99, forward: true)
        #expect(!offLeft)
        #expect(!offRight)
        #expect(!unknown)
        #expect(edges.stacks == [[1], [2]])
    }

    @Test("arriving from another display enters the flat order at the near end")
    func entryFromAnotherDisplay() {
        let stacks = ColumnStacks(columnCount: 3, stacks: [[], [1, 2], [3]])
        // A pane is entered even when empty — a window can be dropped there…
        #expect(stacks.entryPane(forward: true) == pane(stacks, 0))
        #expect(stacks.entryPane(forward: false) == pane(stacks, 2))
        // …but focus skips to the first window there is.
        #expect(stacks.entryWindow(forward: true) == 1)
        #expect(stacks.entryWindow(forward: false) == 3)
        #expect(ColumnStacks(columnCount: 2).entryWindow(forward: true) == nil)
    }

    @Test("removing the active tab reveals its neighbour")
    func removeActive() {
        var stacks = ColumnStacks(columnCount: 1, stacks: [[1, 2, 3]], active: [2])
        stacks.remove(2)
        #expect(stacks.windows(inColumn: 0) == [1, 3])
        #expect(stacks.activeWindow(inColumn: 0) == 3)

        // Removing the last tab of a pane leaves it headless, not stale.
        var single = ColumnStacks(columnCount: 1, stacks: [[1]])
        single.remove(1)
        #expect(single.activeWindow(inColumn: 0) == nil)
    }

    @Test("removing a non-active tab does not change what is raised")
    func removeInactive() {
        var stacks = ColumnStacks(columnCount: 1, stacks: [[1, 2, 3]], active: [3])
        stacks.remove(1)
        #expect(stacks.activeWindow(inColumn: 0) == 3)
    }

    @Test("tabs can be reordered within a pane")
    func reorder() {
        var stacks = ColumnStacks(columnCount: 1, stacks: [[1, 2, 3]], active: [1])
        stacks.move(3, toIndex: 0)
        #expect(stacks.stacks == [[3, 1, 2]])
        // Reordering must not change which window is raised.
        #expect(stacks.activeWindow(inColumn: 0) == 1)
        stacks.move(3, toIndex: 99)
        #expect(stacks.stacks == [[1, 2, 3]])
    }

    @Test("assign into a slot of another pane inserts there and raises it")
    func assignIntoSlot() {
        var stacks = ColumnStacks(columnCount: 2, stacks: [[1, 2], [3, 4, 5]], active: [2, 3])
        stacks.assign(2, to: pane(stacks, 1), slot: 1)
        #expect(stacks.stacks == [[1], [3, 2, 4, 5]])
        #expect(stacks.activeWindow(inColumn: 1) == 2)
        // The pane it left shows its neighbour rather than going headless.
        #expect(stacks.activeWindow(inColumn: 0) == 1)
        // Out-of-range slots clamp; nil appends, as a drop on the pane body does.
        stacks.assign(1, to: pane(stacks, 1), slot: 99)
        #expect(stacks.stacks == [[], [3, 2, 4, 5, 1]])
        stacks.assign(4, to: pane(stacks, 0), slot: -3)
        #expect(stacks.stacks == [[4], [3, 2, 5, 1]])
    }

    @Test("a slot within the same pane counts gaps as drawn, the dragged tab included")
    func reorderBySlot() {
        let start = ColumnStacks(columnCount: 1, stacks: [[1, 2, 3, 4]], active: [1])
        // Tab 2 dragged to the gap after 3 (slot 3) lands after 3.
        var stacks = start
        stacks.assign(2, to: pane(stacks, 0), slot: 3)
        #expect(stacks.stacks == [[1, 3, 2, 4]])
        // Leftwards, to the very front.
        stacks = start
        stacks.assign(3, to: pane(stacks, 0), slot: 0)
        #expect(stacks.stacks == [[3, 1, 2, 4]])
        // Both gaps beside the tab itself leave the order alone.
        for slot in [1, 2] {
            stacks = start
            stacks.assign(2, to: pane(stacks, 0), slot: slot)
            #expect(stacks.stacks == start.stacks)
        }
        // To the end, and the dragged tab becomes the raised one.
        stacks = start
        stacks.assign(1, to: pane(stacks, 0), slot: 4)
        #expect(stacks.stacks == [[2, 3, 4, 1]])
        #expect(stacks.activeWindow(inColumn: 0) == 1)
    }

    @Test("reconcile drops dead windows and adopts new ones into the emptiest pane")
    func reconcile() {
        var stacks = ColumnStacks(columnCount: 2, stacks: [[1, 2], [3]], active: [1, 3])
        stacks.reconcile(withLiveWindows: [1, 2, 3, 7], adoptNew: true)
        // 7 joins pane 1 (fewer windows) and becomes active there; pane 0 is
        // untouched, including which of its tabs is raised.
        #expect(stacks.stacks == [[1, 2], [3, 7]])
        #expect(stacks.activeWindow(inColumn: 0) == 1)
        #expect(stacks.activeWindow(inColumn: 1) == 7)

        // A closed window is dropped, and the pane falls back to a live tab.
        var withDeath = ColumnStacks(columnCount: 2, stacks: [[1, 2], [3]], active: [2, 3])
        withDeath.reconcile(withLiveWindows: [1, 3], adoptNew: false)
        #expect(withDeath.stacks == [[1], [3]])
        #expect(withDeath.activeWindow(inColumn: 0) == 1)

        var strict = ColumnStacks(columnCount: 2, stacks: [[1], []])
        strict.reconcile(withLiveWindows: [1, 5], adoptNew: false)
        #expect(strict.stacks == [[1], []])
    }

    @Test("a window that comes back returns to the pane it left")
    func reconcileReturnsToPane() {
        var stacks = ColumnStacks(columnCount: 3, stacks: [[1], [2, 3], []])
        stacks.reconcile(withLiveWindows: [1, 2], adoptNew: true)
        #expect(stacks.stacks == [[1], [2], []])
        // Pane 2 is the emptiest, and would have been the answer without the memory.
        // Not a new window either, so it returns with adoption off.
        stacks.reconcile(withLiveWindows: [1, 2, 3], adoptNew: false)
        #expect(stacks.stacks == [[1], [2, 3], []])

        // Its pane has been closed since: adopted like any other.
        stacks.reconcile(withLiveWindows: [1, 2], adoptNew: true)
        stacks.closePane(stacks.paneIDs[1])
        stacks.reconcile(withLiveWindows: [1, 2, 3], adoptNew: true)
        #expect(stacks.stacks == [[1, 2], [3]])
    }

    @Test("a window the user took out is not put back")
    func reconcileForgetsRemoved() {
        var detached = ColumnStacks(columnCount: 2, stacks: [[1], [2, 3]])
        detached.reconcile(withLiveWindows: [1, 2], adoptNew: false)
        detached.reconcile(withLiveWindows: [1, 2, 3], adoptNew: false)
        detached.remove(3)
        detached.reconcile(withLiveWindows: [1, 2, 3], adoptNew: false)
        #expect(detached.stacks == [[1], [2]])
    }

    @Test("a floating window joining or leaving leaves its pane showing what is in front")
    func reconcileFloating() {
        var stacks = ColumnStacks(columnCount: 1, stacks: [[1, 2]], active: [1])
        // Behind the pane's window: a tab, but not the raised one.
        stacks.reconcile(withLiveWindows: [1, 2, 9], adoptNew: true, floating: [9], frontToBack: [1, 9, 2])
        #expect(stacks.stacks == [[1, 2, 9]])
        #expect(stacks.activeWindow(inColumn: 0) == 1)

        // In front: a dialog that just opened.
        stacks.reconcile(withLiveWindows: [1, 2, 9, 8], adoptNew: true, floating: [9, 8], frontToBack: [8, 1, 9, 2])
        #expect(stacks.activeWindow(inColumn: 0) == 8)

        // Closed again: what it stood over, not the tab next to it.
        stacks.reconcile(withLiveWindows: [1, 2, 9], adoptNew: true, floating: [9, 8], frontToBack: [1, 9, 2])
        #expect(stacks.activeWindow(inColumn: 0) == 1)
    }

    @Test("adoption ties keep the earliest pane in flat order")
    func adoptionTieBreak() {
        // Two empty panes: dictionary iteration order must not decide which one a
        // new window joins, or adoption would be unstable between refreshes.
        for _ in 0..<8 {
            var stacks = ColumnStacks(columnCount: 3, stacks: [[1], [], []])
            stacks.reconcile(withLiveWindows: [1, 2], adoptNew: true)
            #expect(stacks.stacks == [[1], [2], []])
        }
    }

    @Test("resize takes a fractions change and refuses a shape change")
    func resize() {
        var stacks = ColumnStacks(columnCount: 2, stacks: [[1, 2], [3]], active: [2, 3])
        let before = stacks
        // Same leaves, different shares: adopted, and membership is untouched.
        let widened = PaneNode.columns(2, ids: stacks.paneIDs, fractions: [0.8, 0.2])
        let resized = stacks.resize(to: widened)
        #expect(resized)
        #expect(stacks.tree == widened)
        #expect(stacks.panes == before.panes)
        #expect(stacks.active == before.active)

        // A different leaf set would mean silently deciding where the orphaned
        // windows go, which is `closePane`'s job and not this one's.
        var refuser = stacks
        let unrelated = refuser.resize(to: .columns(3))
        #expect(!unrelated)
        #expect(refuser == stacks)
        // Even dropping a leaf this tree *does* have is refused.
        let dropped = refuser.resize(to: .leaf(refuser.paneIDs[0]))
        #expect(!dropped)
        #expect(refuser == stacks)
    }

    @Test("removing a window clears it from every pane")
    func remove() {
        var stacks = ColumnStacks(columnCount: 2, stacks: [[1, 2], [3]])
        stacks.remove(2)
        #expect(stacks.stacks == [[1], [3]])
        #expect(stacks.pane(of: 2) == nil)
    }
}

@Suite("MembershipRestore")
struct MembershipRestoreTests {
    private func snapshot(_ id: WindowID, _ bundle: String, _ title: String) -> WindowSnapshot {
        WindowSnapshot(windowID: id, bundleID: bundle, title: title)
    }

    /// A tree of `count` columns with predictable pane ids, so a persisted map can
    /// be written out by hand.
    private func columns(_ count: Int) -> (tree: PaneNode, ids: [PaneID]) {
        let ids = (0..<count).map { PaneID("pane-\($0)") }
        return (.columns(count, ids: ids), ids)
    }

    @Test("exact bundle-and-title matches restore to their original panes")
    func exactMatch() {
        let (tree, ids) = columns(2)
        let persisted: [PaneID: [WindowIdentity]] = [
            ids[0]: [WindowIdentity(bundleID: "com.firefox", titleHint: "Docs")],
            ids[1]: [WindowIdentity(bundleID: "com.terminal", titleHint: "zsh")],
        ]
        let live = [snapshot(11, "com.terminal", "zsh"), snapshot(12, "com.firefox", "Docs")]
        let stacks = MembershipRestore.stacks(from: persisted, tree: tree, live: live)
        #expect(stacks.stacks == [[12], [11]])
    }

    @Test("a renamed window still restores via its bundle ID")
    func bundleFallback() {
        let (tree, ids) = columns(1)
        let persisted = [ids[0]: [WindowIdentity(bundleID: "com.firefox", titleHint: "Old title")]]
        let live = [snapshot(20, "com.firefox", "Completely different")]
        #expect(MembershipRestore.stacks(from: persisted, tree: tree, live: live).stacks == [[20]])
    }

    @Test("each live window is claimed at most once")
    func noDoubleClaim() {
        let (tree, ids) = columns(2)
        let persisted: [PaneID: [WindowIdentity]] = [
            ids[0]: [WindowIdentity(bundleID: "com.firefox", titleHint: "A")],
            ids[1]: [WindowIdentity(bundleID: "com.firefox", titleHint: "B")],
        ]
        // Only one Firefox window came back — the second pane stays empty
        // rather than duplicating it.
        let live = [snapshot(30, "com.firefox", "A")]
        let stacks = MembershipRestore.stacks(from: persisted, tree: tree, live: live)
        #expect(stacks.stacks == [[30], []])
    }

    @Test("windows with no persisted entry are left for adoption")
    func unmatchedLiveWindows() {
        let (tree, ids) = columns(2)
        let persisted = [ids[0]: [WindowIdentity(bundleID: "com.firefox", titleHint: "A")]]
        let live = [snapshot(40, "com.firefox", "A"), snapshot(41, "com.newapp", "X")]
        let stacks = MembershipRestore.stacks(from: persisted, tree: tree, live: live)
        #expect(stacks.allWindows == [40])
    }

    @Test("round-trip through identities preserves pane shape, nesting included")
    func roundTrip() {
        let snapshots: [WindowID: WindowSnapshot] = [
            1: snapshot(1, "com.a", "one"),
            2: snapshot(2, "com.b", "two"),
            3: snapshot(3, "com.c", "three"),
        ]
        // A nested tree, not a flat one: restore has to key on the leaf rather than
        // on a position that nesting has made meaningless.
        let top = PaneID("top"), bottom = PaneID("bottom"), right = PaneID("right")
        let tree = PaneNode.split(axis: .horizontal, fractions: [0.5, 0.5], children: [
            .split(axis: .vertical, fractions: [0.5, 0.5], children: [.leaf(top), .leaf(bottom)]),
            .leaf(right),
        ])
        let stacks = ColumnStacks(tree: tree, panes: [top: [1], bottom: [2], right: [3]])
        let identities = MembershipRestore.identities(from: stacks, snapshots: snapshots)
        let restored = MembershipRestore.stacks(
            from: identities, tree: tree, live: Array(snapshots.values)
        )
        #expect(restored.panes == stacks.panes)
    }
}
