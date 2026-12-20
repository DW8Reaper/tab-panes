import Testing
@testable import TabPanesCore

/// The names macOS keys things on: changing either one after release costs every user
/// their settings or makes the documented log commands return nothing.
@Suite("App identity")
struct AppIdentityTests {
    @Test("the settings folder carries the app's name")
    func settingsFolder() {
        #expect(ConfigStore.defaultDirectory.lastPathComponent == "TabPanes")
    }

    @Test("the log subsystem is the bundle id")
    func subsystem() {
        #expect(Log.subsystem == "com.mangledbits.tabpanes")
    }
}
