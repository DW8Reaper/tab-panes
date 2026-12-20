import CoreGraphics

/// The gaps between a header's tabs, as a dragged tab sees them.
///
/// A **slot** is a gap as drawn: 0 before the first tab, `count` after the last. It is
/// what `ColumnStacks.assign(_:to:slot:)` takes, and it is counted over the tabs as they
/// stand *before* the drop — the dragged tab included, since it stays drawn in place
/// until the drop moves it.
public enum TabSlots {
    /// The slot under `x`, given the drawn tabs' rects in order and the index of the
    /// `first` of them — an overflowing strip hides tabs at either end (`TabStrip`).
    ///
    /// Only gaps beside a drawn tab. The pane's own start and end, when tabs are hidden
    /// there, are what the overflow buttons stand for, and the caller knows where those
    /// are. With nothing drawn at all the end is the only answer there is.
    public static func slot(atX x: CGFloat, drawn: [CGRect], first: Int = 0, total: Int) -> Int {
        drawn.isEmpty ? total : first + drawn.filter { $0.midX < x }.count
    }

    /// Where the insertion bar for `slot` is centred: in the gap before that tab, after
    /// the last drawn one, or at `emptyX` in a header with none.
    public static func indicatorX(
        slot: Int,
        drawn: [CGRect],
        first: Int = 0,
        spacing: CGFloat,
        emptyX: CGFloat
    ) -> CGFloat {
        if drawn.indices.contains(slot - first) { return drawn[slot - first].minX - spacing / 2 }
        if let last = drawn.last { return last.maxX + spacing / 2 }
        return emptyX
    }
}

extension ColumnStacks {
    /// Whether dropping `windowID` on `pane` would leave everything as it is: onto its
    /// own pane's body (`slot` nil), or into either gap beside its own tab. A drop that
    /// changes nothing should not refresh, raise or log a move.
    public func dropChangesNothing(_ windowID: WindowID, to pane: PaneID, slot: Int?) -> Bool {
        guard self.pane(of: windowID) == pane else { return false }
        guard let slot else { return true }
        var after = self
        after.assign(windowID, to: pane, slot: slot)
        return after.windows(inPane: pane) == windows(inPane: pane)
    }
}
