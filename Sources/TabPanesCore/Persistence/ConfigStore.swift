import Foundation

/// One persisted space entry. Stored as an array rather than a dictionary so
/// the JSON stays readable and hand-editable — the composite key would
/// otherwise have to be flattened into a string.
public struct SpaceEntry: Codable, Equatable, Sendable {
    public var displayUUID: String
    public var spaceUUID: String
    public var settings: SpaceSettings

    public init(key: SpaceKey, settings: SpaceSettings) {
        self.displayUUID = key.displayUUID
        self.spaceUUID = key.spaceUUID
        self.settings = settings
    }

    public var key: SpaceKey { SpaceKey(displayUUID: displayUUID, spaceUUID: spaceUUID) }
}

public struct Configuration: Codable, Equatable, Sendable {
    /// 3 — columns became a recursive tiling tree, so `columnCount` / `fractions` /
    /// `columns` were folded into a single `layout`.
    public static let currentSchemaVersion = 3

    public var schemaVersion: Int
    public var spaces: [SpaceEntry]
    /// Bundle IDs that always float, never tab.
    public var excludedBundleIDs: [String]
    public var metrics: LayoutMetrics
    public var hotkeys: [HotkeyBinding]
    /// When true, every intended AX mutation is logged and nothing is applied.
    public var dryRun: Bool
    /// Whether newly created tab-eligible windows join a column automatically.
    public var adoptNewWindows: Bool
    /// Whether middle-clicking a tab closes its window.
    public var closeTabOnMiddleClick: Bool
    /// Whether every tab carries a close button.
    public var showTabCloseButtons: Bool
    /// Whether floating windows get a tab too. They are still never moved or resized.
    public var tabFloatingWindows: Bool
    /// Whether to ask GitHub for a newer release: at launch, daily, and when this is turned
    /// on. The only thing that makes the app use the network.
    public var checkForUpdates: Bool

    public init(
        schemaVersion: Int = Configuration.currentSchemaVersion,
        spaces: [SpaceEntry] = [],
        excludedBundleIDs: [String] = Configuration.defaultExclusions,
        metrics: LayoutMetrics = .default,
        hotkeys: [HotkeyBinding] = HotkeyBinding.defaults,
        dryRun: Bool = false,
        adoptNewWindows: Bool = true,
        closeTabOnMiddleClick: Bool = true,
        showTabCloseButtons: Bool = true,
        tabFloatingWindows: Bool = false,
        checkForUpdates: Bool = true
    ) {
        self.schemaVersion = schemaVersion
        self.spaces = spaces
        self.excludedBundleIDs = excludedBundleIDs
        self.metrics = metrics
        self.hotkeys = hotkeys
        self.dryRun = dryRun
        self.adoptNewWindows = adoptNewWindows
        self.closeTabOnMiddleClick = closeTabOnMiddleClick
        self.showTabCloseButtons = showTabCloseButtons
        self.tabFloatingWindows = tabFloatingWindows
        self.checkForUpdates = checkForUpdates
    }

    /// Every field decoded leniently, with its default as the fallback.
    ///
    /// A missing key otherwise fails the whole decode, and a failed decode
    /// quarantines the file — discarding every saved per-space layout. That trap
    /// is normally sprung by *adding* a field, but `hotkeys` shows it has a twin:
    /// **removing** an enum case makes every config naming it undecodable too. So
    /// bindings are decoded through `Lossy`, which drops an entry whose action
    /// this build no longer has instead of taking the file down with it.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = Configuration()
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? fallback.schemaVersion
        spaces = try container.decodeIfPresent([SpaceEntry].self, forKey: .spaces) ?? fallback.spaces
        excludedBundleIDs = try container.decodeIfPresent([String].self, forKey: .excludedBundleIDs) ?? fallback.excludedBundleIDs
        metrics = try container.decodeIfPresent(LayoutMetrics.self, forKey: .metrics) ?? fallback.metrics
        hotkeys = try container.decodeIfPresent([Lossy<HotkeyBinding>].self, forKey: .hotkeys)?
            .compactMap(\.value) ?? fallback.hotkeys
        dryRun = try container.decodeIfPresent(Bool.self, forKey: .dryRun) ?? fallback.dryRun
        adoptNewWindows = try container.decodeIfPresent(Bool.self, forKey: .adoptNewWindows) ?? fallback.adoptNewWindows
        closeTabOnMiddleClick = try container.decodeIfPresent(Bool.self, forKey: .closeTabOnMiddleClick) ?? fallback.closeTabOnMiddleClick
        showTabCloseButtons = try container.decodeIfPresent(Bool.self, forKey: .showTabCloseButtons) ?? fallback.showTabCloseButtons
        tabFloatingWindows = try container.decodeIfPresent(Bool.self, forKey: .tabFloatingWindows) ?? fallback.tabFloatingWindows
        checkForUpdates = try container.decodeIfPresent(Bool.self, forKey: .checkForUpdates) ?? fallback.checkForUpdates
    }

    /// Every preference back to its default, keeping `spaces`, `excludedBundleIDs` and
    /// `checkForUpdates`.
    ///
    /// "Reset all settings" means the things Settings edits — metrics, shortcuts, the
    /// options — and not the user's *arrangement*: each desktop's mode, pane tree
    /// and which windows live where are work, not preferences, and wiping them would
    /// scatter every window on the next refresh. The Always Float list is kept too, and
    /// has its own reset (`resettingExclusions`): it is a list the user builds up app by
    /// app, and wanting the spacing back to default says nothing about wanting to rebuild
    /// it. So is the update check: a reset must not put someone who turned it off back on
    /// the network. Built from `Configuration(...)` rather than field by field, so a preference
    /// added later is reset without anyone remembering to list it here.
    public func resettingPreferences() -> Configuration {
        Configuration(spaces: spaces, excludedBundleIDs: excludedBundleIDs, checkForUpdates: checkForUpdates)
    }

    /// The Always Float list back to `defaultExclusions`, and nothing else.
    public func resettingExclusions() -> Configuration {
        var reset = self
        reset.excludedBundleIDs = Self.defaultExclusions
        return reset
    }

    /// Apps that are all-but-always wrong to tab: system UI, launchers and
    /// utilities whose windows are transient by nature.
    public static let defaultExclusions = [
        "com.apple.systempreferences",
        "com.apple.ActivityMonitor",
        "com.apple.finder.SaveDialog",
        "com.apple.ScreenSaver.Engine",
        "com.apple.controlcenter",
        "com.raycast.macos",
        "com.runningwithcrayons.Alfred",
    ]

    public var classifier: WindowClassifier {
        WindowClassifier(
            excludedBundleIDs: Set(excludedBundleIDs),
            ownPID: ProcessInfo.processInfo.processIdentifier,
            tabsFloatingWindows: tabFloatingWindows
        )
    }

    public func settings(for key: SpaceKey) -> SpaceSettings {
        spaces.first { $0.key == key }?.settings ?? .default
    }

    public mutating func setSettings(_ settings: SpaceSettings, for key: SpaceKey) {
        if let index = spaces.firstIndex(where: { $0.key == key }) {
            spaces[index].settings = settings
        } else {
            spaces.append(SpaceEntry(key: key, settings: settings))
        }
    }

    public mutating func updateSettings(for key: SpaceKey, _ mutate: (inout SpaceSettings) -> Void) {
        var settings = settings(for: key)
        mutate(&settings)
        setSettings(settings, for: key)
    }

    /// Forgets spaces belonging to displays that are no longer known *and* were
    /// left in native mode — keeps the file from growing without bound while
    /// never discarding a layout the user actually configured.
    ///
    /// `layout` has to be part of the test, not just the legacy `columns`: a space
    /// the user split into panes is configured even with nothing in it, and reading
    /// only the old field would start deleting exactly those.
    public mutating func pruneUnconfigured() {
        spaces.removeAll { entry in
            entry.settings.mode == .native
                && entry.settings.columns.allSatisfy(\.isEmpty)
                && (entry.settings.layout?.isUnconfigured ?? true)
        }
    }
}

/// One array element, decoded if it can be and dropped if it cannot.
///
/// The wrapper consumes exactly one element either way, which is what keeps the
/// unkeyed container in step — a `try?` around the element decode inside a manual
/// loop would leave the cursor wherever the failed attempt abandoned it.
private struct Lossy<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

/// JSON-backed configuration, atomically written.
public final class ConfigStore {
    public enum StoreError: Error, CustomStringConvertible {
        case unreadable(String)

        public var description: String {
            switch self {
            case .unreadable(let detail): return "configuration could not be read: \(detail)"
            }
        }
    }

    public let directory: URL
    public var fileURL: URL { directory.appendingPathComponent("config.json") }

    /// Non-fatal problems encountered on the last load, for the diagnostics panel.
    public private(set) var lastLoadWarning: String?

    public private(set) var configuration: Configuration

    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("TabPanes", isDirectory: true)
    }

    public init(directory: URL = ConfigStore.defaultDirectory) {
        self.directory = directory
        self.configuration = Configuration()
        load()
    }

    private static var decoder: JSONDecoder { JSONDecoder() }
    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    public func load() {
        lastLoadWarning = nil
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            configuration = Configuration()
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            var loaded = try Self.decoder.decode(Configuration.self, from: data)
            Self.migrate(&loaded)
            configuration = loaded
        } catch {
            // A corrupt config must never stop the app from launching: keep the
            // bad file aside, start clean, and say so in diagnostics.
            lastLoadWarning = "\(error.localizedDescription) — starting from defaults"
            quarantineBadFile()
            configuration = Configuration()
        }
    }

    @discardableResult
    public func save() -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try Self.encoder.encode(configuration)
            // Atomic: write to a sibling then swap, so a crash mid-write cannot
            // leave a truncated config behind.
            let temporary = directory.appendingPathComponent("config.json.tmp")
            try data.write(to: temporary, options: .atomic)
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temporary)
            return true
        } catch {
            lastLoadWarning = "could not save configuration: \(error.localizedDescription)"
            return false
        }
    }

    public func mutate(_ change: (inout Configuration) -> Void) {
        change(&configuration)
        save()
    }

    /// Schema migration. Each step bumps the version so upgrades are
    /// idempotent and a downgrade is at least detectable.
    static func migrate(_ configuration: inout Configuration) {
        if configuration.schemaVersion < 1 {
            configuration.schemaVersion = 1
        }
        // Schema 2 re-cut the shortcut ladder: desktop switching moved down to a
        // bare `⌃`, and everything else shifted up a rung. A config written before
        // that has the old chords saved explicitly, so without this step the new
        // defaults would never reach anyone who had already run the app.
        //
        // Only bindings still sitting on the *old default* are rewritten, and only
        // when `keyLabel` is nil — a recorded shortcut always carries the label the
        // recording keyboard produced, so that nil is the difference between "never
        // touched" and "the user deliberately chose this chord". Mapped in one pass
        // from a snapshot of the old table, because two of the new chords are other
        // actions' old ones and applying them in sequence would cascade.
        if configuration.schemaVersion < 2 {
            let superseded = HotkeyBinding.supersededDefaults
            configuration.hotkeys = configuration.hotkeys.map { binding in
                guard let old = superseded[binding.action],
                      binding.keyLabel == nil,
                      binding.keyCode == old.keyCode,
                      binding.modifiers == old.modifiers else { return binding }
                return .default(for: binding.action)
            }
            configuration.schemaVersion = 2
        }
        // Schema 3 replaced the flat column list with a tiling tree. Every existing
        // config describes its spaces as `columnCount` + `fractions` + `columns`, so
        // this is what makes an old two-column space come back as exactly two
        // columns rather than as a default.
        //
        // Written only for spaces worth remembering. A native space nobody ever
        // shaped stays without a `layout`, so `pruneUnconfigured` can still forget
        // it — giving every entry a tree would make the file grow without bound.
        if configuration.schemaVersion < 3 {
            for index in configuration.spaces.indices {
                var settings = configuration.spaces[index].settings
                let worthKeeping = settings.mode == .tabbed
                    || settings.columns.contains { !$0.isEmpty }
                if settings.layout == nil, worthKeeping {
                    let count = max(1, min(LayoutEngine.maximumColumnCount, settings.columnCount))
                    let ids = (0..<count).map { _ in PaneID.generate() }
                    var windows: [PaneID: [WindowIdentity]] = [:]
                    for (position, id) in ids.enumerated() where position < settings.columns.count {
                        windows[id] = settings.columns[position]
                    }
                    // More saved columns than the count allows: the overflow joins
                    // the last pane, exactly as `ColumnStacks` folds it.
                    if settings.columns.count > count, let last = ids.last {
                        windows[last, default: []]
                            .append(contentsOf: settings.columns.dropFirst(count).flatMap { $0 })
                    }
                    settings.layout = PersistedPane(
                        tree: .columns(count, ids: ids, fractions: settings.fractions),
                        windows: windows
                    )
                }
                // Back to their defaults so the in-memory value matches what the new
                // `encode(to:)` writes — which is nothing.
                settings.columnCount = SpaceSettings.default.columnCount
                settings.fractions = []
                settings.columns = []
                configuration.spaces[index].settings = settings
            }
            configuration.schemaVersion = 3
        }
        // Give every action a binding, but only where there is no entry at all —
        // an entry with a nil `keyCode` is a shortcut the user deliberately
        // cleared, and refilling it would bring it back on every launch.
        let configured = Set(configuration.hotkeys.map(\.action))
        for action in HotkeyAction.allCases where !configured.contains(action) {
            configuration.hotkeys.append(.default(for: action))
        }
        // A config written by a newer build may contain fields we drop on the
        // next save; leave the version alone so that is visible in diagnostics.
        configuration.schemaVersion = min(configuration.schemaVersion, Configuration.currentSchemaVersion)
    }

    private func quarantineBadFile() {
        let backup = directory.appendingPathComponent("config.invalid.json")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: fileURL, to: backup)
    }
}
