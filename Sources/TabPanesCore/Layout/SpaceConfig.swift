import CoreGraphics
import Foundation

/// Identifies one Space on one display. Config is keyed by this so it survives
/// reboots, app relaunches and display reconnects — unlike Space *indices*,
/// which macOS renumbers freely.
public struct SpaceKey: Codable, Hashable, Sendable, CustomStringConvertible {
    public var displayUUID: String
    public var spaceUUID: String

    public init(displayUUID: String, spaceUUID: String) {
        self.displayUUID = displayUUID
        self.spaceUUID = spaceUUID
    }

    public var description: String {
        "\(displayUUID.prefix(8))…/\(spaceUUID.prefix(8))…"
    }
}

public enum SpaceMode: String, Codable, Sendable, CaseIterable {
    /// Hands off: macOS behaves exactly as it does without this app.
    case native
    /// Columns, tab bars, stacking.
    case tabbed
}

/// The tiling tree as it goes to disk: a **struct, not an indirect enum**, so
/// Codable synthesis works and the file stays hand-editable.
///
/// A leaf has `windows` and no `axis`; a split has `axis`, `fractions` and
/// `children`. Every field past `id` is optional so a partially hand-written entry
/// still loads — see `SpaceSettings.init(from:)` for why a strict decode here would
/// be a much bigger problem than a wrong layout.
public struct PersistedPane: Codable, Equatable, Sendable {
    public var id: String
    /// Nil for a leaf.
    public var axis: String?
    public var fractions: [Double]?
    public var children: [PersistedPane]?
    /// Leaf membership as durable identities, for restore on relaunch.
    public var windows: [WindowIdentity]?

    public init(
        id: String,
        axis: String? = nil,
        fractions: [Double]? = nil,
        children: [PersistedPane]? = nil,
        windows: [WindowIdentity]? = nil
    ) {
        self.id = id
        self.axis = axis
        self.fractions = fractions
        self.children = children
        self.windows = windows
    }

    /// Decoded leniently for the same reason as everything else in this file: a
    /// throwing decode quarantines the whole config.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        axis = try container.decodeIfPresent(String.self, forKey: .axis)
        fractions = try container.decodeIfPresent([Double].self, forKey: .fractions)
        children = try container.decodeIfPresent([PersistedPane].self, forKey: .children)
        windows = try container.decodeIfPresent([WindowIdentity].self, forKey: .windows)
    }

    public init(tree: PaneNode, windows: [PaneID: [WindowIdentity]]) {
        switch tree {
        case .leaf(let id):
            self.init(id: id.raw, windows: windows[id] ?? [])
        case .split(let axis, let fractions, let children):
            self.init(
                // A split's own id is never referred to, but writing one keeps
                // every node in the file the same shape.
                id: "split",
                axis: axis.rawValue,
                fractions: fractions,
                children: children.map { PersistedPane(tree: $0, windows: windows) }
            )
        }
    }

    /// The live tree, or nil when the file describes something pathological.
    ///
    /// Depth is the one thing rejected outright: a hand-edited or corrupt file must
    /// not be able to produce a layout the app then tries to tile. The caller falls
    /// back to a default shape, which is a visible, recoverable outcome — unlike
    /// quarantining the config, which would discard every other space's layout too.
    public func paneTree(depth: Int = 1) -> PaneNode? {
        guard depth <= PaneNode.maximumDepth else { return nil }
        let leaf = PaneNode.leaf(PaneID(id.isEmpty ? UUID().uuidString : id))
        guard let axis = axis.flatMap(PaneAxis.init(rawValue:)), let children, !children.isEmpty else {
            return leaf
        }
        let resolved = children.compactMap { $0.paneTree(depth: depth + 1) }
        guard resolved.count == children.count else { return nil }
        // A split of one is not a split; collapse rather than lose the child.
        guard resolved.count > 1 else { return resolved[0] }
        return .split(
            axis: axis,
            fractions: LayoutEngine.normalizedFractions(fractions ?? [], count: resolved.count),
            children: resolved
        )
    }

    public func windowsByPane() -> [PaneID: [WindowIdentity]] {
        if let children, !children.isEmpty {
            return children.reduce(into: [:]) { result, child in
                result.merge(child.windowsByPane()) { first, _ in first }
            }
        }
        guard let windows, !windows.isEmpty else { return [:] }
        return [PaneID(id): windows]
    }

    /// True when nothing here was chosen by hand — a bare pane holding nothing.
    /// `Configuration.pruneUnconfigured` uses this to tell a space the user shaped
    /// from one they merely visited.
    public var isUnconfigured: Bool {
        (children?.isEmpty ?? true) && (windows?.isEmpty ?? true)
    }
}

/// Per-space, per-display settings.
public struct SpaceSettings: Codable, Equatable, Sendable {
    public var mode: SpaceMode
    /// The tiling tree and its per-pane membership. Nil for a space that has never
    /// been shaped, which then starts as `columnCount` columns.
    public var layout: PersistedPane?

    // Pre-schema-3 shape. Still decoded so `ConfigStore.migrate` can rewrite it
    // into `layout`, and deliberately not encoded any more — see `encode(to:)`.
    public var columnCount: Int
    public var fractions: [Double]
    public var columns: [[WindowIdentity]]

    public init(
        mode: SpaceMode = .native,
        layout: PersistedPane? = nil,
        columnCount: Int = 2,
        fractions: [Double] = [],
        columns: [[WindowIdentity]] = []
    ) {
        self.mode = mode
        self.layout = layout
        self.columnCount = columnCount
        self.fractions = fractions
        self.columns = columns
    }

    /// Every field decoded leniently, with its default as the fallback.
    ///
    /// This type had the *synthesised* decode until `layout` was added, which made
    /// it the sharpest edge in the file: a missing key fails the whole decode, a
    /// failed decode quarantines the config, and quarantining the config discards
    /// every saved per-space layout there is. Adding a field to `SpaceSettings`
    /// without this would have silently destroyed exactly the thing it was adding.
    /// Same shape as `LayoutMetrics.init(from:)` and `Configuration.init(from:)`.
    ///
    /// Spelled out rather than synthesised: providing both `init(from:)` and
    /// `encode(to:)` means Swift generates no `CodingKeys` at all, and the legacy
    /// keys have to stay listed here for the migration to find them.
    private enum CodingKeys: String, CodingKey {
        case mode, layout, columnCount, fractions, columns
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = SpaceSettings()
        mode = try container.decodeIfPresent(SpaceMode.self, forKey: .mode) ?? fallback.mode
        layout = try container.decodeIfPresent(PersistedPane.self, forKey: .layout) ?? fallback.layout
        columnCount = try container.decodeIfPresent(Int.self, forKey: .columnCount) ?? fallback.columnCount
        fractions = try container.decodeIfPresent([Double].self, forKey: .fractions) ?? fallback.fractions
        columns = try container.decodeIfPresent([[WindowIdentity]].self, forKey: .columns) ?? fallback.columns
    }

    /// The legacy trio is read but never written back: once `migrate` has folded it
    /// into `layout` there is one authority for a space's shape, and leaving a stale
    /// copy on disk would invite the two to disagree.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encodeIfPresent(layout, forKey: .layout)
    }

    /// The tree to start this space from. Freshly generated pane ids when there is
    /// nothing saved, so call it once per space and keep the result.
    public func paneTree() -> PaneNode {
        layout?.paneTree() ?? .columns(columnCount)
    }

    /// How many panes sit side by side at the top level — what the status icon
    /// describes before the live model exists.
    public var topLevelColumnCount: Int {
        layout?.paneTree()?.topLevelColumnCount ?? max(1, min(LayoutEngine.maximumColumnCount, columnCount))
    }

    public static let `default` = SpaceSettings()
}

/// Pane membership for one space, plus the tiling tree that orders the panes.
///
/// Three separate ideas, deliberately not conflated:
///   * **the tree** — how the panes divide the display, and the only place
///     fractions live.
///   * **order** — the order tabs appear in *within* a pane. Stable: it changes
///     only when the user adds, removes or moves a window. Tabs that reshuffle
///     themselves every time you click one are unusable.
///   * **active** — which window of the pane is raised. Changes on every tab
///     switch and affects z-order only.
///
/// All membership mutation goes through here, so the invariants — a window in at
/// most one pane, exactly one active window per non-empty pane, an entry for every
/// leaf and none for anything else — hold in one place.
///
/// Keyed by `PaneID` rather than by a column integer: see `PaneID` for why
/// positional indices cannot survive a recursive split.
public struct ColumnStacks: Equatable, Sendable {
    /// How the panes divide the space, and the fractions between them.
    public private(set) var tree: PaneNode
    /// Stable per-pane display order. Exactly one entry per leaf of `tree`.
    public private(set) var panes: [PaneID: [WindowID]]
    /// The raised window of each non-empty pane.
    public private(set) var active: [PaneID: WindowID]
    /// The pane each window was in when `reconcile` dropped it, so one that comes back —
    /// restored from the Dock, or floating with floating tabs switched on again — returns
    /// there. Session-only, and never pruned: a minimized window is absent from the
    /// inventory exactly like a closed one, and an entry costs a few bytes.
    public private(set) var departed: [WindowID: PaneID]

    public init(
        tree: PaneNode,
        panes: [PaneID: [WindowID]] = [:],
        active: [PaneID: WindowID] = [:],
        departed: [WindowID: PaneID] = [:]
    ) {
        self.tree = tree
        self.panes = panes
        self.active = active
        self.departed = departed
        normalize()
    }

    /// A single-level horizontal tree of `count` columns — the shape every space
    /// had before splits existed. Membership is mapped positionally, so this is
    /// also what migration and the tests build from.
    public init(columnCount: Int, stacks: [[WindowID]] = [], active: [WindowID?] = []) {
        let count = max(1, min(LayoutEngine.maximumColumnCount, columnCount))
        let ids = (0..<count).map { _ in PaneID.generate() }
        var panes: [PaneID: [WindowID]] = [:]
        var actives: [PaneID: WindowID] = [:]
        for (index, id) in ids.enumerated() {
            panes[id] = index < stacks.count ? stacks[index] : []
            if index < active.count, let window = active[index] { actives[id] = window }
        }
        // Folding to fewer columns must not lose windows: overflow joins the last.
        if stacks.count > count, let last = ids.last {
            panes[last, default: []].append(contentsOf: stacks.dropFirst(count).flatMap { $0 })
        }
        self.init(tree: .columns(count, ids: ids), panes: panes, active: actives)
    }

    // MARK: - Reading

    /// Leaves in flat order — depth first, children in order, which reads as
    /// left-to-right then top-to-bottom.
    public var paneIDs: [PaneID] { tree.leafIDs }
    public var paneCount: Int { paneIDs.count }

    /// Every window in flat pane order. This is the *flat order* the directional
    /// shortcuts walk: from pane 2 tab 2, one step left is pane 2 tab 1, and the
    /// step after that is pane 1's *last* tab.
    public var allWindows: [WindowID] { paneIDs.flatMap(windows(inPane:)) }

    public func pane(of windowID: WindowID) -> PaneID? {
        position(of: windowID)?.pane
    }

    /// The pane holding `windowID` and its index among that pane's tabs.
    private func position(of windowID: WindowID) -> (pane: PaneID, index: Int)? {
        for id in paneIDs {
            if let index = panes[id]?.firstIndex(of: windowID) { return (id, index) }
        }
        return nil
    }

    public func windows(inPane id: PaneID) -> [WindowID] { panes[id] ?? [] }

    public func activeWindow(inPane id: PaneID) -> WindowID? { active[id] }

    public func isActive(_ windowID: WindowID) -> Bool {
        active.values.contains(windowID)
    }

    /// Whether closing this pane would do anything. False for the only pane, which
    /// is why its close button is drawn disabled there.
    public func canClose(_ id: PaneID) -> Bool {
        paneCount > 1 && tree.contains(id)
    }

    // MARK: - Positional view
    //
    // The pre-splits shape expressed over the flat leaf order. Used by migration,
    // by persistence and by the tests that prove a single-level horizontal tree
    // reproduces the old behaviour exactly. Nothing in the app should reach for
    // these to address a pane — that is what `PaneID` is for.

    public var stacks: [[WindowID]] { paneIDs.map(windows(inPane:)) }
    public func paneID(at index: Int) -> PaneID? {
        paneIDs.indices.contains(index) ? paneIDs[index] : nil
    }
    public func windows(inColumn index: Int) -> [WindowID] {
        paneID(at: index).map(windows(inPane:)) ?? []
    }
    public func activeWindow(inColumn index: Int) -> WindowID? {
        paneID(at: index).flatMap { active[$0] }
    }
    public func column(of windowID: WindowID) -> Int? {
        pane(of: windowID).flatMap { paneIDs.firstIndex(of: $0) }
    }

    // MARK: - Membership

    /// Puts `windowID` in `pane` and makes it the active window — what a drop or an
    /// explicit move should do. Works whether the window is in another pane, already
    /// in this one (a reorder), or in none.
    ///
    /// - Parameter slot: where among the tabs it goes, or nil for the end, so existing
    ///   tabs keep their places. A slot is a **gap between tabs as drawn before the
    ///   move** — 0 before the first, `count` after the last — because that is what a
    ///   tab dragged along a header points at. In a reorder the window's own tab is
    ///   still drawn there, so it is not counted: both gaps beside it mean "where it
    ///   already is", and dropping a tab next to itself changes nothing.
    public mutating func assign(_ windowID: WindowID, to pane: PaneID, slot: Int? = nil) {
        guard let current = panes[pane] else { return }
        let index = slot.map { slot in
            current.prefix(max(0, slot)).filter { $0 != windowID }.count
        }
        remove(windowID)
        let count = panes[pane]?.count ?? 0
        panes[pane]?.insert(windowID, at: min(index ?? count, count))
        active[pane] = windowID
    }

    /// Adds without changing which window is raised — used when adopting windows
    /// during a routine resync.
    public mutating func append(_ windowID: WindowID, to pane: PaneID) {
        guard panes[pane] != nil, self.pane(of: windowID) == nil else { return }
        panes[pane]?.append(windowID)
        if active[pane] == nil { active[pane] = windowID }
    }

    public mutating func remove(_ windowID: WindowID) {
        // Taken out or moved on purpose, which outranks where it once was.
        departed[windowID] = nil
        for id in paneIDs where panes[id]?.contains(windowID) == true {
            let position = panes[id]?.firstIndex(of: windowID)
            panes[id]?.removeAll { $0 == windowID }
            revealNeighbour(ofRemoved: windowID, in: id, at: position)
        }
    }

    /// Makes `windowID` the raised window of its pane **without reordering** the
    /// tabs.
    public mutating func promote(_ windowID: WindowID) {
        guard let pane = pane(of: windowID) else { return }
        active[pane] = windowID
    }

    /// Moves a tab within its pane, for reordering by drag.
    public mutating func move(_ windowID: WindowID, toIndex index: Int) {
        guard let (pane, current) = position(of: windowID) else { return }
        panes[pane]?.remove(at: current)
        let count = panes[pane]?.count ?? 0
        panes[pane]?.insert(windowID, at: min(max(0, index), count))
    }

    /// The window one step along the flat order — see `allWindows`. Crosses pane
    /// boundaries.
    ///
    /// `nil` at either end: the shortcuts stop rather than wrap, matching desktop
    /// switching, which clamps. The caller beeps, because a silent no-op reads as
    /// a dropped keystroke.
    public func adjacentWindow(to windowID: WindowID, forward: Bool) -> WindowID? {
        allWindows.neighbour(of: windowID, forward: forward)
    }

    /// Where the flat order is entered from a neighbouring display: travelling right
    /// you arrive at its start, travelling left at its end — the same as stepping
    /// across a pane boundary, one level up.
    ///
    /// `entryPane` is a leaf even when empty, and `entryWindow` skips empty panes, for
    /// the reason `shift` and `adjacentWindow` differ: a window can be dropped into an
    /// empty pane, but focus has nothing there to visit.
    public func entryPane(forward: Bool) -> PaneID? {
        forward ? paneIDs.first : paneIDs.last
    }

    public func entryWindow(forward: Bool) -> WindowID? {
        forward ? allWindows.first : allWindows.last
    }

    /// Moves a window one step along the same flat order, crossing into the
    /// adjacent pane at a boundary. Returns false at either end.
    ///
    /// One deliberate asymmetry with `adjacentWindow`: at a pane boundary this
    /// steps to the next *leaf*, even when that leaf is empty. Focus has nothing to
    /// visit in an empty pane, but dropping a window into one is exactly how the
    /// user fills it, so refusing would be a real limitation. Moving right off the
    /// end of pane *n* makes the window the first tab of pane *n+1*; left off the
    /// start makes it the last tab of *n−1*.
    ///
    /// The window is promoted in its new pane, so it stays the active tab.
    @discardableResult
    public mutating func shift(_ windowID: WindowID, forward: Bool) -> Bool {
        guard let (pane, index) = position(of: windowID) else { return false }
        let target = forward ? index + 1 : index - 1
        if panes[pane]?.indices.contains(target) == true {
            panes[pane]?.remove(at: index)
            panes[pane]?.insert(windowID, at: target)
            active[pane] = windowID
            return true
        }
        guard let next = paneIDs.neighbour(of: pane, forward: forward) else { return false }
        panes[pane]?.remove(at: index)
        revealNeighbour(ofRemoved: windowID, in: pane, at: index)
        let tail = panes[next]?.count ?? 0
        panes[next]?.insert(windowID, at: forward ? 0 : tail)
        active[next] = windowID
        return true
    }

    /// Drops windows that no longer exist and adopts newly eligible ones into the
    /// pane with the fewest windows.
    ///
    /// - Parameters:
    ///   - floating: the windows whose tab is a floating one. We never raise or frame
    ///     those to match the model, so a pane one joins or leaves takes its active tab
    ///     from the screen instead: the first of `frontToBack` it holds. Otherwise closing
    ///     a dialog would raise the *neighbouring* tab over the window it stood on.
    ///   - frontToBack: the on-screen windows. Only read for `floating`.
    public mutating func reconcile(
        withLiveWindows live: [WindowID],
        adoptNew: Bool,
        floating: Set<WindowID> = [],
        frontToBack: [WindowID] = []
    ) {
        var followsScreen: Set<PaneID> = []
        let liveSet = Set(live)
        for windowID in allWindows where !liveSet.contains(windowID) {
            guard let pane = pane(of: windowID) else { continue }
            if floating.contains(windowID), isActive(windowID) { followsScreen.insert(pane) }
            remove(windowID)
            departed[windowID] = pane
        }
        let known = Set(allWindows)
        for windowID in live where !known.contains(windowID) {
            // Back where it was. Not a *new* window, so `adoptNew` has no say.
            let previous = departed[windowID].flatMap { tree.contains($0) ? $0 : nil }
            // First minimum, so a tie keeps the earliest pane in flat order rather
            // than depending on dictionary iteration.
            guard let target = previous ?? (adoptNew
                ? paneIDs.min(by: { windows(inPane: $0).count < windows(inPane: $1).count })
                : nil) else { continue }
            // A window that just appeared is the one the user is looking at, so
            // it becomes active — but it is appended, keeping tab order stable.
            assign(windowID, to: target)
            if floating.contains(windowID) { followsScreen.insert(target) }
        }
        for pane in followsScreen {
            let members = windows(inPane: pane)
            if let front = frontToBack.first(where: members.contains) { active[pane] = front }
        }
    }

    // MARK: - Structure

    /// Adopts a tree that differs from this one **only in its fractions** — which is
    /// all a divider drag or a size reset produces. Refuses anything that changes
    /// which leaves exist.
    ///
    /// Deliberately not a general "set any tree". That call and this one are a line
    /// apart, and the difference between them is a silent loss of membership, so the
    /// constraint is in the name and checked rather than assumed. Changing the *shape*
    /// goes through `insertPane` or `closePane`, which move the affected windows
    /// explicitly.
    @discardableResult
    public mutating func resize(to newTree: PaneNode) -> Bool {
        guard newTree.leafIDs == tree.leafIDs else { return false }
        tree = newTree
        return true
    }

    /// Inserts a new empty pane immediately after `pane` along `axis`. See
    /// `PaneNode.insertLeaf` for the rule, and `PaneAxis` for the naming trap:
    /// the user's "Split horizontally" is a `.vertical` split here.
    @discardableResult
    public mutating func insertPane(after pane: PaneID, axis: PaneAxis) -> PaneInsertOutcome {
        let id = PaneID.generate()
        var updated = tree
        let outcome = updated.insertLeaf(after: pane, axis: axis, id: id)
        guard outcome == .inserted else { return outcome }
        tree = updated
        panes[id] = []
        return .inserted
    }

    /// Removes a pane, merging its tabs into the **previous leaf in flat order, or
    /// the next when there is none**.
    ///
    /// That single rule covers every case: for a row the previous leaf *is* the row
    /// above, and for a whole column it *is* the column to the left. Refused for
    /// the only pane, which is why the button is disabled there.
    @discardableResult
    public mutating func closePane(_ pane: PaneID) -> Bool {
        let order = paneIDs
        guard order.count > 1, let position = order.firstIndex(of: pane) else { return false }
        let heir = position > 0 ? order[position - 1] : order[position + 1]
        guard let updated = tree.removingLeaf(pane) else { return false }
        let orphans = windows(inPane: pane)
        panes[pane] = nil
        active[pane] = nil
        panes[heir, default: []].append(contentsOf: orphans)
        tree = updated
        // Repairs the heir's raised window if it had none, and drops the entries
        // for anything the collapse removed.
        normalize()
        return true
    }

    // MARK: - Invariants

    private mutating func normalize() {
        let leaves = tree.leafIDs
        let known = Set(leaves)
        panes = panes.filter { known.contains($0.key) }
        for id in leaves where panes[id] == nil { panes[id] = [] }
        deduplicate()
        repairActive()
    }

    private mutating func deduplicate() {
        var seen = Set<WindowID>()
        for id in paneIDs {
            panes[id] = panes[id]?.filter { seen.insert($0).inserted }
        }
    }

    private mutating func repairActive() {
        active = active.filter { tree.contains($0.key) }
        for id in paneIDs {
            let windows = windows(inPane: id)
            if let current = active[id], windows.contains(current) { continue }
            active[id] = windows.first
        }
    }

    /// After `windowID` left `pane` from `position`: if it was the raised tab, raise
    /// the one that slid into its place, or the new last — closing the active tab
    /// reveals its neighbour, as in every tabbed UI.
    private mutating func revealNeighbour(ofRemoved windowID: WindowID, in pane: PaneID, at position: Int?) {
        guard active[pane] == windowID else { return }
        let stack = windows(inPane: pane)
        guard !stack.isEmpty else { active[pane] = nil; return }
        active[pane] = stack[min(position ?? 0, stack.count - 1)]
    }
}

private extension Array where Element: Equatable {
    /// The element one step from `element`, or nil at either end — the flat orders
    /// stop rather than wrap.
    func neighbour(of element: Element, forward: Bool) -> Element? {
        guard let index = firstIndex(of: element) else { return nil }
        let next = forward ? index + 1 : index - 1
        return indices.contains(next) ? self[next] : nil
    }
}

extension SpaceSettings {
    /// Saves a space's live shape and membership.
    ///
    /// The *structure* is always saved. The user built it deliberately, and a pane they
    /// have not filled yet is still a pane they asked for — refusing to write it would
    /// lose a fresh split until something landed in it.
    ///
    /// Membership needs the guard it always had: never persist an all-empty pass over a
    /// good one, or a transient empty state (an app relaunching) wipes the saved layout.
    /// Such a pass keeps whatever identities are already saved instead.
    public mutating func record(tree: PaneNode, identities: [PaneID: [WindowIdentity]]) {
        let carried = identities.values.contains { !$0.isEmpty }
            ? identities
            : (layout?.windowsByPane() ?? [:])
        layout = PersistedPane(tree: tree, windows: carried)
    }
}
