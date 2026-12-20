import Foundation
import Testing
@testable import TabPanesCore

@Suite("SymbolicHotkeys")
struct SymbolicHotkeysTests {
    /// Shaped like `defaults read com.apple.symbolichotkeys`: numbers are NSNumbers,
    /// and the arrows carry the function-key bit (0x800000) alongside ⌃ (0x40000).
    func entry(enabled: Bool, keyCode: Int? = nil, mask: Int = 0) -> [String: Any] {
        var entry: [String: Any] = ["enabled": NSNumber(value: enabled)]
        if let keyCode {
            entry["value"] = ["parameters": [NSNumber(value: 65535), NSNumber(value: keyCode), NSNumber(value: mask)], "type": "standard"]
        }
        return entry
    }

    @Test("an enabled, bound entry yields its chord with only the chord modifiers")
    func bound() {
        let prefs: [String: Any] = ["81": entry(enabled: true, keyCode: 124, mask: 0x840000)]
        #expect(SymbolicHotkeys.chord(id: 81, in: prefs) == SymbolicChord(keyCode: 124, modifiers: .control))
    }

    @Test("a disabled or absent entry is unavailable")
    func disabledOrAbsent() {
        let prefs: [String: Any] = ["118": entry(enabled: false, keyCode: 18, mask: 0x40000)]
        #expect(SymbolicHotkeys.chord(id: 118, in: prefs) == nil)
        #expect(SymbolicHotkeys.chord(id: 119, in: prefs) == nil)
    }

    @Test("a remapped chord is read as remapped, never assumed")
    func remapped() {
        let prefs: [String: Any] = ["79": entry(enabled: true, keyCode: 123, mask: 0x860000)]
        #expect(SymbolicHotkeys.chord(id: 79, in: prefs) == SymbolicChord(keyCode: 123, modifiers: [.control, .shift]))
    }

    @Test("Switch to Desktop N is 117 + N, past 4, up to Mission Control's 16")
    func desktopIDs() {
        #expect(SymbolicHotkeys.desktopID(1) == 118)
        #expect(SymbolicHotkeys.desktopID(5) == 122)
        #expect(SymbolicHotkeys.desktopID(16) == 133)
        #expect(SymbolicHotkeys.desktopID(0) == nil)
        #expect(SymbolicHotkeys.desktopID(17) == nil)
    }
}

@Suite("SymbolicHotkeys factory defaults")
struct SymbolicHotkeysFactoryTests {
    /// What this machine's preferences actually hold for Move left/right a space: the
    /// user ticked the box and never touched the chord, so macOS stored only
    /// `enabled = 1`. The shortcut works — macOS uses its factory chord.
    let enabledOnly: [String: Any] = [
        "79": ["enabled": NSNumber(value: true)],
        "81": ["enabled": NSNumber(value: true)],
        "118": ["enabled": NSNumber(value: true)],
    ]

    @Test("an enabled entry with no stored chord means the factory chord")
    func enabledWithoutValue() {
        #expect(SymbolicHotkeys.chord(id: 79, in: enabledOnly) == SymbolicChord(keyCode: 123, modifiers: .control))
        #expect(SymbolicHotkeys.chord(id: 81, in: enabledOnly) == SymbolicChord(keyCode: 124, modifiers: .control))
        #expect(SymbolicHotkeys.chord(id: 118, in: enabledOnly) == SymbolicChord(keyCode: 18, modifiers: .control))
    }

    @Test("a disabled entry with no stored chord is still unavailable")
    func disabledWithoutValue() {
        let prefs: [String: Any] = ["81": ["enabled": NSNumber(value: false)]]
        #expect(SymbolicHotkeys.chord(id: 81, in: prefs) == nil)
    }

    /// No factory chord is assumed where none is known — an id outside the table
    /// stays unavailable rather than being guessed at.
    @Test("an enabled entry with no stored chord and no known default is unavailable")
    func noKnownDefault() {
        let prefs: [String: Any] = ["80": ["enabled": NSNumber(value: true)], "130": ["enabled": NSNumber(value: true)]]
        #expect(SymbolicHotkeys.chord(id: 80, in: prefs) == nil)
        #expect(SymbolicHotkeys.chord(id: 130, in: prefs) == nil)
    }
}
