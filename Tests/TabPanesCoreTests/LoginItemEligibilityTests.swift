import Testing
@testable import TabPanesCore

@Suite("LoginItemEligibility")
struct LoginItemEligibilityTests {
    private let home = "/Users/someone"

    private func refusal(_ path: String) -> String? {
        LoginItemEligibility.refusal(bundlePath: path, homeDirectory: home)
    }

    @Test("the installed copy may open at login, from either Applications folder")
    func installed() {
        #expect(refusal("/Applications/TabPanes.app") == nil)
        #expect(refusal("/Users/someone/Applications/TabPanes.app") == nil)
        #expect(refusal("/Applications/Utilities/TabPanes.app/") == nil)
    }

    @Test("a development build is refused, and the reason names the way to install")
    func developmentBuild() {
        let reason = refusal("/Users/someone/projects/tabpanes/dist/TabPanes.app")
        #expect(reason?.contains("--install") == true)
    }

    @Test("a bare executable is refused — it is not an app bundle at all")
    func bareExecutable() {
        #expect(refusal("/Users/someone/projects/tabpanes/.build/debug") != nil)
    }

    @Test("a lookalike prefix is not an Applications folder")
    func lookalikePrefix() {
        #expect(refusal("/ApplicationsOld/TabPanes.app") != nil)
        #expect(refusal("/Users/someone/ApplicationsBackup/TabPanes.app") != nil)
        #expect(refusal("/Users/other/Applications/TabPanes.app") != nil)
    }

    @Test("a path that only climbs out of Applications is judged where it lands")
    func dotDot() {
        #expect(refusal("/Applications/../tmp/TabPanes.app") != nil)
    }
}
