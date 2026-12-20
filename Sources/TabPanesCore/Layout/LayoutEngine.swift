import CoreGraphics
import Foundation

/// Geometry knobs, persisted in the config file.
///
/// The vertical stack inside **every pane**, top to bottom:
///
///     outerPadding          margin around everything (once, around the tree)
///     headerTopSpacing      space above the tab bar
///     tabBarHeight          the tab bar itself
///     headerBottomSpacing   space between the tab bar and its windows
///     …windows fill the rest of the pane
///
/// Applied per leaf, not per column: a pane split into rows gets a header on each
/// row, each labelling only the windows below it.
///
/// The two header spacings are separate because they do genuinely different
/// jobs: one sets the header off from the top of its pane, the other sets it
/// off from the windows it labels.
public struct LayoutMetrics: Codable, Equatable, Sendable {
    public var tabBarHeight: CGFloat
    public var columnGap: CGFloat
    /// Margin between the display's usable area and the columns, on all sides.
    public var outerPadding: CGFloat
    /// Space above the tab bar, inside the outer padding.
    public var headerTopSpacing: CGFloat
    /// Space between the tab bar and the top of the windows in its column.
    public var headerBottomSpacing: CGFloat
    /// How narrow a tab may get before the header overflows (`TabStrip`) — the whole tab,
    /// its close button included.
    public var minimumTabWidth: CGFloat

    /// From an icon with a couple of letters (or the close button) beside it, up to the
    /// width no tab grows past: there, tabs do not shrink at all.
    public static let tabWidthRange: ClosedRange<CGFloat> = 44...220

    /// `minimumTabWidth` as drawn. The file can be edited by hand, and a zero would draw
    /// any number of tabs on top of nothing.
    public var effectiveMinimumTabWidth: CGFloat {
        min(max(minimumTabWidth, Self.tabWidthRange.lowerBound), Self.tabWidthRange.upperBound)
    }

    public init(
        tabBarHeight: CGFloat = 26,
        columnGap: CGFloat = 6,
        outerPadding: CGFloat = 4,
        headerTopSpacing: CGFloat = 0,
        headerBottomSpacing: CGFloat = 0,
        minimumTabWidth: CGFloat = 60
    ) {
        self.tabBarHeight = tabBarHeight
        self.columnGap = columnGap
        self.outerPadding = outerPadding
        self.headerTopSpacing = headerTopSpacing
        self.headerBottomSpacing = headerBottomSpacing
        self.minimumTabWidth = minimumTabWidth
    }

    /// Decoded leniently so a config written before these fields existed still
    /// loads. Without this the whole configuration would fail to decode and get
    /// quarantined, taking every saved per-space layout with it.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = LayoutMetrics()
        tabBarHeight = try container.decodeIfPresent(CGFloat.self, forKey: .tabBarHeight) ?? fallback.tabBarHeight
        columnGap = try container.decodeIfPresent(CGFloat.self, forKey: .columnGap) ?? fallback.columnGap
        outerPadding = try container.decodeIfPresent(CGFloat.self, forKey: .outerPadding) ?? fallback.outerPadding
        headerTopSpacing = try container.decodeIfPresent(CGFloat.self, forKey: .headerTopSpacing) ?? fallback.headerTopSpacing
        headerBottomSpacing = try container.decodeIfPresent(CGFloat.self, forKey: .headerBottomSpacing) ?? fallback.headerBottomSpacing
        minimumTabWidth = try container.decodeIfPresent(CGFloat.self, forKey: .minimumTabWidth) ?? fallback.minimumTabWidth
    }

    public static let `default` = LayoutMetrics()
}

public struct LayoutInput: Equatable, Sendable {
    /// The display's usable area in **Accessibility coordinates** (top-left
    /// origin, y down) — already excluding the menu bar and Dock.
    public var visibleFrame: CGRect
    /// How the space divides into panes, and the fractions between them.
    public var tree: PaneNode
    /// Window ids per pane, in stable tab order.
    public var panes: [PaneID: [WindowID]]
    /// The raised window of each pane. Independent of tab order so switching tabs
    /// never reshuffles the tab bar.
    public var activeWindows: [PaneID: WindowID]
    public var metrics: LayoutMetrics

    public init(
        visibleFrame: CGRect,
        tree: PaneNode,
        panes: [PaneID: [WindowID]] = [:],
        activeWindows: [PaneID: WindowID] = [:],
        metrics: LayoutMetrics = .default
    ) {
        self.visibleFrame = visibleFrame
        self.tree = tree
        self.panes = panes
        self.activeWindows = activeWindows
        self.metrics = metrics
    }

    /// Builds an input straight from a pane model.
    public init(
        visibleFrame: CGRect,
        stacks: ColumnStacks,
        metrics: LayoutMetrics = .default
    ) {
        self.init(
            visibleFrame: visibleFrame,
            tree: stacks.tree,
            panes: stacks.panes,
            activeWindows: stacks.active,
            metrics: metrics
        )
    }

    /// A single-level horizontal tree, mapped positionally — the pre-splits shape.
    /// Kept so the tests can prove the recursive tiler reproduces it exactly.
    public init(
        visibleFrame: CGRect,
        columnCount: Int,
        fractions: [Double] = [],
        columns: [[WindowID]] = [],
        activeWindows: [WindowID?] = [],
        metrics: LayoutMetrics = .default
    ) {
        let count = max(1, min(LayoutEngine.maximumColumnCount, columnCount))
        let ids = (0..<count).map { _ in PaneID.generate() }
        var panes: [PaneID: [WindowID]] = [:]
        var actives: [PaneID: WindowID] = [:]
        for (index, id) in ids.enumerated() {
            panes[id] = index < columns.count ? columns[index] : []
            if index < activeWindows.count, let window = activeWindows[index] { actives[id] = window }
        }
        self.init(
            visibleFrame: visibleFrame,
            tree: .columns(count, ids: ids, fractions: fractions),
            panes: panes,
            activeWindows: actives,
            metrics: metrics
        )
    }
}

public struct LayoutResult: Equatable, Sendable {
    /// The draggable band between two adjacent siblings of one split.
    ///
    /// It occupies the whole gap, which is exactly why the gap has a floor: the
    /// grab area then lives entirely between the panes and can never sit over a
    /// window's edge, scrollbar or resize corner. That is as true for a row
    /// boundary as for a column one.
    public struct Divider: Equatable, Sendable {
        /// How the split this divider belongs to arranges its children, and hence
        /// which way the divider is dragged.
        public let axis: PaneAxis
        /// Path from the root to that split node.
        public let path: [Int]
        /// The child on the divider's leading side; it separates `index` from
        /// `index + 1`.
        public let index: Int
        public let rect: CGRect
        /// The split node's own box — the rect the drag maths subdivides. Carried
        /// here so a commit needs nothing but the divider, rather than re-deriving
        /// the tiling arithmetic a second time somewhere it could drift.
        public let nodeRect: CGRect
        /// That node's normalised fractions, for the same reason.
        public let fractions: [Double]
        /// The boxes of the two siblings this divider separates — the only two that
        /// change, which the drag preview outlines to say so.
        public let leadingRect: CGRect
        public let trailingRect: CGRect
    }

    public struct Pane: Equatable, Sendable {
        public let paneID: PaneID
        /// Whole pane area, tab bar included.
        public let rect: CGRect
        /// Where this pane's tab strip is drawn.
        public let tabBarRect: CGRect
        /// The frame given to **every** window in this pane. Identical by
        /// design: switching tabs then changes z-order only, never geometry,
        /// so no app is ever asked to re-layout or paint offscreen.
        public let windowFrame: CGRect
        /// Stable tab order.
        public let windows: [WindowID]
        /// The window that should be raised. Nil for an empty pane.
        public let activeWindow: WindowID?
    }

    /// Leaves in flat order — left to right, then top to bottom.
    public let panes: [Pane]
    /// One per adjacent sibling pair, at every level. Empty for a single pane.
    public let dividers: [Divider]

    public init(panes: [Pane], dividers: [Divider]) {
        self.panes = panes
        self.dividers = dividers
    }

    public func pane(containing windowID: WindowID) -> Pane? {
        panes.first { $0.windows.contains(windowID) }
    }

    public func pane(_ id: PaneID) -> Pane? {
        panes.first { $0.paneID == id }
    }

    public func frame(for windowID: WindowID) -> CGRect? {
        pane(containing: windowID)?.windowFrame
    }

    /// Every window that should be framed, paired with its target frame.
    public var placements: [(windowID: WindowID, frame: CGRect)] {
        panes.flatMap { pane in pane.windows.map { ($0, pane.windowFrame) } }
    }
}

/// Pure pane geometry. No AppKit, no AX, no side effects — the one part of
/// the app that is exhaustively unit-testable.
public enum LayoutEngine {
    /// The cap on a horizontal split's children, and the widest a space can start.
    /// Nested splits can put more than this side by side in aggregate; see
    /// `PaneAxis.maximumChildren`.
    public static let maximumColumnCount = PaneAxis.horizontal.maximumChildren
    /// Keeps a dragged divider from collapsing a pane to nothing.
    public static let minimumFraction = 0.12
    /// Smallest gap between two siblings once there is a divider to put in it —
    /// on **either** axis.
    ///
    /// The *non-overlap* guarantee does not come from this number: the divider's
    /// grab band fills the gap exactly, so at any non-zero width the band lives
    /// wholly between the panes and can never sit over a window's edge, scrollbar
    /// or resize corner. The floor is an ergonomics choice — enough of a target to
    /// hit with a pointer — which is why it is small. It is also the **default**
    /// `columnGap` and the bottom of the Settings range for it (2026-12-06): a value
    /// below it was stored and then changed nothing on screen, so offering one was a
    /// control that did nothing.
    public static let minimumDividerGap: CGFloat = 6

    /// The gap actually used between siblings: the configured one, raised to
    /// `minimumDividerGap` when there is more than one. The stored setting is never
    /// rewritten, only the effective value.
    public static func effectiveColumnGap(_ metrics: LayoutMetrics, columnCount: Int) -> CGFloat {
        columnCount > 1 ? max(metrics.columnGap, minimumDividerGap) : metrics.columnGap
    }

    /// The area the tree tiles — the visible frame less the outer padding.
    ///
    /// Shared by `compute` and the divider maths so there is one definition of
    /// where the panes live rather than two that can drift apart.
    public static func usableArea(_ visibleFrame: CGRect, metrics: LayoutMetrics) -> CGRect {
        // Never let padding invert the rect on very small displays.
        let dx = min(metrics.outerPadding, visibleFrame.width / 2)
        let dy = min(metrics.outerPadding, visibleFrame.height / 2)
        return visibleFrame.insetBy(dx: dx, dy: dy)
    }

    public static func compute(_ input: LayoutInput) -> LayoutResult {
        var panes: [LayoutResult.Pane] = []
        var dividers: [LayoutResult.Divider] = []
        tile(
            input.tree,
            in: usableArea(input.visibleFrame, metrics: input.metrics),
            path: [],
            input: input,
            panes: &panes,
            dividers: &dividers
        )
        return LayoutResult(panes: panes, dividers: dividers)
    }

    /// Subdivide a rect by a node's axis and fractions, recurse, and emit one pane
    /// per leaf. The whole tiler.
    private static func tile(
        _ node: PaneNode,
        in rect: CGRect,
        path: [Int],
        input: LayoutInput,
        panes: inout [LayoutResult.Pane],
        dividers: inout [LayoutResult.Divider]
    ) {
        switch node {
        case .leaf(let id):
            panes.append(pane(id, in: rect, input: input))

        case .split(let axis, let fractions, let children):
            let count = children.count
            let shares = normalizedFractions(fractions, count: count)
            let gap = effectiveColumnGap(input.metrics, columnCount: count)
            let horizontal = axis == .horizontal
            let extent = horizontal ? rect.width : rect.height
            let pool = max(0, extent - gap * CGFloat(count - 1))
            let limit = horizontal ? rect.maxX : rect.maxY

            // Every child's box first, in one pass, so a divider can name the two
            // boxes either side of it — which is what the drag preview outlines.
            var boxes: [CGRect] = []
            var offset = horizontal ? rect.minX : rect.minY
            for index in 0..<count {
                // The last child absorbs rounding remainder so the children always
                // tile their parent's box exactly.
                let size = index == count - 1
                    ? max(0, limit - offset)
                    : (pool * CGFloat(shares[index])).rounded()
                boxes.append(horizontal
                    ? CGRect(x: offset, y: rect.minY, width: size, height: rect.height)
                    : CGRect(x: rect.minX, y: offset, width: rect.width, height: size))
                offset += size + gap
            }

            for index in 0..<count {
                tile(children[index], in: boxes[index], path: path + [index], input: input, panes: &panes, dividers: &dividers)
                guard index < count - 1 else { continue }
                dividers.append(LayoutResult.Divider(
                    axis: axis,
                    path: path,
                    index: index,
                    rect: horizontal
                        ? CGRect(x: boxes[index].maxX, y: rect.minY, width: gap, height: rect.height)
                        : CGRect(x: rect.minX, y: boxes[index].maxY, width: rect.width, height: gap),
                    nodeRect: rect,
                    fractions: shares,
                    leadingRect: boxes[index],
                    trailingRect: boxes[index + 1]
                ))
            }
        }
    }

    /// The header-and-windows stack inside one leaf.
    private static func pane(_ id: PaneID, in rect: CGRect, input: LayoutInput) -> LayoutResult.Pane {
        let metrics = input.metrics
        // Consume the vertical budget top-down, each step clamped to what is left,
        // so a short pane or a large setting can never invert a rect.
        let topSpacing = min(max(0, metrics.headerTopSpacing), rect.height)
        let tabBarHeight = min(max(0, metrics.tabBarHeight), rect.height - topSpacing)
        let bottomSpacing = min(
            max(0, metrics.headerBottomSpacing),
            rect.height - topSpacing - tabBarHeight
        )
        // AX coordinates are y-down, so "below" is +y.
        let tabBarRect = CGRect(
            x: rect.minX,
            y: rect.minY + topSpacing,
            width: rect.width,
            height: tabBarHeight
        )
        let windowTop = tabBarRect.maxY + bottomSpacing
        let windowFrame = CGRect(
            x: rect.minX,
            y: windowTop,
            width: rect.width,
            height: max(0, rect.maxY - windowTop)
        )
        let windows = input.panes[id] ?? []
        let declaredActive = input.activeWindows[id]
        return LayoutResult.Pane(
            paneID: id,
            rect: rect,
            tabBarRect: tabBarRect,
            windowFrame: windowFrame,
            windows: windows,
            // An active window that is not in the pane is meaningless; fall back to
            // the first tab so a pane is never headless.
            activeWindow: declaredActive.flatMap { windows.contains($0) ? $0 : nil } ?? windows.first
        )
    }

    /// Which pane a point falls in — used by drag-and-drop to pick a drop target.
    /// Returns nil outside the tiled area.
    ///
    /// Now discriminates on y as well as x, which is what makes a drop land in the
    /// *row* the pointer is over rather than in the whole column.
    public static func paneID(at point: CGPoint, in result: LayoutResult) -> PaneID? {
        if let exact = result.panes.first(where: { $0.rect.contains(point) }) { return exact.paneID }
        // Be forgiving about the gaps between panes: snap to the nearest one if the
        // point is still within the tree's vertical band. Outside it there is no
        // drop target at all — that is what tells `DragCoordinator.windowDragEnded` the window was
        // dropped away from the layout entirely.
        guard let bounds = boundingRect(of: result), point.y >= bounds.minY, point.y <= bounds.maxY else {
            return nil
        }
        return nearestByCentre(to: point, in: result)
    }

    /// The pane a window that macOS moved for us belongs to: the one it overlaps
    /// most, and failing any overlap the one whose centre is nearest.
    ///
    /// Deliberately not `paneID(at:in:)`, which answers a different question. That
    /// one takes the *pointer* during a drag and returns nil when the point is
    /// outside the tree's vertical band — right for a drop, wrong here. After a
    /// wake a window can be sitting at a stale y off the bottom of a display that
    /// came back shorter, or on a display whose menu bar has moved, and it still has
    /// to land somewhere. Never nil when there is at least one pane.
    public static func nearestPaneID(to windowFrame: CGRect, in result: LayoutResult) -> PaneID? {
        guard !result.panes.isEmpty else { return nil }
        var best: PaneID?
        var bestOverlap = 0.0
        for pane in result.panes {
            let overlap = overlapFraction(windowFrame: windowFrame, paneRect: pane.rect)
            // Strictly greater, so a tie keeps the earlier pane in flat order rather
            // than depending on iteration order.
            if overlap > bestOverlap {
                bestOverlap = overlap
                best = pane.paneID
            }
        }
        if let best { return best }
        return nearestByCentre(to: windowFrame.center, in: result)
    }

    /// Nearest pane centre, by straight-line distance. With one row of columns this
    /// reduces to the x-distance the flat layout used, so a point in a column gap
    /// still falls to the nearer column.
    private static func nearestByCentre(to point: CGPoint, in result: LayoutResult) -> PaneID? {
        result.panes.min {
            squaredDistance(from: point, to: $0.rect) < squaredDistance(from: point, to: $1.rect)
        }?.paneID
    }

    private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = rect.midX - point.x
        let dy = rect.midY - point.y
        return dx * dx + dy * dy
    }

    /// The box every pane sits in. Derived from the panes rather than recomputed
    /// from the metrics, so it cannot disagree with what was actually tiled.
    private static func boundingRect(of result: LayoutResult) -> CGRect? {
        guard let first = result.panes.first?.rect else { return nil }
        return result.panes.dropFirst().reduce(first) { $0.union($1.rect) }
    }

    /// Centres a size inside a rect, clamped so the result never spills out.
    ///
    /// For windows that refuse to fill their pane — Firefox would not take a
    /// column-sized height in the Phase 0 run — centring is what makes the result
    /// look deliberate instead of broken. It also keeps the window wholly inside
    /// its pane, so full-size pane-mates still occlude it completely and the
    /// stacking property is preserved.
    public static func centered(size: CGSize, in rect: CGRect) -> CGRect {
        let width = min(max(0, size.width), rect.width)
        let height = min(max(0, size.height), rect.height)
        return CGRect(
            x: (rect.minX + (rect.width - width) / 2).rounded(),
            y: (rect.minY + (rect.height - height) / 2).rounded(),
            width: width,
            height: height
        )
    }

    /// How much of a window still sits inside its pane, 0…1.
    public static func overlapFraction(windowFrame: CGRect, paneRect: CGRect) -> Double {
        let area = windowFrame.isNull || windowFrame.isInfinite ? 0 : windowFrame.width * windowFrame.height
        guard area > 0 else { return 0 }
        let intersection = windowFrame.intersection(paneRect)
        guard !intersection.isNull else { return 0 }
        return Double((intersection.width * intersection.height) / area)
    }

    /// Has the user pulled this window out of its pane?
    ///
    /// Deliberately *not* "its frame differs from the target". Real apps refuse
    /// exact frames all the time — Terminal quantises to whole character cells,
    /// and toolkits like Firefox's apply AX resizes asynchronously so the frame is
    /// briefly the old one. Treating either as a drag would eject windows from
    /// their panes for no reason. Only a window that has genuinely left its pane
    /// counts.
    public static func isDetached(
        windowFrame: CGRect,
        from paneRect: CGRect,
        minimumOverlap: Double = 0.6
    ) -> Bool {
        overlapFraction(windowFrame: windowFrame, paneRect: paneRect) < minimumOverlap
    }

    /// Clamped, normalised-to-1 fractions of the right arity.
    public static func normalizedFractions(_ fractions: [Double], count: Int) -> [Double] {
        let count = max(1, count)
        let equal = Array(repeating: 1.0 / Double(count), count: count)
        guard fractions.count == count else { return equal }
        let clamped = fractions.map { max(minimumFraction, $0) }
        let sum = clamped.reduce(0, +)
        guard sum > 0, sum.isFinite else { return equal }
        return clamped.map { $0 / sum }
    }

    // MARK: - Dragging a divider

    /// Fractions after dragging divider `index` so its centre lands at `position`
    /// along `axis` — an x for a column boundary, a y for a row one.
    ///
    /// Only the two adjacent siblings change, and their combined extent is
    /// preserved, so panes further along never shift out from under the pointer.
    /// Both sides are clamped to `minimumFraction`, so a divider dragged past the
    /// edge stops rather than collapsing or inverting a pane.
    ///
    /// - Parameters:
    ///   - current: the split node's fractions; anything that is not already a
    ///     well-formed set for its child count is normalised first.
    ///   - nodeRect: that node's own box, which is what its children tile. For a
    ///     root split this is `usableArea`; for a nested one it is the parent's
    ///     share of it, which is why `LayoutResult.Divider` carries it.
    public static func fractions(
        _ current: [Double],
        afterDraggingDivider index: Int,
        to position: CGFloat,
        axis: PaneAxis,
        in nodeRect: CGRect,
        metrics: LayoutMetrics
    ) -> [Double] {
        // Nothing to trade — leave the split exactly as it was.
        guard let geometry = dividerGeometry(current, index: index, axis: axis, in: nodeRect, metrics: metrics) else {
            return current
        }
        var sizes = geometry.sizes
        // The divider is centred in the gap, so its centre sits half a gap past
        // the trailing edge of the sibling before it.
        let wanted = position - geometry.gap / 2 - geometry.leadingEdge
        let leading = min(max(wanted, geometry.minimumSize), geometry.pairSize - geometry.minimumSize)
        sizes[index] = leading
        sizes[index + 1] = geometry.pairSize - leading
        return normalizedFractions(sizes.map { Double($0 / geometry.pool) }, count: sizes.count)
    }

    /// The range divider `index`'s centre may be dragged through, along its axis.
    ///
    /// The ghost line drawn during a drag is clamped to this, so the preview can
    /// never promise a split that `fractions(_:afterDraggingDivider:…)` would then
    /// refuse. Nil when the divider cannot move at all.
    public static func dividerRange(
        _ current: [Double],
        index: Int,
        axis: PaneAxis,
        in nodeRect: CGRect,
        metrics: LayoutMetrics
    ) -> ClosedRange<CGFloat>? {
        guard let geometry = dividerGeometry(current, index: index, axis: axis, in: nodeRect, metrics: metrics) else {
            return nil
        }
        let centre = geometry.leadingEdge + geometry.gap / 2
        return (centre + geometry.minimumSize)...(centre + geometry.pairSize - geometry.minimumSize)
    }

    /// Everything both divider operations need, in the same arithmetic `tile` uses —
    /// one derivation rather than two that can disagree. Everything is derived from
    /// one axis's extents, so the vertical case is the same code with height for
    /// width and minY for minX.
    private struct DividerGeometry {
        let sizes: [CGFloat]
        let pool: CGFloat
        let gap: CGFloat
        /// Leading edge of the sibling before the divider. Fixed for the whole drag.
        let leadingEdge: CGFloat
        /// Combined extent of the two adjacent siblings, which the drag preserves.
        let pairSize: CGFloat
        let minimumSize: CGFloat
    }

    private static func dividerGeometry(
        _ current: [Double],
        index: Int,
        axis: PaneAxis,
        in nodeRect: CGRect,
        metrics: LayoutMetrics
    ) -> DividerGeometry? {
        let count = current.count
        guard count > 1, index >= 0, index < count - 1 else { return nil }
        let gap = effectiveColumnGap(metrics, columnCount: count)
        let horizontal = axis == .horizontal
        let extent = horizontal ? nodeRect.width : nodeRect.height
        let pool = max(0, extent - gap * CGFloat(count - 1))
        guard pool > 0 else { return nil }

        let sizes = normalizedFractions(current, count: count).map { CGFloat($0) * pool }
        let pairSize = sizes[index] + sizes[index + 1]
        let minimumSize = CGFloat(minimumFraction) * pool
        // Two panes that cannot both meet the minimum have nothing to trade.
        guard pairSize >= minimumSize * 2 else { return nil }

        let origin = horizontal ? nodeRect.minX : nodeRect.minY
        return DividerGeometry(
            sizes: sizes,
            pool: pool,
            gap: gap,
            leadingEdge: origin + sizes[..<index].reduce(0) { $0 + $1 + gap },
            pairSize: pairSize,
            minimumSize: minimumSize
        )
    }
}

/// The furniture's place in the window order.
///
/// Headers and dividers sit at the **normal** window level, each ordered directly above
/// its *anchor*: the frontmost tabbed window over its own pane(s). That is the only
/// arrangement that gets both halves right, and each half was learned the hard way on
/// 2026-12-05:
///
/// * It must be **above the tabbed windows beside it.** Every window has an invisible
///   resize border reaching a few points outside its frame, which in a 6–8 pt gap is
///   the whole gap — a divider below its neighbours (tried at `.normal − 1`) lost every
///   press to them, and a header loses its bottom edge the same way.
/// * It must be **below anything in front of its pane.** At `.floating` it drew over a
///   floating IntelliJ dialog. Hiding furniture under such a window was tried next, and
///   rejected: the user wants it drawn, under the dialog, like any window.
///
/// Ordering a panel relative to another app's window is honoured by the window server —
/// measured, a probe ordered above IntelliJ's project window landed between it and its
/// dialog.
public enum FurnitureOrder {
    /// The window to sit directly above: walking `windows` front to back, the first
    /// tabbed one over any of `layout`. Nil when no tabbed window is there — an empty
    /// pane — and the panel then goes to the back of the normal level.
    ///
    /// - Parameter windows: on-screen windows, front to back, and whether we tab each.
    public static func anchor(
        over layout: [CGRect],
        in windows: [(windowID: WindowID, frame: CGRect, isTabbed: Bool)]
    ) -> WindowID? {
        windows.first { window in
            window.isTabbed && layout.contains(where: window.frame.intersects)
        }?.windowID
    }
}
