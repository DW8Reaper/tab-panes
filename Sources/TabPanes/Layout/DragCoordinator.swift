import AppKit
import TabPanesCore

/// What a drag needs from the controller: where it may land, and the ways of
/// committing one. Everything else about a drag — its state, its target, the overlay
/// and the insertion bar — is `DragCoordinator`'s.
protocol DragHost: AnyObject {
    /// Paused across sleep, lock or a display change: no drag may change the model.
    var isSuspended: Bool { get }
    /// The layout of `display`'s current space, if that space is ours *and* laid out.
    func managedLayout(on display: DisplayInfo) -> (key: SpaceKey, layout: LayoutResult)?
    func stacks(for key: SpaceKey) -> ColumnStacks?
    func releaseClaim(on windowID: WindowID)
    func assign(_ windowID: WindowID, toPane paneID: PaneID, key: SpaceKey, slot: Int?, source: String)
    /// A tab drop. Not `assign`: the window may still be on the desktop the drag began
    /// on, and then it has to be fetched before it can be put anywhere.
    func dropTab(_ windowID: WindowID, toPane paneID: PaneID, key: SpaceKey, slot: Int?)
    func detach(_ windowID: WindowID)
    func refresh(reason: String, allowRaise: Bool)
    /// A drag finished: the placeholders it hid have to come back, and two of the drop
    /// paths return without a refresh of any kind.
    func dragDidEnd()
    func windowLabel(_ windowID: WindowID) -> String
}

/// Both kinds of drag — a window by its title bar (reported by `DragMonitor`) and a
/// tab by its header (reported by `TabBarContentView`) — and the one piece of state
/// they share: whether one is in progress. The placeholders and the drop-zone overlay
/// are the same furniture for both, and the overlay owns the pane bodies for the length
/// of either.
///
/// A drag targets the panes of a *managed* space — `managedLayout`, fullscreen
/// included. The window-drag handlers asked a copy of that without the fullscreen half
/// until 2026-12-05.
final class DragCoordinator {
    /// True between drag start and drop. While set, a window being away from its pane
    /// frame is expected, so the detach-on-drag-out path stays quiet and membership is
    /// decided once, at the drop.
    private(set) var isDragging = false
    private var sourcePane: PaneID?

    private unowned let host: DragHost
    private let displays: DisplayRegistry
    private let furniture: Furniture
    private let metrics: () -> LayoutMetrics

    init(host: DragHost, displays: DisplayRegistry, furniture: Furniture, metrics: @escaping () -> LayoutMetrics) {
        self.host = host
        self.displays = displays
        self.furniture = furniture
        self.metrics = metrics
    }

    // MARK: - Window drag

    // A drag targets the panes of a *managed* space — `managedLayout`, fullscreen
    // included. The three handlers below asked a copy of that without the fullscreen
    // half until 2026-12-05.

    func windowDragBegan(_ windowID: WindowID, at point: CGPoint) {
        guard !host.isSuspended else { return }
        isDragging = true
        // This drag decides where the window goes; any claim from the previous one
        // is stale from here on.
        host.releaseClaim(on: windowID)
        guard let display = displays.display(containing: point),
              let (key, layout) = host.managedLayout(on: display) else { return }
        sourcePane = host.stacks(for: key)?.pane(of: windowID)
        // The overlay takes over every pane body for the length of the drag, on every
        // display: leaving the placeholders up would double the fill and the label in
        // exactly the panes the user is aiming at.
        furniture.emptyPanes.hide()
        showOverlay(on: display, layout: layout, key: key, highlighted: LayoutEngine.paneID(at: point, in: layout))
    }

    func windowDragMoved(_ windowID: WindowID, to point: CGPoint) {
        guard !host.isSuspended else { return }
        guard let display = displays.display(containing: point) else { return }
        guard let (key, layout) = host.managedLayout(on: display) else {
            furniture.hideOverlays()
            return
        }
        // Dragging onto a different display targets that display's panes.
        showOverlay(on: display, layout: layout, key: key, highlighted: LayoutEngine.paneID(at: point, in: layout))
    }

    func windowDragEnded(_ windowID: WindowID, at point: CGPoint) {
        let startedIn = sourcePane
        defer {
            furniture.hideOverlays()
            sourcePane = nil
            isDragging = false
            // After the state cleanup, so `Furniture.showEmptyPanes` no longer sees a drag
            // in progress. It cannot be left to the refresh below: the "dropped outside
            // any pane" and "no display" paths return without one, so nothing else
            // would bring the placeholders back after `windowDragBegan` hid them.
            if !host.isSuspended { host.dragDidEnd() }
        }
        // After the `defer`, so a drag that started before the pause still leaves
        // the drag state clean.
        guard !host.isSuspended else { return }

        guard let display = displays.display(containing: point) else { return }
        guard let (key, layout) = host.managedLayout(on: display),
              let pane = LayoutEngine.paneID(at: point, in: layout) else {
            // Dropped outside any pane — onto a native space, another display,
            // or the gap below the layout. Dragging a window out is how you
            // remove it from a pane, so honour that.
            if startedIn != nil {
                appLog(Log.layout, "layout", "\(host.windowLabel(windowID)) dropped outside any pane — detached")
                host.detach(windowID)
            }
            return
        }
        // Dropped where it started: leave everything alone, including tab order,
        // but put the window back on its pane frame.
        if host.stacks(for: key)?.pane(of: windowID) == pane, startedIn == pane {
            host.refresh(reason: "drag returned to source pane", allowRaise: true)
            return
        }
        // `assign` logs the move itself, including where the window came from.
        host.assign(windowID, toPane: pane, key: key, slot: nil, source: "drop")
    }

    // MARK: - Tab drag

    /// Where a dragged tab would land: a slot in a header, or — over a pane body — the
    /// end of that pane (`slot` nil). `panel` is the tab bar that owns the header, so
    /// only that one draws the insertion bar.
    private struct TabDropTarget {
        let key: SpaceKey
        let display: DisplayInfo
        let layout: LayoutResult
        let paneID: PaneID
        let slot: Int?
        let panel: TabBarPanel?
    }

    /// Headers first: they sit inside their pane's rect, and a pointer over one means
    /// "between these tabs", not "anywhere in this pane".
    private func tabDropTarget(at point: CGPoint) -> TabDropTarget? {
        guard let display = displays.display(containing: point),
              let (key, layout) = host.managedLayout(on: display) else { return nil }
        for panel in furniture.tabBars.all where panel.displayUUID == display.uuid && panel.isVisible {
            if let hit = panel.tabDropSlot(atAX: point) {
                return TabDropTarget(key: key, display: display, layout: layout, paneID: hit.paneID, slot: hit.slot, panel: panel)
            }
        }
        // `paneID(at:)` already refuses a point outside the tree's band, which is what
        // makes a drop away from the layout a cancel.
        guard let pane = LayoutEngine.paneID(at: point, in: layout) else { return nil }
        return TabDropTarget(key: key, display: display, layout: layout, paneID: pane, slot: nil, panel: nil)
    }

    /// A tab is being dragged — from any header, to any header or pane body, on any
    /// display. Shares `isDragging` with a window drag: the placeholders and the
    /// overlay are the same furniture, and the overlay owns the pane bodies for the
    /// length of either.
    func tabDragMoved(_ windowID: WindowID, to point: CGPoint) {
        guard !host.isSuspended else { return }
        if !isDragging {
            isDragging = true
            furniture.emptyPanes.hide()
            appLog(Log.layout, "layout", "tab drag: \(host.windowLabel(windowID)) picked up")
        }
        let target = tabDropTarget(at: point)
        let insertion = target.flatMap { target in
            target.panel.flatMap { panel in target.slot.map { (panel: panel, paneID: target.paneID, slot: $0) } }
        }
        furniture.showTabDrag(dragging: windowID, insertion: insertion)
        // The body overlay only for a body target. Over a header the insertion bar is
        // the whole answer, and lighting the pane as well would say "anywhere in here".
        if let target, target.slot == nil {
            showOverlay(on: target.display, layout: target.layout, key: target.key, highlighted: target.paneID)
        } else {
            furniture.hideOverlays()
        }
    }

    func tabDragEnded(_ windowID: WindowID, at point: CGPoint) {
        let target = tabDropTarget(at: point)
        endTabDrag()
        guard !host.isSuspended else { return }
        defer { host.dragDidEnd() }
        // Unlike a window drag, missing the layout is a **cancel**, not a detach: a tab
        // is not the window, and letting go of one over the desktop should not be what
        // takes a window out of tabbing.
        guard let target else {
            appLog(Log.layout, "layout", "tab drag: \(host.windowLabel(windowID)) dropped outside any pane — nothing changed")
            return
        }
        // Onto its own pane's body, or into either gap beside itself: nothing to do,
        // and a refresh plus a raise would be noise in the log and on screen.
        if host.stacks(for: target.key)?.dropChangesNothing(windowID, to: target.paneID, slot: target.slot) == true {
            appLog(Log.layout, "layout", "tab drag: \(host.windowLabel(windowID)) dropped where it was")
            return
        }
        host.dropTab(windowID, toPane: target.paneID, key: target.key, slot: target.slot)
    }

    /// The header the drag started in was hidden mid-drag — a space switch, say — so
    /// its mouse-up will never come. Nothing is committed.
    func tabDragCancelled(_ windowID: WindowID) {
        guard isDragging else { return }
        endTabDrag()
        appLog(Log.layout, "layout", "tab drag: \(host.windowLabel(windowID)) cancelled — its header was hidden")
        if !host.isSuspended { host.dragDidEnd() }
    }

    private func endTabDrag() {
        furniture.clearTabDrag()
        furniture.hideOverlays()
        isDragging = false
    }

    private func showOverlay(on display: DisplayInfo, layout: LayoutResult, key: SpaceKey, highlighted: PaneID?) {
        furniture.overlay(on: display.uuid).show(
            paneRects: layout.panes.map(\.rect),
            highlighted: highlighted.flatMap { pane in layout.panes.firstIndex { $0.paneID == pane } },
            tabCounts: layout.panes.map { $0.windows.count },
            tabBarHeight: metrics().tabBarHeight
        )
    }
}
