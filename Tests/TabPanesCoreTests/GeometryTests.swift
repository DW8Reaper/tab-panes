import CoreGraphics
import Testing
@testable import TabPanesCore

@Suite("CGRect geometry")
struct GeometryTests {
    let rect = CGRect(x: 10, y: 20, width: 300, height: 200)

    @Test("approximate equality is inclusive at the tolerance and fails just past it")
    func toleranceBoundary() {
        #expect(rect.isApproximatelyEqual(to: rect.offsetBy(dx: 2, dy: -2), tolerance: 2))
        #expect(!rect.isApproximatelyEqual(to: rect.offsetBy(dx: 2.5, dy: 0), tolerance: 2))
        #expect(!rect.isApproximatelyEqual(to: rect.insetBy(dx: 0, dy: -1.5), tolerance: 2))
    }

    @Test("a null rect equals nothing, itself included")
    func nullNeverEqual() {
        #expect(!CGRect.null.isApproximatelyEqual(to: .null, tolerance: 100))
        #expect(!rect.isApproximatelyEqual(to: .null, tolerance: 100))
    }

    @Test("size comparison ignores the origin")
    func sizeOnly() {
        #expect(rect.hasApproximatelySameSize(as: rect.offsetBy(dx: 500, dy: 500), tolerance: 0))
        #expect(!rect.hasApproximatelySameSize(as: rect.insetBy(dx: 1, dy: 0), tolerance: 1))
    }

    @Test("area is zero for null, infinite and non-overlapping intersections")
    func area() {
        #expect(rect.area == 60_000)
        #expect(CGRect.null.area == 0)
        #expect(CGRect.infinite.area == 0)
        #expect(rect.intersection(rect.offsetBy(dx: 1000, dy: 0)).area == 0)
    }

    @Test("union of rects, and nil for none")
    func union() {
        let other = CGRect(x: 400, y: 0, width: 10, height: 10)
        #expect([rect, other].unionRect() == CGRect(x: 10, y: 0, width: 400, height: 220))
        #expect([CGRect]().unionRect() == nil)
        #expect(rect.center == CGPoint(x: 160, y: 120))
    }
}
