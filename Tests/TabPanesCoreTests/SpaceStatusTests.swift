import Testing
@testable import TabPanesCore

@Suite("SpaceStatus")
struct SpaceStatusTests {
    @Test("the mode decides, unless a fullscreen app owns the space")
    func classification() {
        #expect(SpaceStatus(mode: .tabbed, isFullscreen: false) == .tabbed)
        #expect(SpaceStatus(mode: .native, isFullscreen: false) == .native)
        #expect(SpaceStatus(mode: .tabbed, isFullscreen: true) == .fullscreen)
        #expect(SpaceStatus(mode: .native, isFullscreen: true) == .fullscreen)
    }

    @Test("only a tabbed space is managed")
    func managed() {
        #expect(SpaceStatus.tabbed.isManaged)
        #expect(!SpaceStatus.native.isManaged)
        #expect(!SpaceStatus.fullscreen.isManaged)
    }
}
