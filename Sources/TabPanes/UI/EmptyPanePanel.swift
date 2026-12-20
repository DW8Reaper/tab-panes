import AppKit
import TabPanesCore

/// The persistent frame drawn in the body of a pane that holds no tabs.
///
/// A pane with no windows already says so in its *header*, but its body was bare
/// wallpaper — so an empty column or row was invisible *as a pane*: nothing showed how
/// big it was, where its edges were, or that dropping a window there was a thing you
/// could do. The only time its shape was ever drawn was mid-drag, by `DropZoneOverlay`.
///
/// It is therefore drawn by `DropZoneView` itself, with `isHighlighted: false` — the
/// same fill, stroke, radius, inset and label as an unhighlighted drop zone, by
/// construction rather than by resemblance.
///
/// **One panel per empty pane, not one per display** — the `ColumnDividerPanel` rule
/// for the `ColumnDividerPanel` reason: a panel sized to the union of the empty panes
/// would span the windows sitting between them.
///
/// **Below every ordinary window** (`PanelLevel.emptyPane`), which is the one place our
/// furniture goes behind. There are no managed windows in an empty pane, so nothing of
/// ours is hidden; and a floating dialog or a window being dragged across the area then
/// draws over the placeholder instead of wearing an accent tint.
final class EmptyPanePanel: OverlayPanel {
    let displayUUID: String
    private let zoneView = DropZoneView()

    /// Below this in either axis, don't draw at all: the 6 pt inset inverts on a
    /// sliver, and a badge nobody can read is worse than a bare pane.
    private static let minimumSize: CGFloat = 24

    /// The last geometry actually applied. Verification passes come through every
    /// 0.35 s while an app is still settling; without this each one would move the
    /// panel and repaint it for no visible change.
    private var lastShown: (frameAX: CGRect, paneNumber: Int)?

    init(displayUUID: String) {
        self.displayUUID = displayUUID
        // A click in an empty pane belongs to whatever is behind it — the desktop, or a
        // window passing through. This panel is a label, never a target.
        super.init(level: PanelLevel.emptyPane, hasShadow: false, clickThrough: true)
        contentView = zoneView
    }


    /// - Parameters:
    ///   - paneFrameAX: `LayoutResult.Pane.windowFrame` in AX coordinates — **not** the
    ///     pane rect less the tab bar height the way the drag overlay trims it.
    ///     `windowFrame` is already exactly where a window dropped in this pane would
    ///     land, header spacings and strip all subtracted, so the placeholder marks the
    ///     real target rather than a cruder re-derivation of it.
    ///   - paneNumber: the pane's 1-based position in reading order, so the badge agrees
    ///     with `--inspect`'s P-numbering and with the drop zone's own label.
    func show(paneFrameAX: CGRect, paneNumber: Int) {
        guard paneFrameAX.width >= Self.minimumSize, paneFrameAX.height >= Self.minimumSize else {
            hidePanel()
            return
        }
        if lastShown?.frameAX != paneFrameAX || lastShown?.paneNumber != paneNumber {
            lastShown = (paneFrameAX, paneNumber)
            let appKitFrame = DisplayGeometry.appKitRect(fromAX: paneFrameAX)
            setFrame(appKitFrame, display: false)
            zoneView.frame = CGRect(origin: .zero, size: appKitFrame.size)
            zoneView.zones = [DropZoneView.Zone(
                rect: zoneView.bounds,
                index: paneNumber - 1,
                isHighlighted: false,
                tabCount: 0
            )]
            zoneView.needsDisplay = true
        }
        if !isVisible { orderFront(nil) }
    }

    func hidePanel() {
        lastShown = nil
        orderOut(nil)
    }
}
