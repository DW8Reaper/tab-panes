import Testing
@testable import TabPanesCore

@Suite("AppVersion")
struct AppVersionTests {
    @Test("the short version alone, when the build number repeats it")
    func sameBuild() {
        let info = ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "0.1.0"]
        #expect(AppVersion.summary(infoDictionary: info) == "0.1.0")
    }

    @Test("a distinct build number is named")
    func distinctBuild() {
        let info = ["CFBundleShortVersionString": "0.2.0", "CFBundleVersion": "42"]
        #expect(AppVersion.summary(infoDictionary: info) == "0.2.0 (build 42)")
    }

    @Test("a bare executable says it has no version rather than printing nothing")
    func unbundled() {
        #expect(AppVersion.summary(infoDictionary: nil).contains("unbundled"))
        #expect(AppVersion.summary(infoDictionary: ["CFBundleExecutable": "x"]).contains("unbundled"))
    }
}
