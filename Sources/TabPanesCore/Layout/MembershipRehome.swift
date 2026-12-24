import CoreGraphics
import Foundation

/// Rebuilds pane membership from where macOS has actually left the windows.
///
/// `ColumnStacks.reconcile` has no geometry in it at all: it drops whatever is no
/// longer on a space and adopts anything new into the pane with the *fewest
/// windows*. That is right for a window appearing while the desktop is stable, and
/// badly wrong the moment a display goes away — the surviving space then re-adopts
/// every window macOS shuffled onto it, into panes chosen by tab count rather
/// than by where anything actually is. This is the geometry-aware counterpart,
/// used once after the display set has settled again.
///
/// Pure and AppKit-free: the caller resolves each window's landing spot from
/// display and pane geometry, and everything here is the bookkeeping over that.
public enum MembershipRehome {
    /// Where one live window has ended up, resolved by the caller from geometry.
    public struct Landing: Equatable, Sendable {
        public let windowID: WindowID
        /// The current space of the display the window is now on.
        public let key: SpaceKey
        /// The nearest pane of that space.
        public let pane: PaneID

        public init(windowID: WindowID, key: SpaceKey, pane: PaneID) {
            self.windowID = windowID
            self.key = key
            self.pane = pane
        }
    }

    public struct Result: Equatable, Sendable {
        public let stacks: [SpaceKey: ColumnStacks]
        /// Windows whose owning space changed — the ones needing a claim, because
        /// their frames have not caught up with their new space yet.
        public let moved: Set<WindowID>

        public init(stacks: [SpaceKey: ColumnStacks], moved: Set<WindowID>) {
            self.stacks = stacks
            self.moved = moved
        }
    }

    /// - Parameters:
    ///   - landings: one per live, tab-eligible window on a tabbed space. Windows
    ///     that are absent are left exactly where they are — they are on another
    ///     desktop, not gone.
    ///   - previous: membership as it stood before the displays changed.
    ///   - trees: the tiling tree of each landing space, which is what resolves a
    ///     landing whose pane no longer exists.
    public static func apply(
        landings: [Landing],
        to previous: [SpaceKey: ColumnStacks],
        trees: [SpaceKey: PaneNode]
    ) -> Result {
        func tree(for key: SpaceKey) -> PaneNode {
            trees[key] ?? previous[key]?.tree ?? .columns(1)
        }
        // Pane ids are stable, so a landing normally names a pane that is still
        // there — the caller resolved it from the space's *current* geometry. The
        // fallback is for the case where it did not: the last pane in flat order,
        // which is where "clamp to the last column" used to put an out-of-range one.
        func resolvedPane(of landing: Landing) -> PaneID {
            let tree = tree(for: landing.key)
            if tree.contains(landing.pane) { return landing.pane }
            return tree.leafIDs.last ?? landing.pane
        }

        // Where each window is now, plus its position in its space's flat tab
        // order — which is what keeps a group of windows arriving together from
        // a vanished display in the order they were in.
        var currentKey: [WindowID: SpaceKey] = [:]
        var currentPane: [WindowID: PaneID] = [:]
        var currentFlatIndex: [WindowID: Int] = [:]
        for (key, stacks) in previous {
            for (index, windowID) in stacks.allWindows.enumerated() {
                currentFlatIndex[windowID] = index
            }
            for pane in stacks.paneIDs {
                for windowID in stacks.windows(inPane: pane) {
                    currentKey[windowID] = key
                    currentPane[windowID] = pane
                }
            }
        }

        // A window that came back where it was is left strictly alone, tab
        // position included. That is the overwhelmingly common case — an unlock
        // where every display returned — so the usual outcome is no change at all.
        let changed = landings.filter { landing in
            currentKey[landing.windowID] != landing.key
                || currentPane[landing.windowID] != resolvedPane(of: landing)
        }
        guard !changed.isEmpty else { return Result(stacks: previous, moved: []) }

        // Panes have no natural order of their own, so the flat leaf order of the
        // target space is what a landing sorts by — the same order the tab bars and
        // the keyboard walk use.
        func paneOrder(of landing: Landing) -> Int {
            tree(for: landing.key).leafIDs.firstIndex(of: resolvedPane(of: landing)) ?? .max
        }
        let ordered = changed.sorted { lhs, rhs in
            let lhsKey = (lhs.key.displayUUID, lhs.key.spaceUUID)
            let rhsKey = (rhs.key.displayUUID, rhs.key.spaceUUID)
            if lhsKey != rhsKey { return lhsKey < rhsKey }
            if paneOrder(of: lhs) != paneOrder(of: rhs) { return paneOrder(of: lhs) < paneOrder(of: rhs) }
            // A window with no previous space sorts last: it has no order to keep.
            let lhsIndex = currentFlatIndex[lhs.windowID] ?? .max
            let rhsIndex = currentFlatIndex[rhs.windowID] ?? .max
            if lhsIndex != rhsIndex { return lhsIndex < rhsIndex }
            return lhs.windowID < rhs.windowID
        }

        // Worked on the raw dictionaries, then handed back to `ColumnStacks.init` at
        // the end, so `deduplicate` and `repairActive` enforce the invariants in
        // the one place that owns them.
        var panes = previous.mapValues(\.panes)
        let actives = previous.mapValues(\.active)
        var touched: Set<SpaceKey> = []

        for landing in ordered {
            // `Array(…)` on both loops: these mutate the dictionaries they walk, and
            // a live `keys` view over one of them is not safe to iterate through that.
            for key in Array(panes.keys)
            where panes[key]?.values.contains(where: { $0.contains(landing.windowID) }) == true {
                for pane in Array(panes[key]!.keys) {
                    panes[key]![pane]?.removeAll { $0 == landing.windowID }
                }
                touched.insert(key)
            }
            panes[landing.key, default: [:]][resolvedPane(of: landing), default: []].append(landing.windowID)
            // The window is appended, and the pane's active tab is left as it was:
            // an arrival becomes active only when the pane had nobody, which
            // `repairActive` does on its own.
            touched.insert(landing.key)
        }

        var result = previous
        for key in touched {
            result[key] = ColumnStacks(
                tree: tree(for: key),
                panes: panes[key] ?? [:],
                active: actives[key] ?? [:],
                departed: previous[key]?.departed ?? [:]
            )
        }
        return Result(
            stacks: result,
            moved: Set(changed.filter { currentKey[$0.windowID] != $0.key }.map(\.windowID))
        )
    }
}
