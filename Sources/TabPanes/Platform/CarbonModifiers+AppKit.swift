import AppKit
import TabPanesCore

extension CarbonModifiers {
    /// AppKit's device-independent modifier masks are Quartz's `CGEventFlags` bits —
    /// `NSEvent.ModifierFlags.control.rawValue == CGEventFlags.maskControl.rawValue`,
    /// and likewise for the other three — so the AppKit spelling goes through the one
    /// table in `TabPanesCore` rather than keeping a fourth copy of it here.
    init(_ flags: NSEvent.ModifierFlags) {
        self.init(CGEventFlags(rawValue: UInt64(flags.rawValue)))
    }
}
