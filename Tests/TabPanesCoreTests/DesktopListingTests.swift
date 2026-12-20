import Testing
@testable import TabPanesCore

@Suite("DesktopListing")
struct DesktopListingTests {
    @Test("every desktop with a shortcut is listed and there is no summary")
    func allReachable() {
        let listing = DesktopListing(count: 4, current: 2) { _ in true }
        #expect(listing.listed == [1, 2, 3, 4])
        #expect(listing.unreachable.isEmpty)
        #expect(listing.unreachableTitle == nil)
    }

    @Test("a contiguous tail without shortcuts collapses to a range")
    func contiguousTail() {
        let listing = DesktopListing(count: 8, current: 1) { $0 <= 5 }
        #expect(listing.listed == [1, 2, 3, 4, 5])
        #expect(listing.unreachableTitle == "Desktops 6–8")
    }

    @Test("a hole is named, not mistaken for a range")
    func hole() {
        let listing = DesktopListing(count: 5, current: 1) { $0 != 3 }
        #expect(listing.unreachableTitle == "Desktop 3")
        let two = DesktopListing(count: 7, current: 1) { $0 != 3 && $0 != 7 }
        #expect(two.unreachableTitle == "Desktops 3, 7")
    }

    @Test("the current desktop is listed even without a shortcut")
    func currentAlwaysListed() {
        let listing = DesktopListing(count: 3, current: 3) { _ in false }
        #expect(listing.listed == [3])
        #expect(listing.unreachable == [1, 2])
    }

    @Test("no desktops, no rows")
    func empty() {
        let listing = DesktopListing(count: 0, current: nil) { _ in true }
        #expect(listing.listed.isEmpty && listing.unreachable.isEmpty)
    }

    @Test("digits stop at 9")
    func digits() {
        #expect(PaletteNumbering.digit(1) == 1)
        #expect(PaletteNumbering.digit(9) == 9)
        #expect(PaletteNumbering.digit(10) == nil)
        #expect(PaletteNumbering.digit(0) == nil)
    }
}
