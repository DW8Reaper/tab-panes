import CoreGraphics
import Testing
@testable import TabPanesCore

@Suite("CarbonModifiers")
struct CarbonModifiersTests {
    static let all: [CarbonModifiers] = (0..<16).map { bits in
        CarbonModifiers.table.enumerated().reduce(into: []) { result, entry in
            if bits & (1 << entry.offset) != 0 { result.insert(entry.element.carbon) }
        }
    }

    @Test("every combination survives Carbon → Quartz → Carbon", arguments: all)
    func roundTrip(modifiers: CarbonModifiers) {
        #expect(CarbonModifiers(modifiers.cgEventFlags) == modifiers)
    }

    @Test("each modifier maps to its own Quartz mask")
    func quartzMasks() {
        #expect(CarbonModifiers.control.cgEventFlags == .maskControl)
        #expect(CarbonModifiers.option.cgEventFlags == .maskAlternate)
        #expect(CarbonModifiers.shift.cgEventFlags == .maskShift)
        #expect(CarbonModifiers.command.cgEventFlags == .maskCommand)
    }

    /// A stored symbolic-hotkey mask carries device-dependent bits and can carry caps
    /// lock or fn; none of them is part of a chord.
    @Test("non-chord flags are dropped")
    func dropsNoise() {
        let noisy: CGEventFlags = [.maskControl, .maskAlphaShift, .maskSecondaryFn, CGEventFlags(rawValue: 0x1)]
        #expect(CarbonModifiers(noisy) == .control)
    }

    @Test("symbols read in Apple's order whatever order they were inserted in")
    func symbolOrder() {
        let modifiers: CarbonModifiers = [.command, .shift, .option, .control]
        #expect(modifiers.symbols == "⌃⌥⇧⌘")
        #expect(CarbonModifiers([.command, .control]).symbols == "⌃⌘")
    }
}
