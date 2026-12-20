import Foundation

/// Every space's pane membership, which pane has focus, and which windows the user
/// has claimed for a space their frame has not reached yet.
///
/// This is the state `TabController` mutated in place from two dozen sites, each
/// re-stating a rule by hand — "a window lives in one pane of one space", "a closed
/// pane must not stay focused", "a detach drops the claim". The rules live here
/// now, in mutating methods that are tested without a desktop, and the dictionaries
/// can only be changed through them.
///
/// Deliberately **not** in here: layouts. A `LayoutResult` is geometry derived from
/// this model and the displays, recomputed every refresh — a cache with its own
/// reason to change, which stays with the controller.
public struct SpaceModel: Equatable, Sendable {
    /// The authority for each space's shape and membership. `settings.layout` is
    /// only where it is saved.
    public private(set) var stacks: [SpaceKey: ColumnStacks] = [:]
    /// The pane the user last acted in, per space. May be absent; see
    /// `effectiveFocusedPane`.
    public private(set) var focusedPane: [SpaceKey: PaneID] = [:]
    /// Windows explicitly assigned to a space their frame is not on yet. The
    /// assignment outranks geometry until the frame agrees — never on a timer,
    /// because a staged app needs several passes to get there.
    public private(set) var claims: [WindowID: SpaceKey] = [:]

    public init() {}

    public subscript(key: SpaceKey) -> ColumnStacks? { stacks[key] }

    // MARK: - Reading

    /// The space whose panes hold `windowID`. A window is in at most one pane of one
    /// space, so the first hit is the only hit.
    public func owner(of windowID: WindowID) -> SpaceKey? {
        stacks.first { $0.value.pane(of: windowID) != nil }?.key
    }

    /// Where `windowID` sits, searched across every space.
    public func location(of windowID: WindowID) -> PaneLocation? {
        stacks.lazy.compactMap { $0.value.location(of: windowID, in: $0.key) }.first
    }

    /// The pane to highlight: the explicit one if it still exists, else the pane of
    /// the front-most window in `zOrder`, else the first pane when there are any
    /// windows at all. A freshly restored layout has had nothing clicked yet, and
    /// without the fallback every pane would render unfocused.
    public func effectiveFocusedPane(for key: SpaceKey, zOrder: [WindowID]) -> PaneID? {
        guard let paneStacks = stacks[key] else { return nil }
        if let explicit = focusedPane[key], paneStacks.tree.contains(explicit) { return explicit }
        for windowID in zOrder {
            if let pane = paneStacks.pane(of: windowID) { return pane }
        }
        return paneStacks.allWindows.isEmpty ? nil : paneStacks.paneIDs.first
    }

    // MARK: - Writing

    /// Stores an edited copy of one space's stacks. Drops a focused pane the edit
    /// removed, so no caller has to remember to.
    public mutating func update(_ key: SpaceKey, to paneStacks: ColumnStacks) {
        stacks[key] = paneStacks
        if let focused = focusedPane[key], !paneStacks.tree.contains(focused) {
            focusedPane[key] = nil
        }
    }

    /// Edits one space's stacks in place. Returns nil, changing nothing, when the
    /// space has no stacks.
    @discardableResult
    public mutating func modify<Result>(_ key: SpaceKey, _ edit: (inout ColumnStacks) -> Result) -> Result? {
        guard var paneStacks = stacks[key] else { return nil }
        let result = edit(&paneStacks)
        update(key, to: paneStacks)
        return result
    }

    /// Replaces every space at once — the result of a re-home, which is computed over
    /// all of them together.
    public mutating func replaceAll(_ newStacks: [SpaceKey: ColumnStacks]) {
        stacks = newStacks
        // Same repair as `update`, and only that: focus on a space the result does not
        // mention is left alone, as it was before this type existed.
        focusedPane = focusedPane.filter { key, pane in newStacks[key]?.tree.contains(pane) ?? true }
    }

    public mutating func focus(_ pane: PaneID?, in key: SpaceKey) {
        focusedPane[key] = pane
    }

    /// The user's explicit "this window goes in that pane": out of every other
    /// space, into `pane` as its active tab, the pane focused, and the window
    /// claimed for `key` until its frame gets there.
    ///
    /// Returns the spaces the window left, for the log, or nil — changing nothing —
    /// when `key` has no such pane. `slot` is `ColumnStacks.assign`'s: a gap between
    /// tabs as drawn, or nil for the end.
    @discardableResult
    public mutating func assign(_ windowID: WindowID, to pane: PaneID, in key: SpaceKey, slot: Int? = nil) -> [SpaceKey]? {
        guard var paneStacks = stacks[key], paneStacks.tree.contains(pane) else { return nil }
        let left = removeEverywhere(windowID, except: key)
        paneStacks.assign(windowID, to: pane, slot: slot)
        update(key, to: paneStacks)
        focusedPane[key] = pane
        claims[windowID] = key
        return left
    }

    /// Takes the window out of every space and drops any claim on it — the user has
    /// changed their mind, and a standing claim would have the next refresh re-adopt
    /// it. Returns whether any space held it.
    @discardableResult
    public mutating func detach(_ windowID: WindowID) -> Bool {
        claims[windowID] = nil
        return !removeEverywhere(windowID).isEmpty
    }

    /// Removes the window from every space but `except`, returning the ones that
    /// held it, in no particular order.
    @discardableResult
    public mutating func removeEverywhere(_ windowID: WindowID, except: SpaceKey? = nil) -> [SpaceKey] {
        let holders = stacks.filter { $0.key != except && $0.value.pane(of: windowID) != nil }.map(\.key)
        for key in holders { modify(key) { $0.remove(windowID) } }
        return holders
    }

    // MARK: - Claims

    public mutating func releaseClaim(on windowID: WindowID) {
        claims[windowID] = nil
    }

    /// Releases each claim `isSettled` says has come true — or that names a window
    /// that is gone. Per window, so a wake that moved several does not release them
    /// all on the first one to arrive.
    public mutating func releaseClaims(where isSettled: (WindowID, SpaceKey) -> Bool) {
        claims = claims.filter { !isSettled($0.key, $0.value) }
    }

    /// Any claim outstanding when the displays went is meaningless: a claim says
    /// where a window was *going*, and where every window is has just been decided.
    public mutating func releaseAllClaims() {
        claims.removeAll()
    }

    /// Forgets focus on spaces of displays no longer attached. Membership is kept —
    /// it is the thing a wake or a replug is protecting.
    public mutating func forgetFocus(onDisplaysOtherThan attached: Set<String>) {
        focusedPane = focusedPane.filter { attached.contains($0.key.displayUUID) }
    }
}
