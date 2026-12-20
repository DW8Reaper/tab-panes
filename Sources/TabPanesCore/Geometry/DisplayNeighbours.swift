import CoreGraphics

/// Which display lies "next" to the left or right of another, by the arrangement in
/// System Settings › Displays — which is exactly what the displays' global frames
/// record. Used when the directional shortcuts run out of tabs on one display and
/// carry on to the next.
///
/// **Anything further over counts, nearest first.** A display qualifies when its
/// centre lies further in the direction of travel than the source's centre, whether
/// it is level with the source, offset, or diagonal; among those, the one whose
/// centre is closest wins. Requiring a shared vertical edge would leave a laptop
/// tucked below-right of an external display unreachable from the keyboard, and the
/// user has no other key for "that one".
///
/// Frames may be in either coordinate system — only x ordering and distances are
/// read, and those are the same in AX and AppKit.
public enum DisplayNeighbours {
    /// The nearest display further right (`forward`) or left of `source`, or nil when
    /// there is none. `source` itself is skipped by identity, so passing every display
    /// including it is fine. Ties keep the earlier candidate, so the answer does not
    /// depend on anything but the order given.
    public static func adjacent<ID: Equatable>(
        to source: ID,
        among displays: [(id: ID, frame: CGRect)],
        forward: Bool
    ) -> ID? {
        guard let origin = displays.first(where: { $0.id == source })?.frame.center else { return nil }
        let further = displays.filter { candidate in
            candidate.id != source
                && (forward ? candidate.frame.midX > origin.x : candidate.frame.midX < origin.x)
        }
        func distance(_ frame: CGRect) -> CGFloat {
            hypot(frame.midX - origin.x, frame.midY - origin.y)
        }
        return further.min { distance($0.frame) < distance($1.frame) }?.id
    }
}
