import AppKit
import TabPanesCore

/// A panel kept in a per-display pool.
protocol PooledPanel: NSWindow {
    func hidePanel()
}

extension TabBarPanel: PooledPanel {}
extension ColumnDividerPanel: PooledPanel {}
extension EmptyPanePanel: PooledPanel {}

/// Panels of one kind, per display, **pooled by count rather than identified**: the
/// set of headers, dividers or empty panes changes shape whenever the tree does, and
/// each panel is told what it shows every time it is shown.
final class PanelPool<Panel: PooledPanel> {
    private var byDisplay: [String: [Panel]] = [:]
    private let make: (String) -> Panel

    init(make: @escaping (_ displayUUID: String) -> Panel) {
        self.make = make
    }

    var all: [Panel] { byDisplay.values.flatMap { $0 } }

    /// Exactly `count` panels for a display: new ones made as needed, the surplus
    /// hidden and closed.
    func panels(on displayUUID: String, count: Int) -> [Panel] {
        var panels = byDisplay[displayUUID] ?? []
        while panels.count < count { panels.append(make(displayUUID)) }
        while panels.count > count {
            let panel = panels.removeLast()
            panel.hidePanel()
            panel.close()
        }
        byDisplay[displayUUID] = panels
        return panels
    }

    /// Hides one display's panels, or every display's when `displayUUID` is nil. They
    /// stay pooled.
    func hide(on displayUUID: String? = nil) {
        guard let displayUUID else { return all.forEach { $0.hidePanel() } }
        byDisplay[displayUUID]?.forEach { $0.hidePanel() }
    }

    /// Panels for displays that went away go with them.
    func forget(displaysOtherThan attached: Set<String>) {
        for (uuid, panels) in byDisplay where !attached.contains(uuid) {
            panels.forEach { $0.hidePanel(); $0.close() }
            byDisplay.removeValue(forKey: uuid)
        }
    }
}

/// One display's tiled space as its furniture draws it, read from the live model once
/// per pass by `TabController.scene(on:key:layout:)`.
struct FurnitureScene {
    let display: DisplayInfo
    /// Geometry: where each pane, header and divider is.
    let layout: LayoutResult
    /// Membership and the active tab, from the **live model** — never the layout's
    /// copy. Activating a tab changes which window is raised without recomputing
    /// geometry, so the layout's idea of "active" goes stale the moment a tab is
    /// clicked; reading it is why the highlight once never moved.
    let stacks: ColumnStacks?
    let focusedPane: PaneID?
    let metrics: LayoutMetrics
    /// A window or tab drag is in progress, and `DropZoneOverlay` owns the pane bodies.
    let isDragging: Bool
    let showsTabCloseButtons: Bool
    /// The windows whose tab is a floating one, marked as such.
    let floatingTabs: Set<WindowID>
    /// The apps with a floating window on this desktop.
    let floatingApps: [FloatingApp]
    /// The user's on-screen windows at the normal level, **front to back**, and whether
    /// we tab each — what `FurnitureOrder.anchor` reads to place every panel.
    let windowStack: [(windowID: WindowID, frame: CGRect, isTabbed: Bool)]

    func windows(in pane: LayoutResult.Pane) -> [WindowID] {
        stacks?.windows(inPane: pane.paneID) ?? pane.windows
    }
}

/// Everything we draw over the desktop for the tiled spaces — headers, dividers,
/// empty-pane placeholders, drop zones — plus the app-icon cache the headers and the
/// palette share.
///
/// It owns the panels **and decides what each shows** from a `FurnitureScene`, so
/// "hide everything", "a display went away" and "draw this space" each have one
/// implementation rather than one per kind of panel. What the panels *do* when pressed
/// is wired by `TabController` in the makers it passes in, because every one of those
/// is a model action.
final class Furniture {
    let tabBars: PanelPool<TabBarPanel>
    let dividers: PanelPool<ColumnDividerPanel>
    let emptyPanes = PanelPool<EmptyPanePanel> { EmptyPanePanel(displayUUID: $0) }
    private var overlays: [String: DropZoneOverlay] = [:]
    private var icons: [String: NSImage] = [:]
    private let snapshot: (WindowID) -> WindowSnapshot?
    private let isManuallySized: (WindowID) -> Bool

    init(
        makeTabBar: @escaping (_ displayUUID: String) -> TabBarPanel,
        makeDivider: @escaping (_ displayUUID: String) -> ColumnDividerPanel,
        snapshot: @escaping (WindowID) -> WindowSnapshot?,
        isManuallySized: @escaping (WindowID) -> Bool
    ) {
        tabBars = PanelPool(make: makeTabBar)
        dividers = PanelPool(make: makeDivider)
        self.snapshot = snapshot
        self.isManuallySized = isManuallySized
    }

    // MARK: - Drawing a space

    /// Headers, dividers and placeholders for one display's space.
    func show(_ scene: FurnitureScene) {
        showTabBars(scene)
        showDividers(scene)
        showEmptyPanes(scene)
    }

    private func showTabBars(_ scene: FurnitureScene) {
        let floatingApps = scene.floatingApps.map {
            FloatingAppItem(app: $0, icon: icon(bundleID: $0.bundleID, pid: $0.pid))
        }
        let models = scene.layout.panes.map { pane in
            let windowIDs = scene.windows(in: pane)
            let active = scene.stacks?.activeWindow(inPane: pane.paneID) ?? pane.activeWindow
            return TabPaneModel(
                paneID: pane.paneID,
                tabBarRect: pane.tabBarRect,
                tabs: windowIDs.map { windowID in
                    let snapshot = snapshot(windowID)
                    return TabItem(
                        windowID: windowID,
                        title: snapshot?.title ?? "",
                        appName: snapshot?.appName ?? "Window \(windowID)",
                        icon: icon(for: snapshot),
                        isActive: active == windowID,
                        isFloating: scene.floatingTabs.contains(windowID)
                    )
                },
                isFocused: scene.focusedPane == pane.paneID,
                // From the mark, never from comparing frames. Terminal quantises
                // to whole character cells and a stubborn window gets centred, so
                // a frame comparison would leave the button showing forever on
                // panes that are already as fitted as they will ever get.
                needsRefit: windowIDs.contains(where: isManuallySized),
                // Closing the only pane is refused by the model, so the button is
                // drawn disabled there, with the reason in its tooltip.
                canClose: scene.stacks?.canClose(pane.paneID) ?? false,
                showsTabCloseButtons: scene.showsTabCloseButtons,
                minimumTabWidth: scene.metrics.effectiveMinimumTabWidth,
                floatingApps: floatingApps
            )
        }

        // Grouped into bands of headers at the same height, one panel each. A single
        // panel over every header would span the windows between two rows; see
        // `TabBarPanel`.
        let bands = Dictionary(grouping: models) { $0.tabBarRect.minY.rounded() }
            .sorted { $0.key < $1.key }
            .map(\.value)

        let paneRects = Dictionary(uniqueKeysWithValues: scene.layout.panes.map { ($0.paneID, $0.rect) })
        let panels = tabBars.panels(on: scene.display.uuid, count: bands.count)
        for (panel, band) in zip(panels, bands) {
            // A band spans several panes; it sits above the frontmost of their windows.
            let anchor = FurnitureOrder.anchor(over: band.compactMap { paneRects[$0.paneID] }, in: scene.windowStack)
            panel.update(panes: band, above: anchor)
        }
    }

    private func showDividers(_ scene: FurnitureScene) {
        let layout = scene.layout
        let panels = dividers.panels(on: scene.display.uuid, count: layout.dividers.count)
        let usable = LayoutEngine.usableArea(scene.display.visibleFrame, metrics: scene.metrics)
        for (panel, divider) in zip(panels, layout.dividers) {
            panel.show(
                above: FurnitureOrder.anchor(over: [divider.leadingRect, divider.trailingRect], in: scene.windowStack),
                divider: divider,
                usable: usable,
                range: LayoutEngine.dividerRange(
                    divider.fractions,
                    index: divider.index,
                    axis: divider.axis,
                    in: divider.nodeRect,
                    metrics: scene.metrics
                )
            )
        }
    }

    /// Also called on its own at the end of a drag, which hid them: two of the drop
    /// paths return without a refresh of any kind.
    func showEmptyPanes(_ scene: FurnitureScene) {
        // `DropZoneOverlay` owns the pane bodies for the length of a drag, and it draws
        // the same fill and the same text — leaving these up doubles both. The guard is
        // here rather than only at the drag boundaries because AX notifications refresh
        // repeatedly *while* a window is being dragged.
        guard !scene.isDragging else { return emptyPanes.hide(on: scene.display.uuid) }
        let empty = scene.layout.panes.enumerated().compactMap { index, pane -> (CGRect, Int)? in
            scene.windows(in: pane).isEmpty ? (pane.windowFrame, index + 1) : nil
        }
        let panels = emptyPanes.panels(on: scene.display.uuid, count: empty.count)
        for (panel, pane) in zip(panels, empty) {
            panel.show(paneFrameAX: pane.0, paneNumber: pane.1)
        }
    }

    /// The persistent furniture of one display: headers, dividers and placeholders.
    func hide(on displayUUID: String) {
        tabBars.hide(on: displayUUID)
        dividers.hide(on: displayUUID)
        emptyPanes.hide(on: displayUUID)
    }

    /// Every panel on every display, drop zones included.
    func hideAll() {
        tabBars.hide()
        dividers.hide()
        emptyPanes.hide()
        hideOverlays()
    }

    func forget(displaysOtherThan attached: Set<String>) {
        tabBars.forget(displaysOtherThan: attached)
        dividers.forget(displaysOtherThan: attached)
        emptyPanes.forget(displaysOtherThan: attached)
        for (uuid, overlay) in overlays where !attached.contains(uuid) {
            overlay.hideOverlay()
            overlay.close()
            overlays.removeValue(forKey: uuid)
        }
    }

    /// Panel frames are AppKit; everything about pointers here is AX.
    ///
    /// Every header and divider panel is sized to what it actually draws — a header
    /// band or a divider's own gap — so a frame test is the same as asking whether the
    /// point is over our furniture. That is the second reason tab bars are one panel
    /// per band: a panel spanning the whole tree would report most of the display as
    /// obstructed and leave the desktop-move gesture with nowhere to grab.
    func covers(_ pointAX: CGPoint) -> Bool {
        let panels: [NSWindow] = tabBars.all + dividers.all
        return panels.contains { panel in
            panel.isVisible && DisplayGeometry.axRect(fromAppKit: panel.frame).contains(pointAX)
        }
    }

    // MARK: - Tab drag

    /// Fades the dragged tab in whichever header draws it, and puts the insertion bar in
    /// the one header the drop would land in. Every other header is told to show none, or
    /// the bar would linger where the pointer has just left.
    func showTabDrag(dragging windowID: WindowID, insertion: (panel: TabBarPanel, paneID: PaneID, slot: Int)?) {
        for panel in tabBars.all {
            let indicator = insertion.flatMap { $0.panel === panel ? (paneID: $0.paneID, slot: $0.slot) : nil }
            panel.showTabDrag(dragging: windowID, indicator: indicator)
        }
    }

    /// Every header back to normal: no faded tab, no insertion bar.
    func clearTabDrag() {
        tabBars.all.forEach { $0.showTabDrag(dragging: nil, indicator: nil) }
    }

    // MARK: - Drop zones

    /// The display's drop-zone overlay, hiding every other display's: overlays must not
    /// linger while a drag crosses a bezel.
    func overlay(on displayUUID: String) -> DropZoneOverlay {
        for (uuid, other) in overlays where uuid != displayUUID { other.hideOverlay() }
        if let overlay = overlays[displayUUID] { return overlay }
        let overlay = DropZoneOverlay(displayUUID: displayUUID)
        overlays[displayUUID] = overlay
        return overlay
    }

    func hideOverlays() {
        overlays.values.forEach { $0.hideOverlay() }
    }

    // MARK: - Icons

    /// Cached per bundle id, so naming a window in a header and in the palette costs
    /// one `NSRunningApplication` lookup rather than one each.
    func icon(for snapshot: WindowSnapshot?) -> NSImage? {
        snapshot.flatMap { icon(bundleID: $0.bundleID, pid: $0.pid) }
    }

    private func icon(bundleID: String, pid: pid_t) -> NSImage? {
        guard !bundleID.isEmpty else { return nil }
        if let cached = icons[bundleID] { return cached }
        guard let icon = NSRunningApplication(processIdentifier: pid)?.icon else { return nil }
        icons[bundleID] = icon
        return icon
    }
}
