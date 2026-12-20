import Foundation

// One numbering for panes, everywhere: `P3` in the diagram, `pane 3` in the dump,
// `Pane 3` in the menus, the palette and the drop zones, `pane 3 of 4` in the log.
// All of them are the pane's 1-based place in reading order, and this file is the
// only place that `+ 1` is written.

/// Where one window sits: its space, its pane's number, and its tab within the pane.
public struct PaneLocation: Equatable, Sendable {
    public let key: SpaceKey
    public let paneID: PaneID
    /// 1-based, reading order.
    public let paneNumber: Int
    /// 1-based position in the pane's stable tab order.
    public let tabNumber: Int
    public let tabCount: Int

    /// `pane 2, tab 1 of 3` — the palette subtitle.
    public var summary: String { "pane \(paneNumber), tab \(tabNumber) of \(tabCount)" }

    /// `P2 tab 1/3` — the inspector's locator, matching the diagram's `P2`.
    public var locator: String { "\(PaneNaming.tag(paneNumber)) tab \(tabNumber)/\(tabCount)" }
}

public enum PaneNaming {
    /// `Pane 3` — where a pane is a destination the user picks.
    public static func title(_ number: Int) -> String { "Pane \(number)" }

    /// `P3` — the box art and the locators that point into it.
    public static func tag(_ number: Int) -> String { "P\(number)" }

    /// `empty`, `1 tab`, `3 tabs`.
    public static func tabCount(_ count: Int) -> String {
        count == 0 ? "empty" : "\(count) tab\(count == 1 ? "" : "s")"
    }
}

public extension ColumnStacks {
    /// Every pane with its number, in reading order.
    var numberedPanes: [(number: Int, id: PaneID)] {
        paneIDs.enumerated().map { (number: $0.offset + 1, id: $0.element) }
    }

    /// 1-based place in reading order, or nil for a pane not in this tree.
    func paneNumber(of id: PaneID) -> Int? {
        paneIDs.firstIndex(of: id).map { $0 + 1 }
    }

    /// `pane 2 of 4`, for a log line — pane ids are UUIDs and mean nothing to whoever
    /// reads the log after a wake went wrong.
    func logLabel(of id: PaneID) -> String {
        guard let number = paneNumber(of: id) else { return "an unknown pane" }
        return "pane \(number) of \(paneCount)"
    }

    /// Where `windowID` sits in this space, if it is a tab here.
    func location(of windowID: WindowID, in key: SpaceKey) -> PaneLocation? {
        guard let pane = pane(of: windowID),
              let number = paneNumber(of: pane) else { return nil }
        let tabs = windows(inPane: pane)
        guard let tab = tabs.firstIndex(of: windowID) else { return nil }
        return PaneLocation(key: key, paneID: pane, paneNumber: number, tabNumber: tab + 1, tabCount: tabs.count)
    }
}
