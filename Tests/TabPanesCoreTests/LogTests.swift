import Foundation
import Testing
@testable import TabPanesCore

@Suite("RecentLog")
struct LogTests {
    /// The diagnostics panel is monospaced, so the message column has to start at the
    /// same character on every line — with a bare `[\(category)]` it moved between
    /// `[app]` and `[platform]` and a wall of log lines could not be read down.
    @Test("every category tag occupies the same column, so messages line up")
    func categoryColumnIsFixed() throws {
        let log = RecentLog()
        log.append("app", "first")
        log.append("platform", "second")
        log.append("ui", "third")

        let lines = log.formatted.split(separator: "\n").map(String.init)
        #expect(lines.count == 3)
        // The column each message *starts* at, found by the message itself rather than by
        // counting separators — a test that parsed the line the way the formatter builds
        // it would pass for a formatter that had stopped padding.
        let columns = try zip(lines, ["first", "second", "third"]).map { line, message in
            try #require(line.range(of: message)).lowerBound.utf16Offset(in: line)
        }
        #expect(Set(columns).count == 1)
    }

    /// `padding(toLength:)` **truncates** as well as pads, so a category longer than the
    /// column would be silently cut — the number has to grow with the longest one. These
    /// are the categories `Log` declares; keep them in step.
    @Test("no category is wider than the column it is padded into")
    func everyCategoryFits() {
        for category in ["app", "platform", "windows", "spaces", "layout", "ui"] {
            #expect("[\(category)]".count <= RecentLog.categoryColumn)
        }
    }
}
