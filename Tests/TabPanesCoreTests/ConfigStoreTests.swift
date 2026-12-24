import Foundation
import Testing
@testable import TabPanesCore

@Suite("ConfigStore")
struct ConfigStoreTests {
    private func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tabpanes-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private let key = SpaceKey(displayUUID: "DISPLAY-UUID", spaceUUID: "SPACE-UUID")

    @Test("a fresh store starts from defaults without writing anything")
    func freshStore() {
        let directory = temporaryDirectory()
        let store = ConfigStore(directory: directory)
        #expect(store.configuration.schemaVersion == Configuration.currentSchemaVersion)
        #expect(store.configuration.hotkeys.count == HotkeyBinding.defaults.count)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    @Test("configuration survives a save/load round trip")
    func roundTrip() {
        let directory = temporaryDirectory()
        let store = ConfigStore(directory: directory)
        let firefox = WindowIdentity(bundleID: "com.firefox", titleHint: "Docs")
        let terminal = WindowIdentity(bundleID: "com.terminal", titleHint: "zsh")
        let ids = (0..<3).map { PaneID("pane-\($0)") }
        store.mutate { configuration in
            configuration.updateSettings(for: key) { settings in
                settings.mode = .tabbed
                settings.layout = PersistedPane(
                    tree: .columns(3, ids: ids, fractions: [0.5, 0.25, 0.25]),
                    windows: [ids[0]: [firefox], ids[1]: [terminal], ids[2]: []]
                )
            }
            configuration.excludedBundleIDs.append("com.jetbrains.intellij")
            configuration.metrics.tabBarHeight = 32
            configuration.dryRun = true
            configuration.closeTabOnMiddleClick = false
            configuration.showTabCloseButtons = false
            configuration.tabFloatingWindows = true
            configuration.checkForUpdates = false
        }

        let reloaded = ConfigStore(directory: directory)
        let settings = reloaded.configuration.settings(for: key)
        #expect(settings.mode == .tabbed)
        let tree = try! #require(settings.layout?.paneTree())
        #expect(tree.leafIDs == ids)
        #expect(tree.topLevelColumnCount == 3)
        if case .split(_, let fractions, _) = tree {
            #expect(fractions == [0.5, 0.25, 0.25])
        }
        #expect(settings.layout?.windowsByPane()[ids[0]]?.first?.bundleID == "com.firefox")
        #expect(reloaded.configuration.excludedBundleIDs.contains("com.jetbrains.intellij"))
        #expect(reloaded.configuration.metrics.tabBarHeight == 32)
        #expect(reloaded.configuration.dryRun)
        #expect(!reloaded.configuration.closeTabOnMiddleClick)
        #expect(!reloaded.configuration.showTabCloseButtons)
        #expect(reloaded.configuration.classifier.tabsFloatingWindows)
        #expect(!reloaded.configuration.checkForUpdates)
        #expect(reloaded.configuration == store.configuration)
    }

    @Test("a nested tree round-trips, fractions and membership included")
    func nestedLayoutRoundTrip() {
        let directory = temporaryDirectory()
        let store = ConfigStore(directory: directory)
        // `a | (b over c)`, the recursive shape.
        let a = PaneID("a"), b = PaneID("b"), c = PaneID("c")
        let tree = PaneNode.split(axis: .horizontal, fractions: [0.7, 0.3], children: [
            .leaf(a),
            .split(axis: .vertical, fractions: [0.25, 0.75], children: [.leaf(b), .leaf(c)]),
        ])
        store.mutate {
            $0.updateSettings(for: key) { settings in
                settings.mode = .tabbed
                settings.layout = PersistedPane(tree: tree, windows: [
                    a: [WindowIdentity(bundleID: "com.a", titleHint: "A")],
                    c: [WindowIdentity(bundleID: "com.c", titleHint: "C")],
                ])
            }
        }

        let reloaded = ConfigStore(directory: directory).configuration.settings(for: key)
        #expect(reloaded.layout?.paneTree() == tree)
        #expect(reloaded.layout?.windowsByPane()[a]?.first?.bundleID == "com.a")
        #expect(reloaded.layout?.windowsByPane()[c]?.first?.bundleID == "com.c")
        // An empty pane keeps its place in the tree without an entry in the map.
        #expect(reloaded.layout?.windowsByPane()[b] == nil)
        #expect(reloaded.topLevelColumnCount == 2)
    }

    /// A hand-edited or corrupt file must not be able to produce a layout the tiler
    /// then has to cope with. Rejecting *the layout* is the right blast radius:
    /// throwing would quarantine the config and take every other space with it.
    @Test("an absurdly deep tree is rejected without quarantining the config")
    func rejectsPathologicalDepth() throws {
        let directory = temporaryDirectory()
        var deep = #"{ "id": "leaf", "windows": [] }"#
        for level in 0..<40 {
            deep = """
            { "id": "s\(level)", "axis": "vertical", "fractions": [0.5, 0.5], \
            "children": [\(deep), { "id": "other-\(level)", "windows": [] }] }
            """
        }
        let config = """
        {
          "schemaVersion": 3,
          "spaces": [
            {
              "displayUUID": "DISPLAY-UUID",
              "spaceUUID": "SPACE-UUID",
              "settings": { "mode": "tabbed", "layout": \(deep) }
            }
          ]
        }
        """
        try Data(config.utf8).write(to: directory.appendingPathComponent("config.json"))

        let store = ConfigStore(directory: directory)
        #expect(store.lastLoadWarning == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.invalid.json").path))
        let settings = store.configuration.settings(for: key)
        // The space is still tabbed and still known; only its shape was refused, so
        // it starts from the default and the user can rebuild it.
        #expect(settings.mode == .tabbed)
        #expect(settings.layout?.paneTree() == nil)
        #expect(settings.paneTree().leafIDs.count == SpaceSettings.default.columnCount)
    }

    @Test("unknown spaces read back as native defaults")
    func unknownSpace() {
        let store = ConfigStore(directory: temporaryDirectory())
        let settings = store.configuration.settings(for: SpaceKey(displayUUID: "x", spaceUUID: "y"))
        #expect(settings.mode == .native)
        #expect(settings == .default)
    }

    @Test("setting the same space twice updates rather than duplicates")
    func noDuplicateEntries() {
        var configuration = Configuration()
        configuration.updateSettings(for: key) { $0.layout = PersistedPane(tree: .columns(2), windows: [:]) }
        configuration.updateSettings(for: key) { $0.layout = PersistedPane(tree: .columns(3), windows: [:]) }
        #expect(configuration.spaces.count == 1)
        #expect(configuration.settings(for: key).topLevelColumnCount == 3)
    }

    @Test("a corrupt config file is quarantined and the app starts clean")
    func corruptFile() throws {
        let directory = temporaryDirectory()
        let fileURL = directory.appendingPathComponent("config.json")
        try Data("{ this is not json".utf8).write(to: fileURL)

        let store = ConfigStore(directory: directory)
        #expect(store.lastLoadWarning != nil)
        #expect(store.configuration == Configuration())
        // The bad file is kept for inspection rather than silently destroyed.
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.invalid.json").path))
    }

    /// Adding a field to `LayoutMetrics` must not make existing config files
    /// undecodable — that would quarantine the file and silently discard every
    /// saved per-space layout.
    @Test("a config written before the header spacings existed still loads")
    func decodesConfigWithoutNewMetrics() throws {
        let directory = temporaryDirectory()
        let legacy = """
        {
          "schemaVersion": 1,
          "spaces": [
            {
              "displayUUID": "DISPLAY-UUID",
              "spaceUUID": "SPACE-UUID",
              "settings": { "mode": "tabbed", "columnCount": 2, "fractions": [], "columns": [[], []] }
            }
          ],
          "excludedBundleIDs": ["com.example.app"],
          "metrics": { "tabBarHeight": 30, "columnGap": 12, "outerPadding": 4 },
          "hotkeys": [],
          "dryRun": false,
          "adoptNewWindows": true
        }
        """
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("config.json"))

        let store = ConfigStore(directory: directory)
        #expect(store.lastLoadWarning == nil)
        #expect(store.configuration.settings(for: key).mode == .tabbed)
        #expect(store.configuration.excludedBundleIDs == ["com.example.app"])
        // Known fields survive; the new ones take their defaults.
        #expect(store.configuration.metrics.tabBarHeight == 30)
        #expect(store.configuration.metrics.columnGap == 12)
        #expect(store.configuration.metrics.headerTopSpacing == 0)
        #expect(store.configuration.metrics.headerBottomSpacing == 0)
        #expect(store.configuration.metrics.minimumTabWidth == 60)
    }

    /// The same hazard, at its sharpest. `SpaceSettings` had the *synthesised*
    /// decode until `layout` was added to it: a missing key fails the whole decode,
    /// a failed decode quarantines the file, and quarantining the file discards
    /// every saved per-space layout there is — so adding the field would have
    /// destroyed exactly what it was for. This is the guard.
    @Test("a config written before the pane tree existed still loads and migrates to it")
    func migratesLegacyColumnsToPaneTree() throws {
        let directory = temporaryDirectory()
        let legacy = """
        {
          "schemaVersion": 2,
          "spaces": [
            {
              "displayUUID": "DISPLAY-UUID",
              "spaceUUID": "SPACE-UUID",
              "settings": {
                "mode": "tabbed",
                "columnCount": 2,
                "fractions": [0.65, 0.35],
                "columns": [
                  [{ "bundleID": "com.firefox", "titleHint": "Docs" }],
                  [{ "bundleID": "com.terminal", "titleHint": "zsh" }]
                ]
              }
            }
          ],
          "excludedBundleIDs": ["com.example.app"],
          "metrics": { "tabBarHeight": 30 },
          "dryRun": false,
          "adoptNewWindows": true
        }
        """
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("config.json"))

        let store = ConfigStore(directory: directory)
        #expect(store.lastLoadWarning == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.invalid.json").path))
        #expect(store.configuration.schemaVersion == 3)

        let settings = store.configuration.settings(for: key)
        #expect(settings.mode == .tabbed)
        // An old two-column space comes back as exactly two columns, at the widths
        // the user had dragged.
        let tree = try #require(settings.layout?.paneTree())
        #expect(tree.isFlatColumns)
        #expect(tree.topLevelColumnCount == 2)
        guard case .split(let axis, let fractions, _) = tree else {
            Issue.record("migrated tree should be a horizontal split")
            return
        }
        #expect(axis == .horizontal)
        #expect(fractions == [0.65, 0.35])
        // …and membership stays in the column it was saved in.
        let windows = settings.layout!.windowsByPane()
        #expect(windows[tree.leafIDs[0]]?.first?.bundleID == "com.firefox")
        #expect(windows[tree.leafIDs[1]]?.first?.bundleID == "com.terminal")

        // The legacy trio is cleared, and the next save drops it from the file too,
        // so there is one authority for a space's shape. (Loading alone rewrites
        // nothing — the file on disk is untouched until something saves.)
        #expect(settings.columns.isEmpty)
        #expect(settings.fractions.isEmpty)
        store.save()
        let written = try String(contentsOf: store.fileURL, encoding: .utf8)
        #expect(!written.contains("columnCount"))
        #expect(!written.contains("\"columns\""))
        // And the migrated layout survives that round trip unchanged.
        #expect(ConfigStore(directory: directory).configuration.settings(for: key).layout?.paneTree() == tree)
    }

    /// Migration must not hand a tree to every entry it touches, or
    /// `pruneUnconfigured` would never forget a desktop the user merely visited.
    @Test("migration leaves an untouched native space prunable")
    func migrationKeepsNativeSpacesPrunable() {
        let untouched = SpaceKey(displayUUID: "d", spaceUUID: "native")
        var configuration = Configuration(schemaVersion: 2)
        configuration.setSettings(SpaceSettings(mode: .native, columnCount: 2), for: untouched)
        ConfigStore.migrate(&configuration)
        #expect(configuration.settings(for: untouched).layout == nil)
        configuration.pruneUnconfigured()
        #expect(configuration.spaces.isEmpty)
    }

    /// The same add-a-field trap, from the other direction: this flag defaults to
    /// *on*, so an absent key must decode to `true`. Falling back to `Bool`'s zero
    /// value would silently turn the feature off for every existing install.
    @Test("a config written before middle-click close existed still loads, with it on")
    func decodesConfigWithoutMiddleClickClose() throws {
        let directory = temporaryDirectory()
        let legacy = """
        {
          "schemaVersion": 1,
          "spaces": [],
          "excludedBundleIDs": ["com.example.app"],
          "metrics": { "tabBarHeight": 30, "columnGap": 12, "outerPadding": 4 },
          "hotkeys": [],
          "dryRun": false,
          "adoptNewWindows": true
        }
        """
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("config.json"))

        let store = ConfigStore(directory: directory)
        #expect(store.lastLoadWarning == nil)
        #expect(store.configuration.excludedBundleIDs == ["com.example.app"])
        #expect(store.configuration.closeTabOnMiddleClick)
        #expect(store.configuration.showTabCloseButtons)
        #expect(!store.configuration.tabFloatingWindows)
        #expect(store.configuration.checkForUpdates)
    }

    @Test("middle-click close survives a save/load round trip")
    func middleClickCloseRoundTrip() {
        let directory = temporaryDirectory()
        let store = ConfigStore(directory: directory)
        store.mutate { $0.closeTabOnMiddleClick = false }
        #expect(!ConfigStore(directory: directory).configuration.closeTabOnMiddleClick)
    }

    @Test("header spacings survive a save/load round trip")
    func headerSpacingRoundTrip() {
        let directory = temporaryDirectory()
        let store = ConfigStore(directory: directory)
        store.mutate {
            $0.metrics.headerTopSpacing = 14
            $0.metrics.headerBottomSpacing = 7
            $0.metrics.minimumTabWidth = 180
        }
        let reloaded = ConfigStore(directory: directory)
        #expect(reloaded.configuration.metrics.headerTopSpacing == 14)
        #expect(reloaded.configuration.metrics.headerBottomSpacing == 7)
        #expect(reloaded.configuration.metrics.minimumTabWidth == 180)
    }

    @Test("migration fills in hotkeys and clamps a future schema version")
    func migration() {
        var legacy = Configuration(schemaVersion: 0, hotkeys: [])
        ConfigStore.migrate(&legacy)
        #expect(legacy.schemaVersion == Configuration.currentSchemaVersion)
        #expect(Set(legacy.hotkeys.map(\.action)) == Set(HotkeyAction.allCases))

        var future = Configuration(schemaVersion: 99)
        ConfigStore.migrate(&future)
        #expect(future.schemaVersion == Configuration.currentSchemaVersion)
    }

    /// Schema 2 re-cut the shortcut ladder. A config from schema 1 has the old
    /// chords written out explicitly, so without the rewrite nobody who had already
    /// run the app would ever see the new defaults — and the rewrite has to be able
    /// to tell an untouched default from a chord the user chose.
    @Test("schema 2 re-cuts the shortcut ladder, and only where it was untouched")
    func migratesSupersededShortcutDefaults() {
        var legacy = Configuration(
            schemaVersion: 1,
            hotkeys: [
                // Old defaults, never touched: these are the ones to re-cut.
                HotkeyBinding(action: .spaceLeft, keyCode: KeyCode.leftArrow, modifiers: [.control, .option, .shift]),
                HotkeyBinding(action: .moveWindowRight, keyCode: KeyCode.rightArrow, modifiers: [.control, .option, .command]),
                // Recorded by the user — same chord as an old default, but a
                // `keyLabel` only a recording produces. Must survive untouched.
                HotkeyBinding(action: .spaceRight, keyCode: KeyCode.rightArrow, modifiers: [.control, .option, .shift], keyLabel: "→"),
                // A chord of the user's own. Must survive untouched.
                HotkeyBinding(action: .focusTabLeft, keyCode: KeyCode.tab, modifiers: [.command], keyLabel: "⇥"),
                // Deliberately cleared. Must stay cleared, not be re-cut or refilled.
                HotkeyBinding(action: .moveWindowLeft, keyCode: nil, modifiers: []),
            ]
        )
        ConfigStore.migrate(&legacy)

        func binding(_ action: HotkeyAction) -> HotkeyBinding? {
            legacy.hotkeys.first { $0.action == action }
        }
        #expect(legacy.schemaVersion == Configuration.currentSchemaVersion)
        // Re-cut to the new ladder: desktop switching on a bare ⌃.
        #expect(binding(.spaceLeft)?.modifiers == [.control])
        #expect(binding(.spaceLeft)?.keyCode == KeyCode.leftArrow)
        // ⌃⌥⇧ is now *move*, which is where the old desktop chord went. Proof the
        // rewrite maps from a snapshot instead of cascading action to action.
        #expect(binding(.moveWindowRight)?.modifiers == [.control, .option, .shift])
        // Left alone.
        #expect(binding(.spaceRight)?.modifiers == [.control, .option, .shift])
        #expect(binding(.focusTabLeft)?.keyCode == KeyCode.tab)
        #expect(binding(.moveWindowLeft)?.isCleared == true)
        // The palette was absent, so it arrives on its default.
        #expect(binding(.showActionPalette)?.modifiers == [.control, .option, .shift, .command])
        #expect(binding(.showActionPalette)?.keyCode == KeyCode.t)
    }

    @Test("the shipping ladder is one modifier per rung, on the arrow keys")
    func defaultLadder() {
        func modifiers(_ action: HotkeyAction) -> CarbonModifiers? {
            HotkeyBinding.defaults.first { $0.action == action }?.modifiers
        }
        #expect(modifiers(.spaceLeft) == [.control])
        #expect(modifiers(.focusTabLeft) == [.control, .option])
        #expect(modifiers(.moveWindowLeft) == [.control, .option, .shift])
        // The top rung is the palette's, and it is the one thing here with no
        // direction — hence a letter rather than an arrow.
        #expect(modifiers(.showActionPalette) == [.control, .option, .shift, .command])
        #expect(HotkeyBinding.default(for: .showActionPalette).keyCode == KeyCode.t)
        // Every *directional* rung is on ← / →, and left and right differ only by
        // which arrow.
        for binding in HotkeyBinding.defaults where binding.action != .showActionPalette {
            #expect(binding.keyCode == KeyCode.leftArrow || binding.keyCode == KeyCode.rightArrow)
        }
        // No two actions may ship on the same chord — that is a conflict
        // `RegisterEventHotKey` reports at launch, and it would ship broken.
        let chords = HotkeyBinding.defaults.map { "\($0.modifiers.rawValue)-\($0.keyCode ?? 0)" }
        #expect(Set(chords).count == chords.count)
    }

    /// Removing an enum case from a persisted type is the same class of hazard as
    /// adding a field: every config naming a dropped action would fail to decode,
    /// and a failed decode quarantines the file — taking every saved per-space
    /// layout with it. This is the guard for that.
    @Test("a config naming hotkey actions this build has dropped still loads")
    func decodesConfigWithRetiredHotkeyActions() throws {
        let directory = temporaryDirectory()
        let legacy = """
        {
          "schemaVersion": 1,
          "spaces": [
            {
              "displayUUID": "DISPLAY-UUID",
              "spaceUUID": "SPACE-UUID",
              "settings": { "mode": "tabbed", "columnCount": 3, "fractions": [], "columns": [[], [], []] }
            }
          ],
          "excludedBundleIDs": ["com.example.app"],
          "metrics": { "tabBarHeight": 30 },
          "hotkeys": [
            { "action": { "nextSpace": {} }, "keyCode": 124, "modifiers": { "rawValue": 6144 } },
            { "action": { "switchToSpace": { "_0": 3 } }, "keyCode": 20, "modifiers": { "rawValue": 6144 } },
            { "action": { "cycleTabForward": {} }, "keyCode": 48, "modifiers": { "rawValue": 6144 } }
          ],
          "dryRun": false,
          "adoptNewWindows": true
        }
        """
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("config.json"))

        let store = ConfigStore(directory: directory)
        #expect(store.lastLoadWarning == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.invalid.json").path))
        // The layout survives, which is the whole point.
        #expect(store.configuration.settings(for: key).mode == .tabbed)
        #expect(store.configuration.settings(for: key).topLevelColumnCount == 3)
        #expect(store.configuration.metrics.tabBarHeight == 30)
        // Every retired binding is dropped and the current actions come back with
        // their defaults.
        #expect(store.configuration.hotkeys == HotkeyBinding.defaults)
    }

    /// The same hazard one build later, and the direct guard for retiring
    /// `moveWindowToSpaceLeft`/`Right` in favour of the action palette. This config
    /// is what the *previous* build wrote: schema 3, bare-string action names, and a
    /// real per-space layout that a quarantine would destroy.
    @Test("a config from the build before the action palette keeps its layout")
    func decodesConfigWithRetiredDesktopMoveActions() throws {
        let directory = temporaryDirectory()
        let previous = """
        {
          "schemaVersion": 3,
          "spaces": [
            {
              "displayUUID": "DISPLAY-UUID",
              "spaceUUID": "SPACE-UUID",
              "settings": {
                "mode": "tabbed",
                "layout": {
                  "id": "split",
                  "axis": "horizontal",
                  "fractions": [0.6, 0.4],
                  "children": [
                    { "id": "pane-a", "windows": [{ "bundleID": "com.firefox", "titleHint": "Docs" }] },
                    { "id": "pane-b", "windows": [] }
                  ]
                }
              }
            }
          ],
          "excludedBundleIDs": [],
          "metrics": { "tabBarHeight": 28 },
          "hotkeys": [
            { "action": "focusTabLeft", "keyCode": 123, "modifiers": { "rawValue": 6144 } },
            { "action": "moveWindowToSpaceLeft", "keyCode": 123, "modifiers": { "rawValue": 6400 } },
            { "action": "moveWindowToSpaceRight", "keyCode": 124, "modifiers": { "rawValue": 6400 } }
          ],
          "dryRun": false
        }
        """
        try Data(previous.utf8).write(to: directory.appendingPathComponent("config.json"))

        let store = ConfigStore(directory: directory)
        #expect(store.lastLoadWarning == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.invalid.json").path))
        // The layout is what a quarantine would have destroyed.
        let settings = store.configuration.settings(for: key)
        #expect(settings.mode == .tabbed)
        let tree = try #require(settings.layout?.paneTree())
        #expect(tree.leafIDs == [PaneID("pane-a"), PaneID("pane-b")])
        #expect(settings.layout?.windowsByPane()[PaneID("pane-a")]?.first?.bundleID == "com.firefox")
        // The two retired bindings are gone, the user's own is untouched, and the
        // palette arrives on its default — the unconditional pass at the end of
        // `migrate`, which is why retiring an action needs no schema bump.
        #expect(store.configuration.hotkeys.count == HotkeyAction.allCases.count)
        #expect(store.configuration.hotkeys.first { $0.action == .focusTabLeft }?.keyCode == KeyCode.leftArrow)
        #expect(store.configuration.hotkeys.first { $0.action == .showActionPalette }
            == HotkeyBinding.default(for: .showActionPalette))
    }

    /// A cleared shortcut is `keyCode == nil`, which must be distinguishable from
    /// "never configured" — otherwise `migrate` hands the default back and the
    /// shortcut the user turned off returns on the next launch.
    /// Asserted for the palette as well as a directional action, because the palette
    /// is the newest entry in `allCases` and therefore the one the refill pass at the
    /// end of `migrate` would reach for first.
    @Test("a cleared shortcut survives a round trip and is not refilled", arguments: [HotkeyAction.focusTabLeft, .showActionPalette])
    func clearedShortcutStaysCleared(action: HotkeyAction) {
        let directory = temporaryDirectory()
        let store = ConfigStore(directory: directory)
        store.mutate { configuration in
            let index = configuration.hotkeys.firstIndex { $0.action == action }!
            configuration.hotkeys[index] = HotkeyBinding(action: action, keyCode: nil, modifiers: [])
        }

        let reloaded = ConfigStore(directory: directory)
        let binding = reloaded.configuration.hotkeys.first { $0.action == action }
        #expect(binding?.keyCode == nil)
        #expect(binding?.isCleared == true)
        #expect(binding?.shortcutLabel == "—")
        // Still exactly one entry per action — migration added nothing.
        #expect(reloaded.configuration.hotkeys.count == HotkeyAction.allCases.count)

        var configuration = reloaded.configuration
        ConfigStore.migrate(&configuration)
        #expect(configuration.hotkeys.first { $0.action == action }?.keyCode == nil)
    }

    @Test("pruning forgets untouched native spaces but keeps configured ones")
    func pruning() {
        var configuration = Configuration()
        let untouched = SpaceKey(displayUUID: "d", spaceUUID: "native")
        let configured = SpaceKey(displayUUID: "d", spaceUUID: "tabbed")
        configuration.setSettings(SpaceSettings(), for: untouched)
        configuration.updateSettings(for: configured) { $0.mode = .tabbed }
        configuration.pruneUnconfigured()
        #expect(configuration.spaces.map(\.key) == [configured])
    }

    @Test("hotkey bindings round-trip, and every action has exactly one default")
    func hotkeyCoding() throws {
        let bindings = HotkeyBinding.defaults
        let data = try JSONEncoder().encode(bindings)
        let decoded = try JSONDecoder().decode([HotkeyBinding].self, from: data)
        #expect(decoded == bindings)
        #expect(Set(bindings.map(\.action)) == Set(HotkeyAction.allCases))
        // No two default bindings may share a chord, or one would never fire.
        let chords = bindings.map { "\($0.keyCode ?? 0)-\($0.modifiers.rawValue)" }
        #expect(Set(chords).count == chords.count)
    }

    @Test("shortcut labels render as macOS symbols, and a recorded label wins")
    func shortcutLabels() {
        #expect(HotkeyBinding.default(for: .focusTabRight).shortcutLabel == "⌃⌥→")
        #expect(HotkeyBinding.default(for: .spaceLeft).shortcutLabel == "⌃←")
        #expect(HotkeyBinding.default(for: .moveWindowRight).shortcutLabel == "⌃⌥⇧→")
        #expect(HotkeyBinding.default(for: .showActionPalette).shortcutLabel == "⌃⌥⇧⌘T")
        // The static table is a US-layout fallback; a label captured while
        // recording is what makes any other layout correct.
        let recorded = HotkeyBinding(action: .focusTabLeft, keyCode: 12, modifiers: .base, keyLabel: "A")
        #expect(recorded.shortcutLabel == "⌃⌥A")
        #expect(HotkeyBinding(action: .focusTabLeft, keyCode: 12, modifiers: .base).shortcutLabel == "⌃⌥Q")
    }
}
