import Foundation

/// Which desktops the palette lists, and how it names the ones it cannot.
///
/// **One rule for both desktop lists** — *send window to* and *switch desktop* — and
/// the rule is the "Switch to Desktop N" shortcut, because that one keystroke is the
/// whole mechanism at both ends. The current desktop is always listed even without
/// one: "you are here" is information rather than a destination. Everything else
/// without a shortcut is collapsed into a single disabled row that names it.
public struct DesktopListing: Equatable, Sendable {
    public let listed: [Int]
    public let unreachable: [Int]

    public init(count: Int, current: Int?, hasShortcut: (Int) -> Bool) {
        let all = count > 0 ? Array(1...count) : []
        listed = all.filter { $0 == current || hasShortcut($0) }
        unreachable = all.filter { $0 != current && !hasShortcut($0) }
    }

    /// The collapsed row's title — `Desktop 3`, `Desktops 6–8`, `Desktops 3, 7` — or
    /// nil when every desktop is listed, because a row explaining a limit nobody has
    /// hit is noise. Names the indices rather than "3 more": those are the numbers the
    /// user has to go and bind. Not necessarily a contiguous tail — shortcuts are the
    /// user's to bind, so 1, 2, 4, 5 leaves a hole at 3.
    public var unreachableTitle: String? {
        guard let first = unreachable.first, let last = unreachable.last else { return nil }
        if unreachable.count == 1 { return "Desktop \(first)" }
        if last - first == unreachable.count - 1 { return "Desktops \(first)–\(last)" }
        return "Desktops " + unreachable.map(String.init).joined(separator: ", ")
    }
}

public enum PaletteNumbering {
    /// The digit that picks the `number`th row (1-based), if it can be typed at all.
    /// A row gets no badge past 9 — a badge is a promise the key works.
    public static func digit(_ number: Int) -> Int? {
        (1...9).contains(number) ? number : nil
    }
}
