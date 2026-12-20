import CoreGraphics
import Foundation

/// Everything a hotkey can trigger. Kept in the pure core so default bindings
/// and persistence are testable without Carbon.
///
/// Seven actions: six on the two axes the user actually moves along — desktops,
/// and windows — plus the action palette, which is where everything *numbered*
/// went. The earlier set (switch-to-desktop-N, focus-column-N, move-to-column-N,
/// set-column-count-N, toggle native/tabbed, per-column tab cycling) was 26
/// registered chords and none of it earned its keystroke: the numbered variants
/// need you to know an index before you press anything, and per-column cycling is
/// the wrong unit because the thought is "the next window along", not "the next
/// tab inside this column".
///
/// The palette is how a numbered destination comes back without a chord per
/// number: one keystroke puts the desktops and panes on screen *named*, so the
/// index is read rather than remembered. It replaced
/// `moveWindowToSpaceLeft`/`Right`, which could only step one desktop at a time
/// and clamped at the ends — three separate ~0.85 s gestures to reach desktop 4
/// from desktop 1, on a four-modifier chord with nothing on screen to say where
/// the window would land.
///
/// String-backed on purpose. With no associated values the enum is
/// `CaseIterable` — the settings list is literally `allCases`, in this order —
/// and its Codable form is a bare string, which the lossy decode in
/// `ConfigStore` can skip over when an old config names an action this build no
/// longer has.
public enum HotkeyAction: String, Codable, CaseIterable, Hashable, Sendable, CustomStringConvertible {
    case focusTabLeft
    case focusTabRight
    case spaceLeft
    case spaceRight
    case moveWindowLeft
    case moveWindowRight
    case showActionPalette

    public var description: String {
        switch self {
        case .focusTabLeft: return "Focus tab to the left"
        case .focusTabRight: return "Focus tab to the right"
        case .spaceLeft: return "Previous desktop"
        case .spaceRight: return "Next desktop"
        case .moveWindowLeft: return "Move window left"
        case .moveWindowRight: return "Move window right"
        case .showActionPalette: return "Show the action palette"
        }
    }
}

/// Carbon modifier bit flags, spelled out so this target needs no Carbon import.
public struct CarbonModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let command = CarbonModifiers(rawValue: 0x0100)
    public static let shift = CarbonModifiers(rawValue: 0x0200)
    public static let option = CarbonModifiers(rawValue: 0x0800)
    public static let control = CarbonModifiers(rawValue: 0x1000)

    /// `⌃⌥` — the base chord for this app's *window* actions.
    ///
    /// `⌃` alone is deliberately left to desktop switching, because that is what
    /// macOS itself puts there: our `⌃←/→` replaces the OS's own "Move left/right
    /// a space" rather than sitting next to it. Everything else is that chord plus
    /// modifiers, so the whole set reads as one ladder — see `defaults`.
    public static let base: CarbonModifiers = [.control, .option]

    /// The four modifiers in Apple's display order, each with its `CGEventFlags` mask
    /// and glyph — the one table every conversion and every label reads, so the
    /// Carbon, Quartz and AppKit spellings of a chord cannot drift apart.
    /// `NSEvent.ModifierFlags` shares Quartz's raw bits (see the app's bridge).
    static let table: [(carbon: CarbonModifiers, quartz: CGEventFlags, symbol: String)] = [
        (.control, .maskControl, "⌃"),
        (.option, .maskAlternate, "⌥"),
        (.shift, .maskShift, "⇧"),
        (.command, .maskCommand, "⌘"),
    ]

    /// Only the four chord modifiers survive; caps lock, fn and the device-dependent
    /// bits a stored symbolic-hotkey mask carries are dropped.
    public init(_ flags: CGEventFlags) {
        self = Self.table.reduce(into: []) { result, row in
            if flags.contains(row.quartz) { result.insert(row.carbon) }
        }
    }

    public var cgEventFlags: CGEventFlags {
        Self.table.reduce(into: []) { result, row in
            if contains(row.carbon) { result.insert(row.quartz) }
        }
    }

    public var symbols: String {
        Self.table.filter { contains($0.carbon) }.map(\.symbol).joined()
    }
}

/// Virtual key codes, and how to name one.
///
/// Deliberately *not* layout-aware: `TabPanesCore` is Carbon-free, so it cannot ask
/// the current keyboard layout what key 12 produces. The table below is right on
/// a US layout and is used for the built-in defaults; what makes an arbitrary
/// layout correct is `HotkeyBinding.keyLabel`, captured from the recording event
/// itself.
public enum KeyCode {
    public static let digits: [UInt32] = [18, 19, 20, 21, 23, 22, 26, 28, 25] // 1…9
    public static let leftArrow: UInt32 = 123
    public static let rightArrow: UInt32 = 124
    public static let tab: UInt32 = 48
    public static let backslash: UInt32 = 42
    /// The palette's default key. `T` for "tabs", and free on every rung of the
    /// ladder because nothing else here is a letter.
    public static let t: UInt32 = 17

    private static let names: [UInt32: String] = [
        // Letters, in the physical order of the US layout.
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C",
        9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        31: "O", 32: "U", 34: "I", 35: "P", 37: "L", 38: "J", 40: "K", 45: "N",
        46: "M",
        // Digits and the punctuation on their row.
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 25: "9", 26: "7",
        28: "8", 29: "0", 24: "=", 27: "-",
        // Remaining punctuation.
        30: "]", 33: "[", 39: "'", 41: ";", 42: "\\", 43: ",", 44: "/", 47: ".",
        50: "`",
        // Named keys, with the symbol macOS uses in a menu where there is one.
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 71: "Clear",
        76: "⌤", 114: "Help", 115: "↖", 116: "⇞", 117: "⌦", 119: "↘",
        121: "⇟",
        // Arrows.
        123: "←", 124: "→", 125: "↓", 126: "↑",
        // Function keys, whose codes are in no useful order at all.
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
        105: "F13", 107: "F14", 113: "F15",
    ]

    public static func label(for keyCode: UInt32) -> String {
        names[keyCode] ?? "key \(keyCode)"
    }
}

public struct HotkeyBinding: Codable, Hashable, Sendable {
    public var action: HotkeyAction
    /// `nil` means the user cleared this shortcut. Distinct from the binding
    /// being *absent*, which means "never configured" and is refilled from the
    /// defaults by `ConfigStore.migrate` — without that distinction a cleared
    /// shortcut would come back on the next launch.
    public var keyCode: UInt32?
    public var modifiers: CarbonModifiers
    /// What the key produced on the keyboard that recorded it. Stored because
    /// only the recording event knows, and a non-US layout has no chance of
    /// being labelled correctly from the key code alone.
    public var keyLabel: String?

    public init(
        action: HotkeyAction,
        keyCode: UInt32?,
        modifiers: CarbonModifiers,
        keyLabel: String? = nil
    ) {
        self.action = action
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyLabel = keyLabel
    }

    public var isCleared: Bool { keyCode == nil }

    public var shortcutLabel: String {
        guard let keyCode else { return "—" }
        return modifiers.symbols + (keyLabel ?? KeyCode.label(for: keyCode))
    }

    /// The shipping defaults: one ladder on `←`/`→`, each rung adding a modifier
    /// as the action does more, plus the palette on the top rung's `T`.
    ///
    /// | | | |
    /// |---|---|---|
    /// | `⌃` | desktop | switch to the previous/next desktop |
    /// | `⌃⌥` | focus | move focus one tab along |
    /// | `⌃⌥⇧` | move | carry the window one tab along |
    /// | `⌃⌥⇧⌘T` | palette | everything with a destination to name |
    ///
    /// The palette sits on the rung the retired `moveWindowToSpaceLeft/Right`
    /// occupied, because it is what does that job now — but on `T` rather than an
    /// arrow, since it has no direction.
    ///
    /// `⌃←/→` is macOS's own factory chord for switching spaces, taken on purpose:
    /// it is the chord the gesture already means, and this app's switching does
    /// what the OS's does plus keeping the tab model in step. Where the OS still
    /// holds that chord itself, registration is skipped rather than fought over —
    /// see `AppDelegate.bindingsToRegister`.
    public static var defaults: [HotkeyBinding] {
        [
            HotkeyBinding(action: .focusTabLeft, keyCode: KeyCode.leftArrow, modifiers: .base),
            HotkeyBinding(action: .focusTabRight, keyCode: KeyCode.rightArrow, modifiers: .base),
            HotkeyBinding(action: .spaceLeft, keyCode: KeyCode.leftArrow, modifiers: [.control]),
            HotkeyBinding(action: .spaceRight, keyCode: KeyCode.rightArrow, modifiers: [.control]),
            HotkeyBinding(action: .moveWindowLeft, keyCode: KeyCode.leftArrow, modifiers: [.control, .option, .shift]),
            HotkeyBinding(action: .moveWindowRight, keyCode: KeyCode.rightArrow, modifiers: [.control, .option, .shift]),
            HotkeyBinding(action: .showActionPalette, keyCode: KeyCode.t, modifiers: [.control, .option, .shift, .command]),
        ]
    }

    /// The defaults this build replaced, kept only so `ConfigStore.migrate` can
    /// tell "still on the old default" from "the user chose this chord" — the
    /// second must never be rewritten. Delete these once schema 2 is old news.
    static var supersededDefaults: [HotkeyAction: HotkeyBinding] {
        [
            .spaceLeft: HotkeyBinding(action: .spaceLeft, keyCode: KeyCode.leftArrow, modifiers: [.control, .option, .shift]),
            .spaceRight: HotkeyBinding(action: .spaceRight, keyCode: KeyCode.rightArrow, modifiers: [.control, .option, .shift]),
            .moveWindowLeft: HotkeyBinding(action: .moveWindowLeft, keyCode: KeyCode.leftArrow, modifiers: [.control, .option, .command]),
            .moveWindowRight: HotkeyBinding(action: .moveWindowRight, keyCode: KeyCode.rightArrow, modifiers: [.control, .option, .command]),
        ]
    }

    public static func `default`(for action: HotkeyAction) -> HotkeyBinding {
        defaults.first { $0.action == action }
            ?? HotkeyBinding(action: action, keyCode: nil, modifiers: [])
    }
}
