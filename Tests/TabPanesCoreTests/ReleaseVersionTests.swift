import Foundation
import Testing
@testable import TabPanesCore

@Suite("ReleaseVersion")
struct ReleaseVersionTests {
    private func version(_ text: String) throws -> ReleaseVersion {
        try #require(ReleaseVersion(text))
    }

    @Test("ordered by number, not as text")
    func numericOrder() throws {
        #expect(try version("0.10.0") > version("0.9.0"))
        #expect(try version("1.0.0") > version("0.99.9"))
        #expect(try version("0.4.1") > version("0.4.0"))
        #expect(try !(version("0.3.0") > version("0.4.0")))
    }

    @Test("a v prefix and trailing zeros make no difference")
    func equivalentSpellings() throws {
        #expect(try version("v0.4.0") == version("0.4.0"))
        #expect(try version("1.2") == version("1.2.0"))
        #expect(try !(version("1.2.0") > version("1.2")))
        #expect(try version("v0.5.0").description == "0.5.0")
    }

    @Test("anything but dotted numbers is no version", arguments: ["", "v", "nightly", "0.5.0-beta", "0..5", "1.-2", "+1.0", "1.0."])
    func unparseable(text: String) {
        #expect(ReleaseVersion(text) == nil)
    }

    /// Trimmed from the real reply for 0.3.0.
    @Test("read from GitHub's reply")
    func gitHubReply() throws {
        let reply = #"{"html_url":"https://github.com/DW8Reaper/tab-panes/releases/tag/0.3.0","id":490196030,"tag_name":"0.3.0","name":"v0.3.0","draft":false,"prerelease":true}"#
        #expect(try ReleaseVersion(gitHubRelease: Data(reply.utf8)) == version("0.3.0"))
    }

    @Test("a reply with no usable tag is no version", arguments: [#"{"message":"Not Found","status":"404"}"#, "<html>", "", #"{"tag_name":"nightly"}"#])
    func badReply(text: String) {
        #expect(ReleaseVersion(gitHubRelease: Data(text.utf8)) == nil)
    }
}
