import Testing
@testable import TabPanesCore

private let a = PaneID("a")
private let b = PaneID("b")
private let c = PaneID("c")
private let d = PaneID("d")

private func row(_ children: PaneNode..., fractions: [Double] = []) -> PaneNode {
    .split(
        axis: .horizontal,
        fractions: LayoutEngine.normalizedFractions(fractions, count: children.count),
        children: children
    )
}

private func stack(_ children: PaneNode..., fractions: [Double] = []) -> PaneNode {
    .split(
        axis: .vertical,
        fractions: LayoutEngine.normalizedFractions(fractions, count: children.count),
        children: children
    )
}

/// A diagnostic that lies is worse than no diagnostic, which is why this is pure and
/// tested rather than eyeballed once.
@Suite("PaneDiagram")
struct PaneDiagramTests {
    /// Column of the first `│`-or-junction after `from`, i.e. where a shared vertical
    /// border landed.
    private func borderColumns(_ line: String) -> [Int] {
        line.enumerated().compactMap { "│├┤┼┬┴┌┐└┘".contains($1) ? $0 : nil }
    }

    @Test("one pane is one box, exactly the requested width")
    func singlePane() {
        let art = PaneDiagram.render(.leaf(a), labels: [a: ["P1", "2 tabs"]], width: 30)
        // Two borders, two label rows, and the breathing room below them.
        #expect(art.count == 2 + 2 + PaneDiagram.leafPaddingRows)
        #expect(art[0] == "┌" + String(repeating: "─", count: 28) + "┐")
        #expect(art[0].count == 30)
        #expect(art[1].hasPrefix("│ P1"))
        #expect(art[1].hasSuffix("│"))
        #expect(art[2].contains("2 tabs"))
        #expect(art.last == "└" + String(repeating: "─", count: 28) + "┘")
    }

    @Test("side-by-side panes share one border, and it reads as a junction")
    func columnsShareABorder() {
        let art = PaneDiagram.render(row(.leaf(a), .leaf(b)), labels: [a: ["P1"], b: ["P2"]], width: 41)
        // Every line is inside the requested width — a box that overran would show up
        // here first.
        #expect(art.allSatisfy { $0.count <= 41 })
        // The shared column is a ┬ at the top, a │ in the middle and a ┴ at the
        // bottom: the two boxes merged rather than one overwriting the other.
        let top = Array(art[0])
        let middle = Array(art[1])
        let bottom = Array(art[art.count - 1])
        let joint = try! #require(top.firstIndex(of: "┬"))
        #expect(middle[joint] == "│")
        #expect(bottom[joint] == "┴")
        // …and it is the only interior junction, since there are only two panes.
        #expect(top.filter { $0 == "┬" }.count == 1)
        #expect(art[1].contains("P1"))
        #expect(art[1].contains("P2"))
    }

    @Test("stacked panes share their border as a ├ / ┤ pair")
    func rowsShareABorder() {
        let art = PaneDiagram.render(stack(.leaf(a), .leaf(b)), labels: [a: ["P1"], b: ["P2"]], width: 24)
        let joined = art.first { $0.hasPrefix("├") }
        let divider = try! #require(joined)
        #expect(divider.hasSuffix("┤"))
        #expect(divider.dropFirst().dropLast().allSatisfy { $0 == "─" })
        // Two boxes sharing one border row: each is a label row, two borders and the
        // padding, and the join costs one row of the total.
        #expect(art.count == 2 * (1 + 2 + PaneDiagram.leafPaddingRows) - 1)
    }

    @Test("a nested split is drawn inside its parent's box only")
    func nesting() {
        // a | (b over c) — the recursive case, and the one that would betray a
        // renderer that tiled against the whole canvas.
        let art = PaneDiagram.render(
            row(.leaf(a), stack(.leaf(b), .leaf(c))),
            labels: [a: ["P1"], b: ["P2"], c: ["P3"]],
            width: 50
        )
        let joint = try! #require(Array(art[0]).firstIndex(of: "┬"))
        // The row divider inside the right column starts *at* the shared border and
        // runs to the right edge — it must not cross into the left column.
        let rowDivider = try! #require(art.first { $0.contains("├") })
        let start = try! #require(Array(rowDivider).firstIndex(of: "├"))
        #expect(start == joint)
        #expect(rowDivider.hasSuffix("┤"))
        // The left column is one tall box: its own border is still │ on that line.
        #expect(Array(rowDivider)[0] == "│")

        // P2 sits above P3, and both sit right of the joint.
        let p2 = try! #require(art.firstIndex { $0.contains("P2") })
        let p3 = try! #require(art.firstIndex { $0.contains("P3") })
        #expect(p2 < p3)
        for label in ["P2", "P3"] {
            let line = art.first { $0.contains(label) }!
            #expect(line.range(of: label)!.lowerBound.utf16Offset(in: line) > joint)
        }
        // …and P1 sits left of it.
        let p1Line = art.first { $0.contains("P1") }!
        #expect(p1Line.range(of: "P1")!.lowerBound.utf16Offset(in: p1Line) < joint)
    }

    @Test("fractions are visible in the drawing, not just in the tree summary")
    func fractionsAreProportional() {
        let art = PaneDiagram.render(row(.leaf(a), .leaf(b), fractions: [0.75, 0.25]), width: 61)
        let joint = try! #require(Array(art[0]).firstIndex(of: "┬"))
        // 75% of 61 columns, give or take the shared border and rounding.
        #expect(abs(joint - 45) <= 2)
    }

    @Test("a label too wide for its pane is truncated, never spilled")
    func labelsTruncate() {
        let art = PaneDiagram.render(
            row(.leaf(a), .leaf(b), .leaf(c), .leaf(d)),
            labels: [a: ["▶ An Extremely Long Application Name"]],
            width: 44
        )
        #expect(art.allSatisfy { $0.count <= 44 })
        let labelled = art.first { $0.contains("▶") }!
        #expect(labelled.contains("…"))
        // Still a well-formed row of four boxes: three interior junctions, and the
        // truncated text did not eat one.
        #expect(Array(art[0]).filter { $0 == "┬" }.count == 3)
        #expect(Array(labelled).filter { $0 == "│" }.count == 5)
    }

    @Test("a width below what the tree needs grows rather than producing rubble")
    func tooNarrow() {
        // Four panes cannot fit in 10 columns; the diagram widens to its own floor
        // instead of drawing overlapping or zero-width boxes.
        let tree = row(.leaf(a), .leaf(b), .leaf(c), .leaf(d))
        let art = PaneDiagram.render(tree, width: 10)
        let expected = PaneDiagram.minimumColumns(tree)
        #expect(art[0].count == expected)
        #expect(Array(art[0]).filter { $0 == "┬" }.count == 3)
        // Every row is a complete, closed box row.
        #expect(art.allSatisfy { $0.first == "┌" || $0.first == "│" || $0.first == "└" })
    }

    @Test("every pane appears exactly once, however deep the tree")
    func everyPaneDrawn() {
        // Four levels: a | ((b | c) over d).
        let tree = row(.leaf(a), stack(row(.leaf(b), .leaf(c)), .leaf(d)))
        let art = PaneDiagram.render(
            tree,
            labels: [a: ["P1"], b: ["P2"], c: ["P3"], d: ["P4"]],
            width: 70
        )
        let text = art.joined(separator: "\n")
        for label in ["P1", "P2", "P3", "P4"] {
            #expect(text.components(separatedBy: label).count - 1 == 1)
        }
        #expect(art.allSatisfy { $0.count <= 70 })
    }

    @Test("distribution always sums exactly, and never starves a child")
    func distribution() {
        let sizes = PaneDiagram.distribute([0.9, 0.05, 0.05], total: 40, minimums: [11, 11, 11])
        #expect(sizes.reduce(0, +) == 40)
        #expect(sizes.allSatisfy { $0 >= 11 })
        // Nothing to give: the floors already exceed the total, so it refuses to go
        // below them rather than producing negative widths.
        let cramped = PaneDiagram.distribute([0.5, 0.5], total: 4, minimums: [11, 11])
        #expect(cramped == [11, 11])
    }
}
