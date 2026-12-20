import AppKit
import TabPanesCore

/// The draggable band between two adjacent panes — a column boundary or a row one.
///
/// **One panel per divider, not one per display.** A single panel spanning the
/// usable area would sit above every window (see `PanelLevel`), and whether a
/// click on its transparent region reaches the window underneath is window-server
/// behaviour we would rather not bet the whole desktop on. A panel that *is* the
/// grab band can only ever intercept clicks in the gap between two panes, which
/// is precisely where nothing else lives — and that gap is guaranteed to exist by
/// `LayoutEngine.minimumDividerGap`, which floors it on **both** axes.
///
/// The panel does grow, for the duration of a drag, to the whole usable area so
/// the ghost line and the two pane outlines have somewhere to draw. That is
/// safe: once a view has taken a mouse-down, every event up to mouse-up goes to
/// it regardless of how its window is resized.
///
/// Nothing is reframed while the pointer moves. Firefox needs several 0.35 s
/// staged passes to accept a single frame (`FrameStrategy.staged`), so it cannot
/// track a pointer; the drag previews, and the commit happens once, on release.
final class ColumnDividerPanel: OverlayPanel {
    let displayUUID: String

    /// The divider and its new centre along its own axis, in AX coordinates. Fires
    /// on mouse-up only.
    ///
    /// The divider is handed back rather than an index: the set of dividers changes
    /// shape whenever the tree does, so a panel pooled by position must be told which
    /// one it is, and passing it back is what lets the commit read the split's own
    /// box and fractions off it.
    var onCommit: ((LayoutResult.Divider, CGFloat) -> Void)?

    private let dividerView = ColumnDividerView()
    private var divider: LayoutResult.Divider?
    private var usableAX: CGRect = .zero
    /// Where the divider's centre may go, in AX coordinates along its axis. Kept in
    /// AX and converted on each geometry change rather than carried around as local
    /// coordinates that then have to be shifted by hand.
    private var rangeAX: ClosedRange<CGFloat>?
    /// The last geometry actually applied. Verification passes call `show` every
    /// 0.35 s while an app is still settling; without this each one would move the
    /// panel and repaint it for no visible change.
    private var lastShown: (divider: LayoutResult.Divider, range: ClosedRange<CGFloat>?)?

    init(displayUUID: String) {
        self.displayUUID = displayUUID
        // Normal level, ordered above its neighbours' front window; `.floating` only for
        // a drag. Its clicks never compete with the tab bars': this panel *is* its gap,
        // and the tab bar's hit test declines the break between two headers.
        super.init(level: PanelLevel.divider, hasShadow: false)
        contentView = dividerView

        dividerView.onDragBegan = { [weak self] in self?.beginDrag() }
        dividerView.onDragEnded = { [weak self] local in self?.endDrag(atLocal: local) }
    }


    /// - Parameters:
    ///   - divider: which divider this panel now is. Its `rect` is the whole gap and
    ///     its `leadingRect`/`trailingRect` are the two panes to outline while dragging.
    ///   - usable: the area the tree tiles, grown into during a drag.
    ///   - range: where the divider's centre may go, in AX coordinates along its axis.
    func show(above anchor: WindowID?, divider: LayoutResult.Divider, usable: CGRect, range: ClosedRange<CGFloat>?) {
        self.divider = divider
        usableAX = usable
        rangeAX = range
        // A refresh mid-drag must not move the panel out from under the pointer;
        // the geometry it just recorded is picked up when the drag finishes.
        guard !dividerView.isDragging else { return }
        if lastShown?.divider != divider || lastShown?.range != range {
            lastShown = (divider, range)
            applyIdleGeometry()
        }
        restack(above: anchor)
    }

    func hidePanel() {
        dividerView.cancelDrag()
        level = PanelLevel.divider
        lastShown = nil
        orderOut(nil)
    }

    // MARK: - Geometry

    /// Idle: the panel *is* the band, so it can intercept nothing else.
    private func applyIdleGeometry() {
        guard let divider else { return }
        let frameRect = DisplayGeometry.appKitRect(fromAX: divider.rect)
        guard frameRect.width > 0, frameRect.height > 0 else {
            orderOut(nil)
            return
        }
        setFrame(frameRect, display: false)
        dividerView.frame = CGRect(origin: .zero, size: frameRect.size)
        dividerView.configure(
            axis: divider.axis,
            band: CGRect(origin: .zero, size: frameRect.size),
            outlines: [],
            allowedRange: localRange(in: frameRect)
        )
    }

    /// Dragging: grow to the usable area so the preview has room.
    private func beginDrag() {
        guard let divider else { return }
        // Whatever the refresh after the drop decides, it must be applied.
        lastShown = nil
        // Up over the panes' windows for the preview, and back down in `endDrag`.
        level = PanelLevel.dividerDrag
        orderFront(nil)
        let frameRect = DisplayGeometry.appKitRect(fromAX: usableAX)
        setFrame(frameRect, display: false)
        dividerView.frame = CGRect(origin: .zero, size: frameRect.size)
        dividerView.configure(
            axis: divider.axis,
            band: DisplayGeometry.local(divider.rect, in: frameRect),
            outlines: [divider.leadingRect, divider.trailingRect].map { DisplayGeometry.local($0, in: frameRect) },
            allowedRange: localRange(in: frameRect)
        )
    }

    private func endDrag(atLocal local: CGFloat) {
        guard let divider else { return }
        let position = axPosition(fromLocal: local, in: frame, axis: divider.axis)
        // Restore the band-sized panel before the commit: the refresh it triggers
        // will resize it again anyway, and leaving a full-screen panel up in the
        // meantime is the one state this design is trying to avoid.
        applyIdleGeometry()
        level = PanelLevel.divider
        onCommit?(divider, position)
    }

    private func localRange(in panelFrame: CGRect) -> ClosedRange<CGFloat>? {
        guard let divider, let rangeAX else { return nil }
        let first = localPosition(fromAX: rangeAX.lowerBound, in: panelFrame, axis: divider.axis)
        let second = localPosition(fromAX: rangeAX.upperBound, in: panelFrame, axis: divider.axis)
        return min(first, second)...max(first, second)
    }

    /// The one place AX and AppKit meet for a drag position.
    ///
    /// x is identical in both systems, so a column divider only shifts by the panel
    /// origin. y is not — AppKit's origin is bottom-left — so a row divider both
    /// shifts **and** inverts, which is why the allowed range has to be re-ordered
    /// after conversion rather than mapped end for end.
    private func localPosition(fromAX position: CGFloat, in panelFrame: CGRect, axis: PaneAxis) -> CGFloat {
        switch axis {
        case .horizontal:
            return position - panelFrame.minX
        case .vertical:
            return DisplayGeometry.appKitPoint(fromAX: CGPoint(x: 0, y: position)).y - panelFrame.minY
        }
    }

    private func axPosition(fromLocal position: CGFloat, in panelFrame: CGRect, axis: PaneAxis) -> CGFloat {
        switch axis {
        case .horizontal:
            return panelFrame.minX + position
        case .vertical:
            return DisplayGeometry.axPoint(fromAppKit: CGPoint(x: 0, y: panelFrame.minY + position)).y
        }
    }
}

/// Paints the grip and, while dragging, the ghost line and pane outlines.
final class ColumnDividerView: NSView {
    var onDragBegan: (() -> Void)?
    /// Reports the release position along the divider's axis, in this view's
    /// coordinates.
    var onDragEnded: ((CGFloat) -> Void)?

    private(set) var isDragging = false
    private(set) var allowedRange: ClosedRange<CGFloat>?

    private var axis: PaneAxis = .horizontal
    /// The grab band in this view's coordinates. Equal to `bounds` when idle, a
    /// narrow strip once the panel has grown for a drag.
    private var bandRect: CGRect = .zero
    private var outlines: [CGRect] = []
    /// Along the axis: an x for a column boundary, a y for a row one.
    private var ghostPosition: CGFloat = 0
    private var isHovered = false

    /// Thickness of the pill across the band, and its length along it.
    private let gripThickness: CGFloat = 4
    private let gripLength: CGFloat = 44

    func configure(axis: PaneAxis, band: CGRect, outlines: [CGRect], allowedRange: ClosedRange<CGFloat>?) {
        self.axis = axis
        bandRect = band
        self.outlines = outlines
        self.allowedRange = allowedRange
        updateTrackingAreas()
        needsDisplay = true
    }

    func cancelDrag() {
        guard isDragging else { return }
        isDragging = false
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        let isLit = isHovered || isDragging

        // The *whole* band is filled, not just the visible grip. A wholly
        // transparent region is not dependably clickable, and the band — not the
        // grip — is the grab area we promised the user.
        //
        // Lit, that fill is the accent colour rather than a stronger grey. The band
        // is a few points of translucency sitting over whatever wallpaper and window
        // edges happen to be behind it, and a grey wash at any alpha subtle enough
        // not to look like a bug simply disappears against a busy background.
        //
        // Idle it *is* a grey wash, but a legible one: at 0.03 the band was invisible
        // over a photograph, so a boundary only announced itself once the pointer was
        // already on it. The gap between this and the lit accent is what still says
        // "this is the one under the pointer".
        if isLit {
            NSColor.controlAccentColor.withAlphaComponent(0.30).setFill()
        } else {
            NSColor.labelColor.withAlphaComponent(0.12).setFill()
        }
        // The band is only as wide as the gap, which `minimumDividerGap` now floors
        // at 6 pt, so both the corner radius and the grip below are derived from it
        // rather than being constants: a 4 pt radius on a 4 pt-wide path draws a
        // lozenge instead of a rounded rule.
        let horizontal = axis == .horizontal
        let bandShortSide = horizontal ? bandRect.width : bandRect.height
        let bandRadius = min(4, max(0, bandShortSide / 2))
        let band = NSBezierPath(roundedRect: bandRect.insetBy(dx: 1, dy: 1), xRadius: bandRadius, yRadius: bandRadius)
        band.fill()
        if isLit {
            // A hairline so the band keeps a defined edge over a light window.
            NSColor.controlAccentColor.setStroke()
            band.lineWidth = 1
            band.stroke()
        }

        // A short pill rather than a full-length rule: the divider should read as
        // a handle, not as a border drawn around every pane. It thickens when lit
        // so the change is legible from the corner of the eye, not only head-on.
        // Laid along the band, so a row divider's handle is wide and flat.
        //
        // Clamped to the band: both 4 and the lit 6 are wider than a 6 pt gap can
        // draw, and a pill wider than its band is a pill with its ends cut off.
        let thickness = min(isLit ? gripThickness + 2 : gripThickness, max(0, bandShortSide - 2))
        let length = isLit ? gripLength * 1.5 : gripLength
        let width = horizontal ? thickness : min(length, bandRect.width)
        let height = horizontal ? min(length, bandRect.height) : thickness
        let grip = CGRect(
            x: bandRect.midX - width / 2,
            y: bandRect.midY - height / 2,
            width: width,
            height: height
        )
        // Secondary, not tertiary: the idle band is visible now, so the pill sits on
        // something rather than being the only thing there is to see.
        (isLit ? NSColor.white : NSColor.secondaryLabelColor).setFill()
        let radius = thickness / 2
        NSBezierPath(roundedRect: grip, xRadius: radius, yRadius: radius).fill()

        guard isDragging else { return }

        // The two panes that will change, so it is obvious the rest stay put.
        NSColor.controlAccentColor.withAlphaComponent(0.35).setStroke()
        for outline in outlines {
            let path = NSBezierPath(roundedRect: outline.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
            path.lineWidth = 1.5
            path.stroke()
            NSColor.controlAccentColor.withAlphaComponent(0.06).setFill()
            path.fill()
        }

        // The ghost runs *across* the axis being dragged: a vertical line for a
        // column boundary, a horizontal one for a row boundary.
        NSColor.controlAccentColor.setFill()
        let ghost = horizontal
            ? CGRect(x: ghostPosition - 1, y: bandRect.minY, width: 2, height: bandRect.height)
            : CGRect(x: bandRect.minX, y: ghostPosition - 1, width: bandRect.width, height: 2)
        NSBezierPath(roundedRect: ghost, xRadius: 1, yRadius: 1).fill()
    }

    // MARK: - Interaction

    /// Only the band takes clicks; the rest of the panel — which only exists at
    /// all while dragging — is not ours to intercept.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        guard bandRect.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        guard bandRect.width > 0, bandRect.height > 0 else { return }
        // `.activeAlways` because another app is frontmost essentially always —
        // the same reason the tab bar's hover tracking uses it.
        //
        // `.mouseMoved` is here for the cursor, not for the highlight: see
        // `applyResizeCursor`.
        addTrackingArea(NSTrackingArea(
            rect: bandRect,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways],
            owner: self,
            userInfo: nil
        ))
    }

    /// Set the cursor directly rather than relying on `cursorUpdate` alone.
    ///
    /// We are an `LSUIElement` agent and this is a `.nonactivatingPanel`, so our
    /// application is never the active one. Cursor management is arbitrated for
    /// the *active* app, which means `cursorUpdate` and `NSView.addCursorRect`
    /// are unreliable here — and the frontmost app re-asserts its own cursor as
    /// the pointer moves. Setting it on every tracked move is what actually makes
    /// the resize cursor stick over the band.
    private func applyResizeCursor() {
        (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set()
    }

    override func cursorUpdate(with event: NSEvent) {
        applyResizeCursor()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyResizeCursor()
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        applyResizeCursor()
        guard !isHovered else { return }
        // A tracking area's enter event can be missed when the panel is resized or
        // ordered in under a stationary pointer; a move inside the band says the
        // same thing.
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        guard !isDragging else { return }
        isHovered = false
        // Hand the cursor back rather than leaving a resize arrow over someone
        // else's window.
        NSCursor.arrow.set()
        needsDisplay = true
    }

    /// These are ordinary AppKit events on our own panel. `DragMonitor` is not
    /// involved and stays listen-only.
    override func mouseDown(with event: NSEvent) {
        isDragging = true
        // Growing the panel changes this view's coordinate system, so the pointer
        // is re-read from the screen afterwards rather than converted from an
        // event that predates the resize.
        onDragBegan?()
        updateGhost(toScreen: NSEvent.mouseLocation)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        // The pointer spends the drag outside the band, so nothing else is
        // re-asserting the resize cursor for us.
        applyResizeCursor()
        updateGhost(toScreen: NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        updateGhost(toScreen: NSEvent.mouseLocation)
        isDragging = false
        isHovered = false
        NSCursor.arrow.set()
        onDragEnded?(ghostPosition)
    }

    /// `NSEvent.mouseLocation` is AppKit coordinates, which is what this view draws
    /// in — the conversion back to AX happens once, in the panel, at commit.
    private func updateGhost(toScreen screen: CGPoint) {
        guard let window else { return }
        var position = axis == .horizontal
            ? screen.x - window.frame.minX
            : screen.y - window.frame.minY
        if let allowedRange {
            position = min(max(position, allowedRange.lowerBound), allowedRange.upperBound)
        }
        guard position != ghostPosition else { return }
        ghostPosition = position
        needsDisplay = true
    }
}
