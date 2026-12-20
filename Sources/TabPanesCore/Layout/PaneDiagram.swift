import Foundation

/// Draws a pane tree as box art, for the Window Inspector and for logs.
///
/// The one-line `treeSummary` says what the *shape* is; this says what it **looks
/// like**, which is the question actually being asked when a split has gone wrong.
/// Reading `[1:37% | [2:46% | [3:50% / 4:50%]:53%]:62%]` and picturing it is work;
/// seeing four boxes is not.
///
/// Pure and AppKit-free, so it is unit-tested rather than eyeballed — which matters,
/// because a diagnostic that lies is worse than no diagnostic. The caller supplies
/// the label lines per pane; everything here is geometry and glyphs.
public enum PaneDiagram {
    /// Character cells a leaf needs across, before its label is truncated to fit.
    ///
    /// A floor for a canvas too narrow to hold the tree, not the usual size — the
    /// caller's `width` is what leaves are normally cut from.
    static let minimumLeafColumns = 11

    /// Blank rows below a leaf's labels, inside its box.
    ///
    /// Without it a box is exactly as tall as its text and reads as a boxed line of
    /// text rather than as a pane. One row is enough to give the diagram the
    /// proportions of the thing it is describing.
    static let leafPaddingRows = 1

    /// - Parameters:
    ///   - labels: lines to draw inside each pane, top-down. Truncated to fit; a
    ///     pane with no entry is drawn empty. Every leaf gets the same content
    ///     height, so boxes line up.
    ///   - width: total character width, borders included.
    public static func render(
        _ tree: PaneNode,
        labels: [PaneID: [String]] = [:],
        width: Int = 76
    ) -> [String] {
        // Cap the content height so one over-labelled pane cannot stretch the whole
        // diagram, and floor it at 1 so a leaf is never a bare pair of borders.
        let contentRows = min(4, max(1, tree.leafIDs.map { labels[$0]?.count ?? 0 }.max() ?? 1))
        // Two borders plus the breathing room below the labels.
        let leafRows = contentRows + 2 + leafPaddingRows

        let columns = max(minimumColumns(tree), width)
        let rows = minimumRows(tree, leafRows: leafRows)
        var canvas = Canvas(columns: columns, rows: rows)
        tile(
            tree,
            box: Box(x: 0, y: 0, width: columns, height: rows),
            labels: labels,
            contentRows: contentRows,
            leafRows: leafRows,
            canvas: &canvas
        )
        return canvas.lines
    }

    // MARK: - Sizing

    /// Adjacent boxes **share** their border cell, so `n` children of width `w`
    /// occupy `n * w - (n - 1)`. Every sum here accounts for that.
    static func minimumColumns(_ node: PaneNode) -> Int {
        switch node {
        case .leaf:
            return minimumLeafColumns
        case .split(.vertical, _, let children):
            return children.map(minimumColumns).max() ?? minimumLeafColumns
        case .split(.horizontal, _, let children):
            return children.map(minimumColumns).reduce(0, +) - (children.count - 1)
        }
    }

    static func minimumRows(_ node: PaneNode, leafRows: Int) -> Int {
        switch node {
        case .leaf:
            return leafRows
        case .split(.horizontal, _, let children):
            return children.map { minimumRows($0, leafRows: leafRows) }.max() ?? leafRows
        case .split(.vertical, _, let children):
            return children.map { minimumRows($0, leafRows: leafRows) }.reduce(0, +) - (children.count - 1)
        }
    }

    /// Sizes summing to exactly `total`, proportional to `fractions`, none below its
    /// floor. Trims from whoever has the most slack and tops up whoever has the
    /// largest share, so the result is deterministic and never ragged.
    static func distribute(_ fractions: [Double], total: Int, minimums: [Int]) -> [Int] {
        let count = fractions.count
        guard count > 0 else { return [] }
        var sizes = (0..<count).map { index in
            max(minimums[index], Int((Double(total) * fractions[index]).rounded()))
        }
        while sizes.reduce(0, +) > total {
            guard let victim = (0..<count).max(by: { sizes[$0] - minimums[$0] < sizes[$1] - minimums[$1] }),
                  sizes[victim] > minimums[victim] else { break }
            sizes[victim] -= 1
        }
        while sizes.reduce(0, +) < total {
            guard let lucky = (0..<count).max(by: { fractions[$0] < fractions[$1] }) else { break }
            sizes[lucky] += 1
        }
        return sizes
    }

    // MARK: - Tiling

    private struct Box {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    /// The same recursion as `LayoutEngine.tile`, in integer character cells.
    private static func tile(
        _ node: PaneNode,
        box: Box,
        labels: [PaneID: [String]],
        contentRows: Int,
        leafRows: Int,
        canvas: inout Canvas
    ) {
        switch node {
        case .leaf(let id):
            canvas.box(x: box.x, y: box.y, width: box.width, height: box.height)
            let limit = max(0, box.width - 4)
            for offset in 0..<contentRows {
                guard let line = (labels[id] ?? []).dropFirst(offset).first else { break }
                canvas.text(line, x: box.x + 2, y: box.y + 1 + offset, limit: limit)
            }

        case .split(let axis, let fractions, let children):
            let horizontal = axis == .horizontal
            let extent = horizontal ? box.width : box.height
            let floors = children.map {
                horizontal ? minimumColumns($0) : minimumRows($0, leafRows: leafRows)
            }
            // `+ (n − 1)`: each join shares a border cell, so the children's own
            // extents overlap by one apiece.
            let sizes = distribute(
                LayoutEngine.normalizedFractions(fractions, count: children.count),
                total: extent + children.count - 1,
                minimums: floors
            )
            var offset = horizontal ? box.x : box.y
            for (index, child) in children.enumerated() {
                let size = sizes[index]
                tile(
                    child,
                    box: horizontal
                        ? Box(x: offset, y: box.y, width: size, height: box.height)
                        : Box(x: box.x, y: offset, width: box.width, height: size),
                    labels: labels,
                    contentRows: contentRows,
                    leafRows: leafRows,
                    canvas: &canvas
                )
                // Start the next child *on* this one's trailing border.
                offset += size - 1
            }
        }
    }

    // MARK: - Canvas

    /// One border cell as the set of directions it connects.
    ///
    /// Two boxes sharing an edge each draw into the same cell, and the second must
    /// not simply overwrite the first — a shared vertical border meeting the top edge
    /// is a `┬`, not a corner. Accumulating directions and picking the glyph at the
    /// end gets every junction right for arbitrary nesting, with no special cases.
    private struct Edges: OptionSet {
        let rawValue: Int
        static let up = Edges(rawValue: 1)
        static let down = Edges(rawValue: 2)
        static let left = Edges(rawValue: 4)
        static let right = Edges(rawValue: 8)
    }

    private struct Canvas {
        let columns: Int
        let rows: Int
        private var edges: [[Edges]]
        /// Label text, drawn over the borders it never reaches.
        private var glyphs: [[Character?]]

        init(columns: Int, rows: Int) {
            self.columns = max(1, columns)
            self.rows = max(1, rows)
            edges = Array(repeating: Array(repeating: [], count: self.columns), count: self.rows)
            glyphs = Array(repeating: Array(repeating: nil, count: self.columns), count: self.rows)
        }

        mutating func connect(_ directions: Edges, x: Int, y: Int) {
            guard x >= 0, x < columns, y >= 0, y < rows else { return }
            edges[y][x].formUnion(directions)
        }

        mutating func text(_ string: String, x: Int, y: Int, limit: Int) {
            guard limit > 0, y >= 0, y < rows else { return }
            for (offset, character) in Self.truncated(string, to: limit).enumerated() {
                let column = x + offset
                guard column >= 0, column < columns else { return }
                glyphs[y][column] = character
            }
        }

        mutating func box(x: Int, y: Int, width: Int, height: Int) {
            guard width >= 2, height >= 2 else { return }
            let right = x + width - 1
            let bottom = y + height - 1
            connect([.right, .down], x: x, y: y)
            connect([.left, .down], x: right, y: y)
            connect([.right, .up], x: x, y: bottom)
            connect([.left, .up], x: right, y: bottom)
            for column in (x + 1)..<right {
                connect([.left, .right], x: column, y: y)
                connect([.left, .right], x: column, y: bottom)
            }
            for row in (y + 1)..<bottom {
                connect([.up, .down], x: x, y: row)
                connect([.up, .down], x: right, y: row)
            }
        }

        /// Trailing spaces are trimmed: the right border is always the last
        /// meaningful character, and a text view should not be padded to a grid.
        var lines: [String] {
            (0..<rows).map { row in
                let line = (0..<columns).map { column -> Character in
                    if let glyph = glyphs[row][column] { return glyph }
                    return Self.glyph(for: edges[row][column])
                }
                return String(line).replacingOccurrences(
                    of: "[ ]+$", with: "", options: .regularExpression
                )
            }
        }

        private static func glyph(for edges: Edges) -> Character {
            switch edges {
            case []: return " "
            case [.up, .down]: return "│"
            case [.left, .right]: return "─"
            case [.right, .down]: return "┌"
            case [.left, .down]: return "┐"
            case [.right, .up]: return "└"
            case [.left, .up]: return "┘"
            case [.up, .down, .right]: return "├"
            case [.up, .down, .left]: return "┤"
            case [.left, .right, .down]: return "┬"
            case [.left, .right, .up]: return "┴"
            case [.up, .down, .left, .right]: return "┼"
            // A stub — one direction only, from a box clipped at the edge of the
            // canvas. Drawn as the rule it is part of rather than as nothing.
            case [.up], [.down]: return "│"
            default: return "─"
            }
        }

        private static func truncated(_ string: String, to limit: Int) -> String {
            guard string.count > limit else { return string }
            guard limit > 1 else { return String(string.prefix(limit)) }
            return String(string.prefix(limit - 1)) + "…"
        }
    }
}
