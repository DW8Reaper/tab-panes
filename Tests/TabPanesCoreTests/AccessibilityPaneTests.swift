import Testing
@testable import TabPanesCore

@Suite("AccessibilityPane")
struct AccessibilityPaneTests {
    @Test("macOS 27 calls the pane Device Control and Data Access")
    func renamed() {
        #expect(AccessibilityPane.path(macOSMajor: 27)
            == "System Settings → Privacy & Security → Device Control and Data Access")
        #expect(AccessibilityPane.name(macOSMajor: 28) == "Device Control and Data Access")
    }

    @Test("earlier systems keep Accessibility")
    func earlier() {
        #expect(AccessibilityPane.path(macOSMajor: 26) == "System Settings → Privacy & Security → Accessibility")
        #expect(AccessibilityPane.name(macOSMajor: 14) == "Accessibility")
    }

    @Test("the separator is the caller's")
    func separator() {
        #expect(AccessibilityPane.path(macOSMajor: 14, separator: " › ") == "System Settings › Privacy & Security › Accessibility")
    }

    @Test("the override confirmations start at macOS 27.3")
    func override() {
        #expect(!AccessibilityPane.asksForOverride(macOSMajor: 27, minor: 2))
        #expect(AccessibilityPane.asksForOverride(macOSMajor: 27, minor: 3))
        #expect(AccessibilityPane.asksForOverride(macOSMajor: 28, minor: 0))
        #expect(!AccessibilityPane.asksForOverride(macOSMajor: 26, minor: 9))
    }

    @Test("every version is told to remove and add again; 27.3 also how to answer")
    func hints() {
        let old = AccessibilityPane.grantHints(macOSMajor: 26, minor: 0)
        #expect(old.count == 1)
        #expect(old[0].contains("remove it with −"))

        let new = AccessibilityPane.grantHints(macOSMajor: 27, minor: 3)
        #expect(new.count == 2)
        #expect(new[0].contains("Override System Protections"))
        #expect(new[1].contains("add it again with +"))
    }
}
