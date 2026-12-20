import AppKit

/// A copy of the tab being dragged, following the pointer.
///
/// One shared panel, like `HeaderTooltipPanel`, because a drag crosses panels: it
/// starts in one band's header and may end over another band, another pane's body or
/// another display, and only something above all of them can follow it there. The
/// tab bar view that took the press drives it — it alone knows how the tab looks and
/// where in it the pointer grabbed — and the drop is still decided by
/// `DragCoordinator`, never by where this is drawn.
///
/// `clickThrough`: it sits directly under the pointer, so it must never be what a
/// mouse-up lands on.
final class TabDragGhostPanel: OverlayPanel {
    static let shared = TabDragGhostPanel()

    private let imageView = NSImageView()
    /// From the panel's origin to the pointer, so the tab stays grabbed where it was
    /// pressed rather than jumping to centre on the pointer.
    private var grabOffset: CGPoint = .zero

    private init() {
        super.init(level: PanelLevel.tabDragGhost, hasShadow: true, clickThrough: true)
        imageView.imageScaling = .scaleNone
        contentView = imageView
        // Translucent enough that the insertion bar and the lit pane show through it.
        alphaValue = 0.85
    }

    /// - Parameters:
    ///   - image: the tab as drawn, at its own size.
    ///   - offset: the pointer's position inside that image, bottom-left origin.
    func begin(image: NSImage, grabbedAt offset: CGPoint) {
        imageView.image = image
        grabOffset = offset
        setContentSize(image.size)
    }

    /// `pointer` is in AppKit screen coordinates — `NSEvent.mouseLocation`.
    func follow(_ pointer: CGPoint) {
        guard imageView.image != nil else { return }
        setFrameOrigin(CGPoint(x: pointer.x - grabOffset.x, y: pointer.y - grabOffset.y))
        if !isVisible { orderFront(nil) }
    }

    func end() {
        orderOut(nil)
        imageView.image = nil
    }
}
