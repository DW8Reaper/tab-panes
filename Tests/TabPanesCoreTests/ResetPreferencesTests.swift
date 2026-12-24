import Foundation
import Testing
@testable import TabPanesCore

@Suite("Reset preferences")
struct ResetPreferencesTests {
    @Test("every preference returns to its default; spaces, the float list and the update check are kept")
    func resetKeepsSpaces() {
        let key = SpaceKey(displayUUID: "DISPLAY-UUID", spaceUUID: "SPACE-UUID")
        var configuration = Configuration()
        configuration.updateSettings(for: key) { $0.mode = .tabbed }
        configuration.excludedBundleIDs = ["com.example.only"]
        configuration.metrics.tabBarHeight = 48
        configuration.metrics.columnGap = 30
        configuration.hotkeys = []
        configuration.dryRun = true
        configuration.adoptNewWindows = false
        configuration.closeTabOnMiddleClick = false
        configuration.showTabCloseButtons = false
        configuration.tabFloatingWindows = true
        configuration.checkForUpdates = false

        let reset = configuration.resettingPreferences()

        #expect(reset.spaces == configuration.spaces)
        #expect(reset.settings(for: key).mode == .tabbed)
        #expect(reset.excludedBundleIDs == ["com.example.only"])
        // Everything else is exactly a fresh configuration's.
        var expected = Configuration()
        expected.spaces = configuration.spaces
        expected.excludedBundleIDs = configuration.excludedBundleIDs
        expected.checkForUpdates = false
        #expect(reset == expected)
    }

    @Test("resetting the float list touches nothing else")
    func resetExclusionsOnly() {
        var configuration = Configuration()
        configuration.excludedBundleIDs = ["com.example.only"]
        configuration.metrics.tabBarHeight = 48
        configuration.dryRun = true

        let reset = configuration.resettingExclusions()

        #expect(reset.excludedBundleIDs == Configuration.defaultExclusions)
        var expected = configuration
        expected.excludedBundleIDs = Configuration.defaultExclusions
        #expect(reset == expected)
    }
}
