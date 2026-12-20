import CoreGraphics
import Foundation

/// One of macOS's own Mission Control shortcuts, as configured.
public struct SymbolicChord: Equatable, Sendable {
    public let keyCode: UInt32
    public let modifiers: CarbonModifiers

    public init(keyCode: UInt32, modifiers: CarbonModifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
}

/// Reading `com.apple.symbolichotkeys` — pure, so the parsing is tested without a
/// desktop. The app reads the preferences dictionary and hands it here.
///
/// **These are user-configurable, so read them, never assume them.** On the machine
/// the original bug was diagnosed on, Move left/right a space had been remapped to
/// `⌃⇧←/→`, and posting the factory chord did nothing, silently.
public enum SymbolicHotkeys {
    /// Mission Control's own ceiling on desktops.
    public static let maximumDesktopIndex = 16

    /// Switch to Desktop *N* is `117 + N`. It does **not** stop at 4 — id 122 is
    /// desktop 5. Ids the user never bound are absent, which reads as unavailable.
    public static func desktopID(_ index: Int) -> Int? {
        (1...maximumDesktopIndex).contains(index) ? 117 + index : nil
    }

    /// The two slots each for Move left / right a space, primary first.
    public static func relativeIDs(forward: Bool) -> [Int] {
        forward ? [81, 82] : [79, 80]
    }

    /// macOS's factory chords, for an entry that is enabled but stores no chord of its
    /// own. Only the ones known for certain: the primary Move left/right slots, and
    /// Switch to Desktop 1–9 on `⌃1`…`⌃9` (ANSI key codes, which are not in digit
    /// order). Anything else without a stored chord stays unavailable — a guessed
    /// chord posted into the void fails silently, which is the trap this file exists
    /// to avoid.
    static let factoryChords: [Int: SymbolicChord] = {
        var chords: [Int: SymbolicChord] = [
            79: SymbolicChord(keyCode: 123, modifiers: .control), // ⌃←
            81: SymbolicChord(keyCode: 124, modifiers: .control), // ⌃→
        ]
        for (offset, keyCode) in [18, 19, 20, 21, 23, 22, 26, 28, 25].enumerated() {
            chords[118 + offset] = SymbolicChord(keyCode: UInt32(keyCode), modifiers: .control)
        }
        return chords
    }()

    /// The chord for one symbolic hotkey in `AppleSymbolicHotKeys`, or nil when it is
    /// disabled or has no modifier.
    ///
    /// **An enabled entry need not store a chord.** Ticking a shortcut's box in System
    /// Settings without changing its keys writes only `enabled = 1`, and macOS then
    /// uses its factory chord. Reading that as "disabled" left a machine whose Move
    /// left/right a space worked perfectly unable to step desktops from the status
    /// menu, and registered our `⌃←/→` on top of macOS's own (2026-12-05).
    ///
    /// The stored mask is an `NSEvent.ModifierFlags` raw value plus device-dependent
    /// bits (and the function-key bit on the arrows); `CarbonModifiers` keeps only the
    /// four that make a chord.
    public static func chord(id: Int, in prefs: [String: Any]) -> SymbolicChord? {
        guard let entry = prefs["\(id)"] as? [String: Any],
              (entry["enabled"] as? NSNumber)?.boolValue == true else { return nil }
        guard let value = entry["value"] as? [String: Any] else { return factoryChords[id] }
        guard let parameters = value["parameters"] as? [Any],
              parameters.count >= 3,
              let keyCode = (parameters[1] as? NSNumber)?.uint32Value,
              let rawModifiers = (parameters[2] as? NSNumber)?.uint64Value else { return nil }
        let modifiers = CarbonModifiers(CGEventFlags(rawValue: rawModifiers))
        guard !modifiers.isEmpty else { return nil }
        return SymbolicChord(keyCode: keyCode, modifiers: modifiers)
    }
}
