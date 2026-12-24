import Foundation
import CoreGraphics
import Testing
@testable import TabPanesCore

/// Fixtures recorded from real apps via `stack-spike list`.
private func window(
    _ id: WindowID = 1,
    bundle: String = "org.mozilla.firefox",
    subrole: String = "AXStandardWindow",
    layer: Int = 0,
    resizable: Bool = true,
    fullscreen: Bool = false,
    minimized: Bool = false,
    size: CGSize = CGSize(width: 1200, height: 800),
    fullScreenButton: Bool = true,
    canMinimize: Bool = true
) -> WindowSnapshot {
    WindowSnapshot(
        windowID: id,
        bundleID: bundle,
        subrole: subrole,
        layer: layer,
        frame: CGRect(origin: .zero, size: size),
        isResizable: resizable,
        isFullscreen: fullscreen,
        isMinimized: minimized,
        hasFullScreenButton: fullScreenButton,
        canMinimize: canMinimize
    )
}

@Suite("WindowClassifier")
struct ClassifierTests {
    let classifier = WindowClassifier()

    @Test("a plain resizable document window is tab-eligible")
    func standardWindow() {
        #expect(classifier.classify(window()).isTabEligible)
    }

    @Test("dialogs, sheets and floating panels always float")
    func nonStandardSubroles() {
        for subrole in ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSheet", "AXUnknown", ""] {
            let classification = classifier.classify(window(subrole: subrole))
            #expect(!classification.isTabEligible, "expected \(subrole) to float")
            #expect(classification.floatReason == .nonStandardSubrole(subrole))
        }
    }

    @Test("non-zero window layers float")
    func nonZeroLayer() {
        // Status items, popovers and tear-off palettes live above layer 0.
        #expect(classifier.classify(window(layer: 3)).floatReason == .nonZeroLayer(3))
    }

    @Test("fixed-size windows float because they cannot be framed")
    func notResizable() {
        #expect(classifier.classify(window(resizable: false)).floatReason == .notResizable)
    }

    @Test("fullscreen and minimized windows are left alone")
    func fullscreenAndMinimized() {
        #expect(classifier.classify(window(fullscreen: true)).floatReason == .fullscreen)
        #expect(classifier.classify(window(minimized: true)).floatReason == .minimized)
    }

    @Test("degenerate helper windows are ignored")
    func degenerateSize() {
        let tiny = CGSize(width: 1, height: 1)
        #expect(classifier.classify(window(size: tiny)).floatReason == .degenerateSize(tiny))
    }

    @Test("the exclusion list wins over every other property")
    func exclusionList() {
        let excluding = WindowClassifier(excludedBundleIDs: ["com.jetbrains.intellij"])
        let intellij = window(bundle: "com.jetbrains.intellij")
        #expect(classifier.classify(intellij).isTabEligible)
        #expect(excluding.classify(intellij).floatReason == .excludedApp("com.jetbrains.intellij"))
    }

    @Test("exclusion is checked before minimized so the reason stays informative")
    func exclusionPrecedence() {
        let excluding = WindowClassifier(excludedBundleIDs: ["com.apple.Safari"])
        let minimizedSafari = window(bundle: "com.apple.Safari", minimized: true)
        #expect(excluding.classify(minimizedSafari).floatReason == .excludedApp("com.apple.Safari"))
    }

    @Test("the floating menu lists each app with a real untabbed window once")
    func floatingApps() {
        let classifier = WindowClassifier(excludedBundleIDs: ["settings", "launcher"], ownPID: 4242)
        func named(_ name: String, _ window: WindowSnapshot) -> WindowSnapshot {
            var window = window
            window.appName = name
            return window
        }
        let apps = classifier.floatingApps(in: [
            named("System Settings", window(1, bundle: "settings", resizable: false)),
            named("System Settings", window(2, bundle: "settings", subrole: "AXDialog")),
            // Floating for what they are, not because the user listed them.
            named("Installer", window(3, bundle: "installer", resizable: false)),
            named("System Information", window(9, bundle: "info", fullScreenButton: false, canMinimize: false)),
            // Dragged out of its pane.
            named("Firefox", window(10)),
            // A launcher's panel, a helper window, and ones that are not on the desktop.
            named("Launcher", window(4, bundle: "launcher", layer: 8)),
            named("Launcher", window(5, bundle: "launcher", subrole: "AXUnknown")),
            named("Launcher", window(6, bundle: "launcher", size: CGSize(width: 1, height: 1))),
            named("Away", window(7, bundle: "away", minimized: true)),
            named("Away", window(8, bundle: "away", fullscreen: true)),
        ])
        #expect(apps.map(\.name) == ["Firefox", "Installer", "System Information", "System Settings"])

        var ours = window(11, bundle: "ours")
        ours.pid = 4242
        #expect(classifier.floatingApps(in: [ours]).isEmpty)

        // Two helpers with no bundle id are two apps.
        var first = window(12, bundle: ""), second = window(13, bundle: "")
        first.pid = 7
        second.pid = 8
        #expect(classifier.floatingApps(in: [first, second]).count == 2)
    }

    @Test("with the setting on, exactly the listed floating windows get a floating tab")
    func floatingTabs() {
        let on = WindowClassifier(excludedBundleIDs: ["settings"], tabsFloatingWindows: true)
        #expect(on.getsFloatingTab(window(1, bundle: "settings")))
        #expect(on.getsFloatingTab(window(2, subrole: "AXDialog")))
        #expect(on.getsFloatingTab(window(3, resizable: false)))
        // A window we frame has an ordinary tab; a panel or a minimized one has none.
        #expect(!on.getsFloatingTab(window(4)))
        #expect(!on.getsFloatingTab(window(5, layer: 8)))
        #expect(!on.getsFloatingTab(window(6, resizable: false, minimized: true)))
        #expect(!WindowClassifier().getsFloatingTab(window(7, subrole: "AXDialog")))
    }

    @Test("this app's own windows float, whatever they look like")
    func ownWindows() {
        var ours = window()
        ours.pid = 4242
        #expect(WindowClassifier(ownPID: 4242).classify(ours).floatReason == .ownWindow)
        #expect(WindowClassifier(ownPID: 99).classify(ours).isTabEligible)
    }

    @Test("the configured classifier knows which process it runs in")
    func configuredOwnPID() {
        var ours = window()
        ours.pid = ProcessInfo.processInfo.processIdentifier
        #expect(Configuration().classifier.classify(ours).floatReason == .ownWindow)
    }

    @Test("default exclusions cover system UI that must never be tabbed")
    func defaultExclusions() {
        let configured = Configuration().classifier
        let settings = window(bundle: "com.apple.systempreferences")
        #expect(!configured.classify(settings).isTabEligible)
    }

    /// From the Inspector's `ax:` lines, 2026-12-05: IntelliJ's Run/Debug Configurations
    /// dialog reported `AXStandardWindow` with `buttons=close,min-,zoom`.
    @Test("a 'standard' window with a dialog's title bar floats")
    func dialogClaimingStandard() {
        let dialog = window(bundle: "com.jetbrains.intellij", fullScreenButton: false, canMinimize: false)
        #expect(classifier.classify(dialog).floatReason == .dialogTitleBar)
    }

    @Test("a document window blocked by a modal dialog stays tabbable")
    func blockedDocumentWindow() {
        // `buttons=close-,min-,zoom-,full-`: everything disabled, the fullscreen button
        // still there.
        let blocked = window(bundle: "com.jetbrains.intellij", fullScreenButton: true, canMinimize: false)
        #expect(classifier.classify(blocked).isTabEligible)
    }

    @Test("a utility window without a fullscreen button but that minimizes stays tabbable")
    func utilityWindow() {
        // System Settings and our own Inspector: `buttons=close,min,zoom`.
        let utility = window(bundle: "com.example.utility", fullScreenButton: false, canMinimize: true)
        #expect(classifier.classify(utility).isTabEligible)
    }

    @Test("a pane member keeps its tab through shape changes a modal dialog can cause, not through real ones")
    func membershipHold() {
        let classifier = WindowClassifier(ownPID: 1)
        for reason: FloatReason in [.nonStandardSubrole("AXDialog"), .dialogTitleBar, .notResizable] {
            #expect(classifier.keepsMembership(.floating(reason), appShowsAnotherWindow: true))
        }
        for reason: FloatReason in [.minimized, .fullscreen, .nonZeroLayer(3), .excludedApp("x"),
                                    .degenerateSize(.zero), .ownWindow] {
            #expect(!classifier.keepsMembership(.floating(reason), appShowsAnotherWindow: true))
        }
        #expect(classifier.keepsMembership(.tabEligible, appShowsAnotherWindow: false))
    }

    @Test("the hold needs a window that could be blocking: with none, a shape change floats the member")
    func membershipHoldNeedsABlocker() {
        let classifier = WindowClassifier(ownPID: 1)
        for reason: FloatReason in [.nonStandardSubrole("AXDialog"), .dialogTitleBar, .notResizable] {
            #expect(!classifier.keepsMembership(.floating(reason), appShowsAnotherWindow: false))
        }
    }
}
