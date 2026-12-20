import AppKit
import TabPanesCore

/// Translucent pane targets shown while a window is being dragged.
///
/// Click-through by construction (`ignoresMouseEvents`): the drag belongs to the
/// window being moved, and this overlay must never intercept it.
final class DropZoneOverlay: OverlayPanel {
    let displayUUID: String
    private let zoneView = DropZoneView()

    init(displayUUID: String) {
        self.displayUUID = displayUUID
        super.init(level: PanelLevel.dropZone, hasShadow: false, clickThrough: true)
        alphaValue = 0
        contentView = zoneView
    }


    /// - Parameters:
    ///   - paneRects: pane rects in AX coordinates, in reading order.
    ///   - highlighted: position of the pane under the pointer, if any.
    ///   - tabCounts: how many tabs each pane already holds, for its label.
    ///   - tabBarHeight: kept off the top of every zone, so the overlay — which sits
    ///     above the tab bars at `PanelLevel.dropZone` — does not draw across the
    ///     header of the pane it is naming. Pushed in from `TabController`, like every
    ///     other value a panel needs: `ConfigStore` is the controller's to read.
    func show(paneRects: [CGRect], highlighted: Int?, tabCounts: [Int], tabBarHeight: CGFloat) {
        guard let union = paneRects.unionRect() else {
            hideOverlay()
            return
        }
        // Drag events arrive continuously; this view covers the whole usable area,
        // so redrawing it on every one would burn CPU for no visible change.
        let state = OverlayState(paneRects: paneRects, highlighted: highlighted, tabCounts: tabCounts)
        if state == lastState, isVisible { return }
        lastState = state
        let appKitFrame = DisplayGeometry.appKitRect(fromAX: union)
        setFrame(appKitFrame, display: false)
        zoneView.frame = CGRect(origin: .zero, size: appKitFrame.size)
        zoneView.zones = paneRects.enumerated().map { index, rect in
            var local = DisplayGeometry.local(rect, in: appKitFrame)
            // Trimmed by the header's height, so the zone isn't drawn under the tab bar
            // (which this panel sits above).
            local.size.height -= tabBarHeight
            return DropZoneView.Zone(
                rect: local,
                index: index,
                isHighlighted: index == highlighted,
                tabCount: index < tabCounts.count ? tabCounts[index] : 0
            )
        }
        zoneView.needsDisplay = true

        if isVisible {
            // Already up: just repaint. Re-running the fade would restart the
            // animation on every pointer move.
            alphaValue = 1
            return
        }
        orderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.08
            animator().alphaValue = 1
        }
    }

    func hideOverlay() {
        lastState = nil
        guard isVisible else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.1
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // AppKit calls this on the main thread; the handler type just does not say so.
            // Only if nothing re-showed it during the fade: `show` on a still-visible
            // overlay just resets the alpha, so an unconditional order-out here took
            // down an overlay that had been asked back. A tab dragged from a header
            // onto its pane body does exactly that, within the 0.1 s.
            MainActor.assumeIsolated {
                guard let self, self.lastState == nil else { return }
                self.orderOut(nil)
            }
        })
    }

    private struct OverlayState: Equatable {
        let paneRects: [CGRect]
        let highlighted: Int?
        let tabCounts: [Int]
    }

    private var lastState: OverlayState?
}

/// The drawing for a pane target, shared by two callers: `DropZoneOverlay` while a
/// window is being dragged, and `EmptyPanePanel` for as long as a pane stays empty.
/// Shared as-is rather than reimplemented, so the persistent placeholder and the drag
/// zone cannot drift apart — `isHighlighted: false` is the whole of what makes them
/// identical.
final class DropZoneView: NSView {
    struct Zone {
        let rect: CGRect
        let index: Int
        let isHighlighted: Bool
        let tabCount: Int
    }

    var zones: [Zone] = []

    override func draw(_ dirtyRect: NSRect) {
        for zone in zones {
            let path = NSBezierPath(roundedRect: zone.rect.insetBy(dx: 6, dy: 6), xRadius: 10, yRadius: 10)
            if zone.isHighlighted {
                NSColor.controlAccentColor.withAlphaComponent(0.30).setFill()
                NSColor.controlAccentColor.setStroke()
                path.lineWidth = 3
            } else {
                NSColor.controlAccentColor.withAlphaComponent(0.10).setFill()
                NSColor.controlAccentColor.setStroke()
                path.lineWidth = 1.5
            }
            path.fill()
            path.stroke()

            draw(label: PaneNaming.title(zone.index + 1), detail: PaneNaming.tabCount(zone.tabCount), in: zone.rect, highlighted: zone.isHighlighted)
        }
    }

    private func draw(label: String, detail: String, in rect: CGRect, highlighted: Bool) {
        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 22, weight: .medium),
            .foregroundColor: (highlighted ? NSColor.controlAccentColor : NSColor.secondaryLabelColor),
        ]
        let detailAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let titleSize = label.size(withAttributes: titleAttributes)
        let detailSize = detail.size(withAttributes: detailAttributes)
        // Nothing rather than an overflowing label, mirroring `drawEmptyState`'s guard
        // in the header. A 22 pt "Pane 3" is wider than a narrow pane — four columns
        // on one display is enough — and a placeholder that stays up is far more
        // likely to be looked at than a zone shown for the length of a drag.
        guard max(titleSize.width, detailSize.width) + 8 <= rect.width else { return }
        let totalHeight = titleSize.height + detailSize.height + 4
        let originY = rect.midY + totalHeight / 2 - titleSize.height
        label.draw(at: CGPoint(x: rect.midX - titleSize.width / 2, y: originY), withAttributes: titleAttributes)
        detail.draw(at: CGPoint(x: rect.midX - detailSize.width / 2, y: originY - detailSize.height - 4), withAttributes: detailAttributes)
    }
}
