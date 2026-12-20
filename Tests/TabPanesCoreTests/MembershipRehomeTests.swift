import CoreGraphics
import Testing
@testable import TabPanesCore

/// Two displays, keyed the way `SpaceRegistry` keys them — a CG display UUID and
/// a space UUID.
private let laptop = SpaceKey(
    displayUUID: "37D8832A-2D66-02CA-B9F7-8F30A301B230",
    spaceUUID: "6C2B0F3A-0001-4A21-9E77-3A5D2C9F1B01"
)
private let external = SpaceKey(
    displayUUID: "0B7C1F42-9A31-4D5E-8C10-2E4F6A8B0C11",
    spaceUUID: "6C2B0F3A-0002-4A21-9E77-3A5D2C9F1B02"
)

/// Window ids and frames in the shape `StackSpike list` prints them: IntelliJ,
/// Firefox and Terminal on the laptop, three more on the external display.
private let intelliJ: WindowID = 4821
private let firefox: WindowID = 4907
private let terminal: WindowID = 5033
private let slack: WindowID = 6001
private let zed: WindowID = 6002
private let notes: WindowID = 6003

/// A 1920×1080 laptop display, AX coordinates, 25 pt of menu bar.
private let laptopFrame = CGRect(x: 0, y: 25, width: 1920, height: 1055)
private let metrics = LayoutMetrics(tabBarHeight: 28, columnGap: 8, outerPadding: 8)

/// Pane ids fixed by position, so a landing can be written down by hand and a tree
/// rebuilt with the same shape addresses the same panes.
private func columnIDs(_ count: Int, _ prefix: String) -> [PaneID] {
    (0..<count).map { PaneID("\(prefix)-\($0)") }
}

private func columnTree(_ count: Int, _ prefix: String) -> PaneNode {
    .columns(count, ids: columnIDs(count, prefix))
}

private func laptopStacks(
    _ count: Int,
    stacks: [[WindowID]] = [],
    active: [WindowID?] = []
) -> ColumnStacks {
    let ids = columnIDs(count, "laptop")
    var panes: [PaneID: [WindowID]] = [:]
    var actives: [PaneID: WindowID] = [:]
    for (index, id) in ids.enumerated() {
        panes[id] = index < stacks.count ? stacks[index] : []
        if index < active.count, let window = active[index] { actives[id] = window }
    }
    return ColumnStacks(tree: columnTree(count, "laptop"), panes: panes, active: actives)
}

private func externalStacks(
    _ count: Int,
    stacks: [[WindowID]] = [],
    active: [WindowID?] = []
) -> ColumnStacks {
    let ids = columnIDs(count, "external")
    var panes: [PaneID: [WindowID]] = [:]
    var actives: [PaneID: WindowID] = [:]
    for (index, id) in ids.enumerated() {
        panes[id] = index < stacks.count ? stacks[index] : []
        if index < active.count, let window = active[index] { actives[id] = window }
    }
    return ColumnStacks(tree: columnTree(count, "external"), panes: panes, active: actives)
}

private func laptopLayout(columnCount: Int) -> LayoutResult {
    LayoutEngine.compute(LayoutInput(
        visibleFrame: laptopFrame,
        tree: columnTree(columnCount, "laptop"),
        metrics: metrics
    ))
}

/// A window-sized frame centred on `x`, at a plausible y inside the panes.
private func frame(atX x: CGFloat, width: CGFloat = 600, y: CGFloat = 100, height: CGFloat = 800) -> CGRect {
    CGRect(x: x - width / 2, y: y, width: width, height: height)
}

@Suite("MembershipRehome")
struct MembershipRehomeTests {
    @Test("everything landing where it was changes nothing at all")
    func noChange() {
        let panes = columnIDs(2, "laptop")
        let previous = [
            laptop: laptopStacks(2, stacks: [[intelliJ, firefox], [terminal]], active: [firefox, terminal]),
        ]
        let result = MembershipRehome.apply(
            landings: [
                .init(windowID: intelliJ, key: laptop, pane: panes[0]),
                .init(windowID: firefox, key: laptop, pane: panes[0]),
                .init(windowID: terminal, key: laptop, pane: panes[1]),
            ],
            to: previous,
            trees: [laptop: columnTree(2, "laptop")]
        )
        // The overwhelmingly common case — every display came back — must not
        // disturb tab order or which tab is raised.
        #expect(result.stacks == previous)
        #expect(result.moved.isEmpty)
        #expect(result.stacks[laptop]?.activeWindow(inColumn: 0) == firefox)
    }

    @Test("windows from a display that went away join the pane nearest where they landed")
    func vanishedDisplay() {
        let panes = columnIDs(3, "laptop")
        let previous = [
            laptop: laptopStacks(3, stacks: [[intelliJ], [], []], active: [intelliJ, nil, nil]),
            external: externalStacks(1, stacks: [[slack, zed, notes]], active: [zed]),
        ]
        // macOS has put all three on the laptop, spread across its width.
        let layout = laptopLayout(columnCount: 3)
        let landed: [(WindowID, CGFloat)] = [
            (slack, layout.panes[0].rect.midX),
            (zed, layout.panes[1].rect.midX),
            (notes, layout.panes[2].rect.midX),
        ]
        var landings: [MembershipRehome.Landing] = [.init(windowID: intelliJ, key: laptop, pane: panes[0])]
        for (windowID, x) in landed {
            let pane = LayoutEngine.nearestPaneID(to: frame(atX: x), in: layout)
            #expect(pane != nil)
            landings.append(.init(windowID: windowID, key: laptop, pane: pane ?? panes[0]))
        }

        let result = MembershipRehome.apply(
            landings: landings,
            to: previous,
            trees: [laptop: columnTree(3, "laptop")]
        )
        #expect(result.stacks[laptop]?.windows(inColumn: 0) == [intelliJ, slack])
        #expect(result.stacks[laptop]?.windows(inColumn: 1) == [zed])
        #expect(result.stacks[laptop]?.windows(inColumn: 2) == [notes])
        // A window lives in one pane of one space: they must be gone from the
        // display they came from, not members of both.
        #expect(result.stacks[external]?.allWindows.isEmpty == true)
        #expect(result.moved == [slack, zed, notes])
        // Untouched panes keep their raised window; a pane that had nobody
        // raises its arrival.
        #expect(result.stacks[laptop]?.activeWindow(inColumn: 0) == intelliJ)
        #expect(result.stacks[laptop]?.activeWindow(inColumn: 1) == zed)
    }

    @Test("a group arriving in one pane keeps its relative tab order")
    func relativeOrderPreserved() {
        let panes = columnIDs(2, "laptop")
        let previous = [
            laptop: laptopStacks(2, stacks: [[intelliJ], []], active: [intelliJ, nil]),
            external: externalStacks(1, stacks: [[slack, zed, notes]], active: [slack]),
        ]
        // Deliberately scrambled: the order that matters is the one they had on the
        // display they came from, not the order the caller happened to enumerate
        // the live windows in.
        let result = MembershipRehome.apply(
            landings: [
                .init(windowID: notes, key: laptop, pane: panes[0]),
                .init(windowID: slack, key: laptop, pane: panes[0]),
                .init(windowID: zed, key: laptop, pane: panes[0]),
            ],
            to: previous,
            trees: [laptop: columnTree(2, "laptop")]
        )
        #expect(result.stacks[laptop]?.windows(inColumn: 0) == [intelliJ, slack, zed, notes])
    }

    @Test("a landing whose pane no longer exists falls back to the last one that does")
    func staleLandingPane() {
        // Pane ids are stable, so this is the defensive path — the caller resolves a
        // landing from the space's *current* geometry. It stands in for what "clamp
        // to the last column" used to do for an out-of-range index.
        let previous = [
            laptop: laptopStacks(1, stacks: [[intelliJ]], active: [intelliJ]),
            external: externalStacks(3, stacks: [[], [], [slack]], active: [nil, nil, slack]),
        ]
        let result = MembershipRehome.apply(
            landings: [
                .init(windowID: intelliJ, key: laptop, pane: columnIDs(1, "laptop")[0]),
                // A pane of the *other* space, which the laptop's tree has never had.
                .init(windowID: slack, key: laptop, pane: columnIDs(3, "external")[2]),
            ],
            to: previous,
            trees: [laptop: columnTree(1, "laptop")]
        )
        #expect(result.stacks[laptop]?.windows(inColumn: 0) == [intelliJ, slack])
        #expect(result.stacks[external]?.allWindows.isEmpty == true)
        #expect(result.moved == [slack])
    }

    @Test("a pane whose active window left raises its first remaining tab")
    func activeWindowRepaired() {
        let panes = columnIDs(2, "laptop")
        let previous = [
            laptop: laptopStacks(2, stacks: [[intelliJ, firefox], [terminal]], active: [firefox, terminal]),
            external: externalStacks(1, stacks: [[]], active: [nil]),
        ]
        let result = MembershipRehome.apply(
            landings: [
                .init(windowID: intelliJ, key: laptop, pane: panes[0]),
                // The raised tab is the one macOS moved to the other display.
                .init(windowID: firefox, key: external, pane: columnIDs(1, "external")[0]),
                .init(windowID: terminal, key: laptop, pane: panes[1]),
            ],
            to: previous,
            trees: [laptop: columnTree(2, "laptop"), external: columnTree(1, "external")]
        )
        #expect(result.stacks[laptop]?.windows(inColumn: 0) == [intelliJ])
        #expect(result.stacks[laptop]?.activeWindow(inColumn: 0) == intelliJ)
        // A pane nothing happened to is untouched, raised tab included.
        #expect(result.stacks[laptop]?.activeWindow(inColumn: 1) == terminal)
        #expect(result.stacks[external]?.windows(inColumn: 0) == [firefox])
        #expect(result.moved == [firefox])
    }

    @Test("moving between panes of one space is not a move between spaces")
    func paneChangeWithinASpace() {
        let panes = columnIDs(2, "laptop")
        let previous = [
            laptop: laptopStacks(2, stacks: [[intelliJ, firefox], []], active: [intelliJ, nil]),
        ]
        let result = MembershipRehome.apply(
            landings: [
                .init(windowID: intelliJ, key: laptop, pane: panes[0]),
                .init(windowID: firefox, key: laptop, pane: panes[1]),
            ],
            to: previous,
            trees: [laptop: columnTree(2, "laptop")]
        )
        #expect(result.stacks[laptop]?.stacks == [[intelliJ], [firefox]])
        // No claim is needed: the space did not change, so eligibility by geometry
        // already agrees.
        #expect(result.moved.isEmpty)
    }

    @Test("windows on other desktops are left alone rather than treated as gone")
    func absentWindowsSurvive() {
        // The window inventory is per-space, so a window on another desktop simply
        // has no landing. Dropping it would look like the user's other desktops had
        // been emptied.
        let otherDesktop = SpaceKey(displayUUID: laptop.displayUUID, spaceUUID: "6C2B0F3A-0003-4A21-9E77-3A5D2C9F1B03")
        let otherIDs = columnIDs(2, "other")
        let previous = [
            laptop: laptopStacks(2, stacks: [[intelliJ], []], active: [intelliJ, nil]),
            otherDesktop: ColumnStacks(
                tree: columnTree(2, "other"),
                panes: [otherIDs[0]: [slack, zed], otherIDs[1]: [notes]],
                active: [otherIDs[0]: zed, otherIDs[1]: notes]
            ),
        ]
        let result = MembershipRehome.apply(
            landings: [.init(windowID: intelliJ, key: laptop, pane: columnIDs(2, "laptop")[1])],
            to: previous,
            trees: [laptop: columnTree(2, "laptop")]
        )
        #expect(result.stacks[otherDesktop] == previous[otherDesktop])
        #expect(result.stacks[laptop]?.stacks == [[], [intelliJ]])
    }

    @Test("re-homing into a nested tree lands windows in rows, not just columns")
    func nestedRehome() {
        // The wake path has to work on a split tree too: `a | (b over c)`.
        let a = PaneID("a"), b = PaneID("b"), c = PaneID("c")
        let tree = PaneNode.split(axis: .horizontal, fractions: [0.5, 0.5], children: [
            .leaf(a),
            .split(axis: .vertical, fractions: [0.5, 0.5], children: [.leaf(b), .leaf(c)]),
        ])
        let previous = [
            laptop: ColumnStacks(tree: tree, panes: [a: [intelliJ], b: [], c: []], active: [a: intelliJ]),
            external: externalStacks(1, stacks: [[slack, zed]], active: [slack]),
        ]
        let layout = LayoutEngine.compute(LayoutInput(visibleFrame: laptopFrame, tree: tree, metrics: metrics))
        let lower = layout.pane(c)!.rect
        let landedInLowerRow = LayoutEngine.nearestPaneID(to: lower.insetBy(dx: 40, dy: 40), in: layout)
        #expect(landedInLowerRow == c)

        let result = MembershipRehome.apply(
            landings: [
                .init(windowID: intelliJ, key: laptop, pane: a),
                .init(windowID: slack, key: laptop, pane: c),
                .init(windowID: zed, key: laptop, pane: c),
            ],
            to: previous,
            trees: [laptop: tree]
        )
        #expect(result.stacks[laptop]?.windows(inPane: a) == [intelliJ])
        #expect(result.stacks[laptop]?.windows(inPane: b) == [])
        // Relative order from the display they came from is kept, as on one axis.
        #expect(result.stacks[laptop]?.windows(inPane: c) == [slack, zed])
        #expect(result.stacks[laptop]?.activeWindow(inPane: c) == slack)
        #expect(result.moved == [slack, zed])
    }
}
