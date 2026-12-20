import Foundation

/// Stable identity for one leaf of the tiling tree.
///
/// Positional indices cannot survive recursion: inserting a split renumbers every
/// pane after it, and membership, focus, the drop target and the persisted layout
/// are all keyed by pane. An id that never moves is what lets a split be inserted
/// anywhere without rewriting everything that refers to a pane.
public struct PaneID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let raw: String

    public init(_ raw: String) { self.raw = raw }

    public static func generate() -> PaneID { PaneID(UUID().uuidString) }

    /// Short enough to read in a log line; the log never needs the whole UUID.
    public var description: String { String(raw.prefix(8)) }

    /// Encoded as a bare string rather than an object, because the config file is
    /// documented as hand-editable.
    public init(from decoder: Decoder) throws {
        raw = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(raw)
    }
}

/// How a split arranges its children.
///
/// **Naming trap.** The axis names the *arrangement*, not the direction of the
/// cut, and the user-facing labels are the other way round: "Split horizontally"
/// puts a new pane *below* this one, which is a `.vertical` split here.
public enum PaneAxis: String, Codable, Sendable, CaseIterable {
    /// Children side by side — columns.
    case horizontal
    /// Children stacked — rows.
    case vertical

    /// The cap is **per split node**, not per space.
    ///
    /// "Max 4 columns" has no single meaning once splits nest — two nested
    /// horizontal splits can put more than four panes side by side in aggregate —
    /// so the limit is local, where an insert can actually check it. A global count
    /// would be unenforceable at the point of the gesture.
    public var maximumChildren: Int {
        switch self {
        case .horizontal: return 4
        case .vertical: return 3
        }
    }
}

/// The tiling tree for one space: leaves are panes, splits divide their own box.
public indirect enum PaneNode: Equatable, Sendable {
    case leaf(PaneID)
    case split(axis: PaneAxis, fractions: [Double], children: [PaneNode])

    /// Backstop against a hand-edited or corrupt config producing a pathological
    /// layout. Nothing a user can build through the header buttons comes close.
    public static let maximumDepth = 6

    /// A single-level horizontal split of `count` leaves — the shape every space
    /// had before splits existed, what a schema-2 config migrates to, and what a
    /// space newly switched to tabbed mode starts as before the header buttons
    /// reshape it.
    public static func columns(
        _ count: Int,
        ids: [PaneID]? = nil,
        fractions: [Double] = []
    ) -> PaneNode {
        let count = max(1, min(PaneAxis.horizontal.maximumChildren, count))
        var ids = ids ?? []
        while ids.count < count { ids.append(.generate()) }
        ids = Array(ids.prefix(count))
        guard count > 1 else { return .leaf(ids[0]) }
        return .split(
            axis: .horizontal,
            fractions: LayoutEngine.normalizedFractions(fractions, count: count),
            children: ids.map { .leaf($0) }
        )
    }

    // MARK: - Reading the tree

    /// Every leaf, depth first with children in order.
    ///
    /// That walk reads as left-to-right then top-to-bottom, so the flat tab order
    /// the keyboard shortcuts follow keeps its documented meaning for free.
    public var leafIDs: [PaneID] {
        switch self {
        case .leaf(let id): return [id]
        case .split(_, _, let children): return children.flatMap(\.leafIDs)
        }
    }

    public var depth: Int {
        switch self {
        case .leaf: return 1
        case .split(_, _, let children): return 1 + (children.map(\.depth).max() ?? 0)
        }
    }

    public func contains(_ id: PaneID) -> Bool {
        switch self {
        case .leaf(let leafID): return leafID == id
        case .split(_, _, let children): return children.contains { $0.contains(id) }
        }
    }

    /// How many panes sit side by side at the top level — what the status icon
    /// describes. 1 for a bare leaf or a root that splits into rows.
    public var topLevelColumnCount: Int {
        if case .split(.horizontal, _, let children) = self { return children.count }
        return 1
    }

    /// Whether this is exactly the pre-splits shape: one horizontal split whose
    /// children are all leaves (or a single leaf). What a schema-2 config must migrate
    /// to, and the assertion that says so.
    public var isFlatColumns: Bool {
        switch self {
        case .leaf: return true
        case .split(let axis, _, let children):
            guard axis == .horizontal else { return false }
            return children.allSatisfy { if case .leaf = $0 { return true } else { return false } }
        }
    }

    public func node(at path: [Int]) -> PaneNode? {
        guard let first = path.first else { return self }
        guard case .split(_, _, let children) = self, children.indices.contains(first) else { return nil }
        return children[first].node(at: Array(path.dropFirst()))
    }

    /// Where a leaf sits: the path to its parent split, plus its index among that
    /// split's children. Nil when `id` is the root leaf — which has no parent — or
    /// is not in the tree at all. Both are refusals for every caller here.
    public func location(of id: PaneID) -> (path: [Int], index: Int)? {
        guard case .split(_, _, let children) = self else { return nil }
        for (index, child) in children.enumerated() {
            if case .leaf(let leafID) = child, leafID == id { return ([], index) }
        }
        for (index, child) in children.enumerated() {
            if let deeper = child.location(of: id) {
                return ([index] + deeper.path, deeper.index)
            }
        }
        return nil
    }

    // MARK: - Mutating the tree

    @discardableResult
    public mutating func setFractions(_ fractions: [Double], at path: [Int]) -> Bool {
        modify(at: path) { node in
            guard case .split(let axis, _, let children) = node else { return false }
            node = .split(
                axis: axis,
                fractions: LayoutEngine.normalizedFractions(fractions, count: children.count),
                children: children
            )
            return true
        }
    }

    /// Every split back to equal shares — what "Reset column widths" means once
    /// widths can be nested.
    public func withEqualFractions() -> PaneNode {
        switch self {
        case .leaf: return self
        case .split(let axis, _, let children):
            return .split(
                axis: axis,
                fractions: LayoutEngine.normalizedFractions([], count: children.count),
                children: children.map { $0.withEqualFractions() }
            )
        }
    }

    /// Inserts a fresh empty leaf immediately after `pane` along `axis`.
    ///
    /// One rule, two shapes. When `pane`'s parent already splits on this axis the
    /// new leaf becomes its next sibling and takes **half of `pane`'s own share**,
    /// so every other pane keeps the size the user dragged for it. When it does
    /// not, `pane` is wrapped in a new split of `[pane, new]`. Both mean "a new
    /// empty pane immediately after this one, taking half of its box", which is
    /// what makes two columns become three at the top level and is the recursive
    /// behaviour everywhere else.
    ///
    /// Only the sibling path can hit a cap; wrapping always produces two children.
    @discardableResult
    public mutating func insertLeaf(after pane: PaneID, axis: PaneAxis, id: PaneID) -> PaneInsertOutcome {
        guard contains(pane) else { return .refused }

        if let location = location(of: pane),
           let parent = node(at: location.path),
           case .split(let parentAxis, _, let siblings) = parent,
           parentAxis == axis {
            guard siblings.count + 1 <= axis.maximumChildren else { return .atCapacity }
            let inserted = modify(at: location.path) { node in
                guard case .split(let axis, let fractions, var children) = node else { return false }
                var shares = LayoutEngine.normalizedFractions(fractions, count: children.count)
                let half = shares[location.index] / 2
                shares[location.index] = half
                shares.insert(half, at: location.index + 1)
                children.insert(.leaf(id), at: location.index + 1)
                node = .split(axis: axis, fractions: shares, children: children)
                return true
            }
            return inserted ? .inserted : .refused
        }

        let wrap = PaneNode.split(axis: axis, fractions: [0.5, 0.5], children: [.leaf(pane), .leaf(id)])
        var updated = self
        if case .leaf(let rootID) = updated, rootID == pane {
            updated = wrap
        } else if let location = location(of: pane) {
            guard updated.modify(at: location.path, { node in
                guard case .split(let axis, let fractions, var children) = node else { return false }
                children[location.index] = wrap
                node = .split(axis: axis, fractions: fractions, children: children)
                return true
            }) else { return .refused }
        } else {
            return .refused
        }
        // Wrapping is the one operation that deepens the tree.
        guard updated.depth <= PaneNode.maximumDepth else { return .atCapacity }
        self = updated
        return .inserted
    }

    /// Removes a leaf, giving its share to the sibling that takes its place — the
    /// previous one, or the next when it was first.
    ///
    /// A parent left with a single child collapses into it: a split of one is not a
    /// split, and collapsing is what makes recursion tidy up after itself. Nil when
    /// `pane` is the whole tree or is absent, which is the refusal the caller needs.
    public func removingLeaf(_ pane: PaneID) -> PaneNode? {
        guard let location = location(of: pane) else { return nil }
        var updated = self
        let removed = updated.modify(at: location.path) { node in
            guard case .split(let axis, let fractions, var children) = node,
                  children.indices.contains(location.index) else { return false }
            var shares = LayoutEngine.normalizedFractions(fractions, count: children.count)
            let freed = shares.remove(at: location.index)
            children.remove(at: location.index)
            // After the removal, the element now *at* this index is the next
            // sibling, so index 0 is the heir when the first child left.
            let heir = location.index > 0 ? location.index - 1 : 0
            if shares.indices.contains(heir) { shares[heir] += freed }
            node = children.count == 1
                ? children[0]
                : .split(axis: axis, fractions: shares, children: children)
            return true
        }
        return removed ? updated : nil
    }

    /// In-place walk to a node, so every structural edit is expressed once.
    private mutating func modify(at path: [Int], _ transform: (inout PaneNode) -> Bool) -> Bool {
        guard let first = path.first else { return transform(&self) }
        guard case .split(let axis, let fractions, var children) = self,
              children.indices.contains(first) else { return false }
        guard children[first].modify(at: Array(path.dropFirst()), transform) else { return false }
        self = .split(axis: axis, fractions: fractions, children: children)
        return true
    }
}

/// Why an insert did or did not happen. `atCapacity` is the one the caller turns
/// into a beep — the user asked for something reasonable and the layout is full.
public enum PaneInsertOutcome: Equatable, Sendable {
    case inserted
    case atCapacity
    case refused
}
