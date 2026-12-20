import Testing
@testable import TabPanesCore

@Suite("WindowNaming")
struct WindowNamingTests {
    @Test("a tab shows the title, or the app when there is none")
    func shortTitle() {
        #expect(WindowNaming.shortTitle(title: "main.swift", appName: "Xcode") == "main.swift")
        #expect(WindowNaming.shortTitle(title: "", appName: "Xcode") == "Xcode")
    }

    /// The regression this type exists for: the status menu read "Foo — Foo".
    @Test("a qualified title never repeats the app name")
    func qualifiedTitle() {
        #expect(WindowNaming.qualifiedTitle(title: "main.swift", appName: "Xcode") == "Xcode — main.swift")
        #expect(WindowNaming.qualifiedTitle(title: "", appName: "Xcode") == "Xcode")
        #expect(WindowNaming.qualifiedTitle(title: "Xcode", appName: "Xcode") == "Xcode")
    }

    @Test("the snapshot accessors use the same rule")
    func snapshotAccessors() {
        let untitled = WindowSnapshot(windowID: 1, appName: "Foo")
        #expect(untitled.shortTitle == "Foo")
        #expect(untitled.qualifiedTitle == "Foo")
    }
}

@Suite("Pane numbering")
struct PaneNumberingTests {
    let key = SpaceKey(displayUUID: "D", spaceUUID: "S")

    func stacks() -> ColumnStacks {
        ColumnStacks(columnCount: 3, stacks: [[10], [11, 12], []])
    }

    @Test("panes number from 1 in reading order, and every label uses that number")
    func numbering() throws {
        let stacks = stacks()
        #expect(stacks.numberedPanes.map(\.number) == [1, 2, 3])
        #expect(stacks.numberedPanes.map(\.id) == stacks.paneIDs)
        let second = try #require(stacks.paneID(at: 1))
        #expect(stacks.paneNumber(of: second) == 2)
        #expect(stacks.logLabel(of: second) == "pane 2 of 3")
        #expect(stacks.logLabel(of: PaneID.generate()) == "an unknown pane")
    }

    @Test("a window's location names its pane and tab, 1-based")
    func location() throws {
        let location = try #require(stacks().location(of: 12, in: key))
        #expect(location.paneNumber == 2)
        #expect(location.tabNumber == 2)
        #expect(location.tabCount == 2)
        #expect(location.summary == "pane 2, tab 2 of 2")
        #expect(location.locator == "P2 tab 2/2")
        #expect(stacks().location(of: 99, in: key) == nil)
    }

    @Test("labels for windows, panes and tab counts")
    func labels() {
        #expect(WindowNaming.label(id: 1373, appName: "cmux") == "#1373 cmux")
        #expect(WindowNaming.label(id: 1373, appName: nil) == "#1373")
        #expect(PaneNaming.title(3) == "Pane 3")
        #expect(PaneNaming.tag(3) == "P3")
        #expect(PaneNaming.tabCount(0) == "empty")
        #expect(PaneNaming.tabCount(1) == "1 tab")
        #expect(PaneNaming.tabCount(4) == "4 tabs")
    }
}
