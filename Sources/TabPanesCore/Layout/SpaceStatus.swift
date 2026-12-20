import Foundation

/// Whether the current space of a display is ours to lay out — the one answer to
/// that question.
///
/// It was asked about ten different ways: some copies read the configured mode,
/// some the cached layout, and only some remembered that a fullscreen app owns its
/// space whatever the mode says (the drag handlers did not). Ask this instead.
///
/// Not the same question as "what is this desktop set to": the status menu and the
/// palette's mode strip show the *setting*, which stays `tabbed` while a fullscreen
/// app is in front, and read `SpaceSettings.mode` for that.
public enum SpaceStatus: Equatable, Sendable {
    /// Left exactly as macOS arranges it, by the user's choice.
    case native
    /// A fullscreen app owns the space. Outranks the mode: no framing, no tab bar,
    /// no raise, whatever the desktop is set to.
    case fullscreen
    /// Ours: panes, tab bars, framing.
    case tabbed

    public init(mode: SpaceMode, isFullscreen: Bool) {
        if isFullscreen {
            self = .fullscreen
        } else {
            self = mode == .tabbed ? .tabbed : .native
        }
    }

    public var isManaged: Bool { self == .tabbed }
}
