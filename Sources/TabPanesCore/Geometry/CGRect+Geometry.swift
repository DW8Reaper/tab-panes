import CoreGraphics

// Rect arithmetic shared by the layout engine, `Placement`, the display registry
// and the panels. Here rather than in the app so it is tested, and so an offscreen
// probe of a view gets it from the TabPanesCore objects instead of a hand-written stub.
public extension CGRect {
    /// Origin and size each within `tolerance`. A null rect equals nothing — not even
    /// another null rect — because "no frame yet" must never read as "already there".
    func isApproximatelyEqual(to other: CGRect, tolerance: CGFloat) -> Bool {
        guard !isNull, !other.isNull else { return false }
        return abs(minX - other.minX) <= tolerance
            && abs(minY - other.minY) <= tolerance
            && hasApproximatelySameSize(as: other, tolerance: tolerance)
    }

    /// The size half of `isApproximatelyEqual`, for a resize that is staged apart
    /// from its move.
    func hasApproximatelySameSize(as other: CGRect, tolerance: CGFloat) -> Bool {
        abs(width - other.width) <= tolerance && abs(height - other.height) <= tolerance
    }

    /// Zero for a null or infinite rect, so an empty intersection compares as "no overlap".
    var area: CGFloat { isNull || isInfinite ? 0 : width * height }

    var center: CGPoint { CGPoint(x: midX, y: midY) }

    /// Compact and integral, for log lines.
    var debugLabel: String {
        isNull ? "(null)" : "\(Int(minX)),\(Int(minY)) \(Int(width))×\(Int(height))"
    }
}

public extension Collection where Element == CGRect {
    /// Union of all rects, or nil when empty.
    func unionRect() -> CGRect? {
        guard let first else { return nil }
        return dropFirst().reduce(first) { $0.union($1) }
    }
}
