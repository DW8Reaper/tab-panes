import Testing
@testable import TabPanesCore

@Suite("SpaceSettings.record")
struct SpaceSettingsRecordTests {
    let ids = [PaneID("a"), PaneID("b")]
    let firefox = WindowIdentity(bundleID: "org.mozilla.firefox", titleHint: "Docs")

    @Test func savesTheTreeAndItsMembership() {
        var settings = SpaceSettings()
        settings.record(tree: .columns(2, ids: ids), identities: [ids[0]: [firefox], ids[1]: []])
        #expect(settings.layout?.windowsByPane()[ids[0]] == [firefox])
        #expect(settings.layout?.paneTree()?.leafIDs == ids)
    }

    @Test func anAllEmptyPassKeepsTheSavedMembership() {
        var settings = SpaceSettings()
        settings.record(tree: .columns(2, ids: ids), identities: [ids[0]: [firefox]])
        settings.record(tree: .columns(2, ids: ids), identities: [ids[0]: [], ids[1]: []])
        #expect(settings.layout?.windowsByPane()[ids[0]] == [firefox])
    }

    @Test func aNewSplitIsSavedEvenWhenEmpty() {
        var settings = SpaceSettings()
        let three = ids + [PaneID("c")]
        settings.record(tree: .columns(3, ids: three), identities: [:])
        #expect(settings.layout != nil)
    }
}
