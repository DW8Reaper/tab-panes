// swift-tools-version: 6.2
import PackageDescription

/// The app and StackSpike are AppKit programs whose every callback — AX observers, the
/// event tap, Carbon hotkeys, timers — is delivered on the main run loop. So they are
/// main-actor by default (SE-0466) and opt *out* where something really runs
/// elsewhere, instead of opting in at every type. The two libraries stay nonisolated:
/// TabPanesCore is pure value types, TabPanesPlatform thin wrappers over thread-agnostic C APIs.
let mainActorApp: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .defaultIsolation(MainActor.self),
    // An `async` function runs on its caller's actor unless it says otherwise, so
    // awaiting one from the main actor does not hop off it (SE-0461).
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    // A main-actor type's protocol conformances are main-actor too (SE-0470).
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "TabPanes",
    platforms: [.macOS(.v14)],
    targets: [
        // Pure, AppKit-free logic: layout geometry, window classification, config.
        // Everything here is unit-testable without a running desktop.
        .target(name: "TabPanesCore", swiftSettings: [.swiftLanguageMode(.v6)]),

        // Platform primitives shared by the app and StackSpike: Accessibility reads
        // and writes, dlsym'd private symbols, marked synthetic input. May import
        // AppKit; TabPanesCore may not. `package` access, not `public` — nothing here is
        // an API outside this repository.
        .target(
            name: "TabPanesPlatform",
            dependencies: ["TabPanesCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),

        // The menu-bar agent. Assembled into a .app bundle by scripts/build-app.sh.
        .executableTarget(
            name: "TabPanes",
            dependencies: ["TabPanesCore", "TabPanesPlatform"],
            swiftSettings: mainActorApp
        ),

        // Command-line diagnostic tool, never shipped in the .app: which resize
        // sequence an app accepts (`probe`), every window as AX reports it (`list`),
        // and whether same-frame stacking holds up (`stack`). Measures with the
        // app's own AX layer, so what it reports is what the app would see.
        .executableTarget(
            name: "StackSpike",
            dependencies: ["TabPanesCore", "TabPanesPlatform"],
            swiftSettings: mainActorApp
        ),

        .testTarget(
            name: "TabPanesCoreTests",
            dependencies: ["TabPanesCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
