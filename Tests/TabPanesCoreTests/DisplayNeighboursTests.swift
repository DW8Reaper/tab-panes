import CoreGraphics
import Testing
@testable import TabPanesCore

@Suite("Display neighbours")
struct DisplayNeighboursTests {
    // AX coordinates, origin at the primary display's top-left.
    let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let right = CGRect(x: 1920, y: -200, width: 2560, height: 1440)
    let left = CGRect(x: -1440, y: 180, width: 1440, height: 900)

    private func adjacent(_ source: String, _ displays: [(id: String, frame: CGRect)], forward: Bool) -> String? {
        DisplayNeighbours.adjacent(to: source, among: displays, forward: forward)
    }

    @Test("side by side: each direction finds the display on that side, and the ends find none")
    func row() {
        let displays = [("main", main), ("right", right), ("left", left)].map { (id: $0.0, frame: $0.1) }
        #expect(adjacent("main", displays, forward: true) == "right")
        #expect(adjacent("main", displays, forward: false) == "left")
        #expect(adjacent("right", displays, forward: false) == "main")
        #expect(adjacent("left", displays, forward: true) == "main")
        #expect(adjacent("right", displays, forward: true) == nil)
        #expect(adjacent("left", displays, forward: false) == nil)
    }

    @Test("a diagonal display counts, and the nearer of two candidates wins")
    func diagonalAndNearest() {
        // A laptop below and to the right of the main display, and a further one
        // level with main beyond it: the laptop is nearer, so it is next.
        let laptop = CGRect(x: 1200, y: 1080, width: 1512, height: 982)
        let far = CGRect(x: 4000, y: 0, width: 1920, height: 1080)
        let displays = [(id: "main", frame: main), (id: "far", frame: far), (id: "laptop", frame: laptop)]
        #expect(adjacent("main", displays, forward: true) == "laptop")
        #expect(adjacent("laptop", displays, forward: true) == "far")
    }

    @Test("a display straight above or below is on neither side")
    func stackedVertically() {
        let above = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        let displays = [(id: "main", frame: main), (id: "above", frame: above)]
        #expect(adjacent("main", displays, forward: true) == nil)
        #expect(adjacent("main", displays, forward: false) == nil)
    }

    @Test("an unknown source has no neighbours")
    func unknownSource() {
        #expect(adjacent("gone", [(id: "main", frame: main)], forward: true) == nil)
    }
}
