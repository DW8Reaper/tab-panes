// Phase 0 validation spike.
//
// The whole design rests on one unproven hypothesis: that stacking several
// windows at the *identical* frame and switching between them by z-order alone
// keeps real apps (IntelliJ, Firefox, Electron) rendering correctly — unlike
// moving inactive windows offscreen, the usual way tabs are simulated.
//
// This tool:
//   1. resizes N windows to the same rect via the Accessibility API,
//   2. alternates raising them, measuring the latency until the raised window
//      actually reaches the front of the window-server z-order,
//   3. re-reads every frame afterwards to detect apps that move or resize
//      themselves in response to being raised (i.e. a re-layout).
//
// Blank/stale frames cannot be detected without Screen Recording permission,
// which this project deliberately does not request — so a human watches the
// screen while this runs. Everything else is measured.
//
// Usage:
//   stack-spike list
//   stack-spike stack <selector> <selector> [...] [options]
//   stack-spike probe <selector> [--rect x,y,w,h]
//
//   selector    "#<windowID>", or a substring of the app name / bundle id
//               (window titles are only consulted if nothing else matches)
//   --iterations N   switches per window (default 50)
//   --rect x,y,w,h   explicit target rect (default: centred half of main display)
//   --no-resize      skip framing; only exercise raising
//   --settle MS      pause between switches (default 120ms, ~human tab speed)
//
// `probe` answers a different question: when an app refuses the frame it is
// given, which resize sequence *does* it accept? It tries each known strategy
// against one window and restores it afterwards.

import AppKit
import ApplicationServices
import Darwin
import TabPanesCore
import TabPanesPlatform

/// Frames within a couple of points are the same frame for our purposes: apps
/// round, and Terminal quantises to whole character cells.
let frameTolerance: CGFloat = 2

// AX reads and writes come from TabPanesPlatform's `AXBridge` — the app's own layer, so
// what the spike measures is what the app would see.

// MARK: - Window inventory

struct SpikeWindow {
    let element: AXUIElement
    let windowID: CGWindowID
    let pid: pid_t
    let appName: String
    let bundleID: String
    let title: String
    let subrole: String
    let resizable: Bool
    let frame: CGRect
    /// macOS "maximized" state. A zoomed window commonly refuses AX resize until
    /// it is unzoomed — the prime suspect when an app will not take a frame.
    let zoomed: Bool
    let fullscreen: Bool

    var label: String { "\(appName) — \(title.isEmpty ? "(untitled)" : title)" }
}

func inventory() -> [SpikeWindow] {
    var result: [SpikeWindow] = []
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        guard let windows = AXBridge.copyAttribute(appElement, kAXWindowsAttribute as String) as? [AXUIElement] else { continue }
        for window in windows {
            guard let wid = AXBridge.windowID(of: window) else { continue }
            result.append(SpikeWindow(
                element: window,
                windowID: wid,
                pid: pid,
                appName: app.localizedName ?? "pid \(pid)",
                bundleID: app.bundleIdentifier ?? "-",
                title: AXBridge.string(window, kAXTitleAttribute as String) ?? "",
                subrole: AXBridge.string(window, kAXSubroleAttribute as String) ?? "(none)",
                resizable: AXBridge.isSettable(window, kAXSizeAttribute as String),
                frame: AXBridge.frame(of: window) ?? .null,
                zoomed: AXBridge.bool(window, "AXZoomed") ?? false,
                fullscreen: AXBridge.bool(window, "AXFullScreen") ?? false
            ))
        }
    }
    return result
}

/// Window-server z-order of normal windows, front to back.
func zOrder() -> [CGWindowID] {
    OnScreenWindows.normal().map(\.windowID)
}

// MARK: - Placement and raising

/// Size before position, then verify and retry once — some apps clamp to a
/// minimum size, which shifts the frame we just asked for.
func applyFrame(_ window: SpikeWindow, _ target: CGRect) -> CGRect? {
    for _ in 0..<2 {
        AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
        AXBridge.set(window.element, kAXPositionAttribute as String, target.origin)
        // Firefox (and other non-native toolkits) apply AX frame changes
        // asynchronously: reading straight back returns the *old* frame and makes
        // a perfectly cooperative app look like it refused. Let it settle.
        usleep(150_000)
        guard let actual = AXBridge.frame(of: window.element) else { return nil }
        if actual.isApproximatelyEqual(to: target, tolerance: frameTolerance) { return actual }
    }
    return AXBridge.frame(of: window.element)
}

/// Raise without moving anything: AX raise + main + app activation.
/// Returns milliseconds until the window actually reaches the front of the
/// z-order, or nil if it never did.
func raiseAndMeasure(_ window: SpikeWindow, among ids: Set<CGWindowID>, timeout: TimeInterval = 1.0) -> Double? {
    let start = DispatchTime.now()
    AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
    AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
    NSRunningApplication(processIdentifier: window.pid)?.activate()

    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        // Frontmost among the stack participants — other apps' windows above us
        // (menus, our own Terminal) are irrelevant to the stacking question.
        if let front = zOrder().first(where: { ids.contains($0) }), front == window.windowID {
            return Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        }
        usleep(2000)
    }
    return nil
}

// MARK: - Reporting

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let index = Int((Double(sorted.count - 1) * p).rounded())
    return sorted[index]
}

func format(_ value: Double) -> String { String(format: "%.1f", value) }

// MARK: - Commands

func requireAccessibility() {
    guard !AXIsProcessTrusted() else { return }
    FileHandle.standardError.write(Data("""
        error: Accessibility permission not granted for this process.

        Grant it to the app running this tool (Terminal, iTerm, …) in
        \(AccessibilityPane.current()), then re-run.

        """.utf8))
    // Prompt so the entry appears in the list even if it has never been added.
    AXBridge.requestTrust()
    exit(1)
}

func runList() {
    let windows = inventory()
    print("private symbol _AXUIElementGetWindow: \(AXBridge.canMapWindowIDs ? "resolved" : "MISSING")")
    print("\(windows.count) window(s)\n")
    print("  wid      subrole              resizable  state      frame                      app / title")
    for window in windows.sorted(by: { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }) {
        let frame = window.frame.isNull
            ? "-"
            : "\(Int(window.frame.minX)),\(Int(window.frame.minY)) \(Int(window.frame.width))x\(Int(window.frame.height))"
        var state: [String] = []
        if window.zoomed { state.append("zoomed") }
        if window.fullscreen { state.append("fullscreen") }
        print("  " + "#\(window.windowID)".padded(9)
            + " " + window.subrole.padded(20)
            + " " + (window.resizable ? "yes" : "no").padded(10)
            + " " + (state.isEmpty ? "-" : state.joined(separator: "+")).padded(10)
            + " " + frame.padded(26)
            + " " + window.label)
    }
}

func resolve(_ selector: String, in windows: [SpikeWindow]) -> SpikeWindow? {
    if selector.hasPrefix("#"), let wid = CGWindowID(selector.dropFirst()) {
        return windows.first { $0.windowID == wid }
    }
    let needle = selector.lowercased()

    // Match on app name and bundle id *before* falling back to titles. Matching
    // titles first is a trap: a terminal whose title happens to contain
    // "IntelliJ" — because it is showing this very command line — would win over
    // IntelliJ itself, and the test would silently measure the wrong app.
    let byApp = windows.filter {
        $0.appName.lowercased().contains(needle) || $0.bundleID.lowercased().contains(needle)
    }
    let candidates = byApp.isEmpty
        ? windows.filter { $0.title.lowercased().contains(needle) }
        : byApp
    if byApp.isEmpty, !candidates.isEmpty {
        print("note: '\(selector)' matched no app name; falling back to window titles")
    }

    // Prefer real document windows: dialogs and helper panels are exactly what
    // the app under test will refuse to tab anyway.
    let standard = candidates.filter { $0.subrole == "AXStandardWindow" }
    let pool = standard.isEmpty ? candidates : standard

    if pool.count > 1 {
        print("note: '\(selector)' matched \(pool.count) windows; using \(pool[0].label)")
        for window in pool.dropFirst() {
            print("        also matched #\(window.windowID) \(window.label)")
        }
        print("        pass \"#\(pool[0].windowID)\" to pick one exactly")
    }
    if let chosen = pool.first, chosen.subrole != "AXStandardWindow" {
        print("warning: #\(chosen.windowID) has subrole \(chosen.subrole) — this app would never tab it")
    }
    return pool.first
}

/// Works out *how* to resize a stubborn app.
///
/// When a window will not take the frame it is given, the useful question is not
/// "did it fail" but "which sequence does it accept". This tries each known
/// strategy against one window, restoring the original frame in between, and
/// reports what landed — that answer becomes the per-app quirk in `Placement`.
func runProbe(selector: String, rect: CGRect?) {
    let windows = inventory()
    guard let window = resolve(selector, in: windows) else {
        print("error: no window matched '\(selector)'. Run `stack-spike list`.")
        exit(1)
    }
    let target = rect ?? defaultTargetRect()
    let original = AXBridge.frame(of: window.element) ?? window.frame

    print("probing \(window.label)")
    print("  window          #\(window.windowID)  \(window.subrole)")
    print("  current frame   \(describe(original))")
    print("  target frame    \(describe(target))")
    print("  size settable   \(window.resizable ? "yes" : "NO — AX reports the size attribute is read-only")")
    print("  zoomed          \(window.zoomed)")
    print("  fullscreen      \(window.fullscreen)")
    if let screen = NSScreen.screens.first(where: { DisplayGeometryLite.axFrame(of: $0).intersects(original) }) {
        print("  on display      \(screen.localizedName) \(describe(DisplayGeometryLite.axFrame(of: screen)))")
    }
    print("")

    let strategies: [(name: String, apply: () -> Void)] = [
        ("size only", {
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
        }),
        ("position only", {
            AXBridge.set(window.element, kAXPositionAttribute as String, target.origin)
        }),
        ("size then position", {
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
            AXBridge.set(window.element, kAXPositionAttribute as String, target.origin)
        }),
        ("position then size", {
            AXBridge.set(window.element, kAXPositionAttribute as String, target.origin)
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
        }),
        ("size, position, size", {
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
            AXBridge.set(window.element, kAXPositionAttribute as String, target.origin)
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
        }),
        ("unzoom, then position then size", {
            AXBridge.set(window.element, "AXZoomed", false)
            usleep(200_000)
            AXBridge.set(window.element, kAXPositionAttribute as String, target.origin)
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
        }),
        ("position, size, settle, size again", {
            AXBridge.set(window.element, kAXPositionAttribute as String, target.origin)
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
            usleep(250_000)
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
        }),
        // The three below separate the two writes in *time*. Firefox applies each
        // one correctly on its own but appears to compute the second against state
        // from before the first landed, so back-to-back writes lose one of them.
        ("size, settle, position", {
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
            usleep(400_000)
            AXBridge.set(window.element, kAXPositionAttribute as String, target.origin)
        }),
        ("position, settle, size", {
            AXBridge.set(window.element, kAXPositionAttribute as String, target.origin)
            usleep(400_000)
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
        }),
        ("size, settle, position, settle, size", {
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
            usleep(400_000)
            AXBridge.set(window.element, kAXPositionAttribute as String, target.origin)
            usleep(400_000)
            AXBridge.set(window.element, kAXSizeAttribute as String, target.size)
        }),
    ]

    var winners: [String] = []
    for strategy in strategies {
        // Start each strategy from the original frame so results are independent.
        AXBridge.set(window.element, kAXPositionAttribute as String, original.origin)
        AXBridge.set(window.element, kAXSizeAttribute as String, original.size)
        usleep(250_000)

        strategy.apply()
        usleep(300_000)
        let achieved = AXBridge.frame(of: window.element) ?? .null
        let sizeOK = abs(achieved.width - target.width) <= 4 && abs(achieved.height - target.height) <= 4
        let positionOK = abs(achieved.minX - target.minX) <= 4 && abs(achieved.minY - target.minY) <= 4
        let exact = sizeOK && positionOK
        if exact { winners.append(strategy.name) }
        // Report the two attributes separately. A strategy that only sets one of
        // them cannot be blamed for the other, and "which half stuck" is exactly
        // the diagnostic signal here.
        print("  \(exact ? "✓" : (sizeOK || positionOK ? "~" : "✗")) \(strategy.name.padded(38)) \(describe(achieved))"
            + "   size \(sizeOK ? "✓" : "✗")  position \(positionOK ? "✓" : "✗")")
    }

    // Leave the window as we found it.
    AXBridge.set(window.element, kAXPositionAttribute as String, original.origin)
    AXBridge.set(window.element, kAXSizeAttribute as String, original.size)

    print("")
    if winners.isEmpty {
        print("  no strategy achieved the target — this app needs the exclusion list,")
        print("  or a column sized to what it will accept.")
    } else {
        print("  works: \(winners.joined(separator: ", "))")
    }
    print("  window restored to \(describe(AXBridge.frame(of: window.element) ?? .null))")
}

func describe(_ rect: CGRect) -> String {
    rect.isNull ? "(null)" : "\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))"
}

/// Minimal AppKit→AX coordinate flip. Kept local rather than shared: `DisplayGeometry`
/// lives with the app's display registry, and the spike needs only this one flip.
enum DisplayGeometryLite {
    static var flipHeight: CGFloat {
        NSScreen.screens.first { $0.frame.origin == .zero }?.frame.height ?? NSScreen.main?.frame.height ?? 0
    }

    static func axFrame(of screen: NSScreen) -> CGRect {
        CGRect(x: screen.frame.minX, y: flipHeight - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
    }

    static func axVisibleFrame(of screen: NSScreen) -> CGRect {
        CGRect(x: screen.visibleFrame.minX, y: flipHeight - screen.visibleFrame.maxY, width: screen.visibleFrame.width, height: screen.visibleFrame.height)
    }
}

func defaultTargetRect() -> CGRect {
    guard let screen = NSScreen.main else { return CGRect(x: 100, y: 100, width: 1200, height: 800) }
    let visible = DisplayGeometryLite.axVisibleFrame(of: screen)
    return CGRect(
        x: visible.minX + visible.width * 0.25,
        y: visible.minY + 20,
        width: visible.width * 0.5,
        height: visible.height * 0.8
    )
}

func runStack(selectors: [String], iterations: Int, rect: CGRect?, resize: Bool, settle: UInt32) {
    let windows = inventory()
    var participants: [SpikeWindow] = []
    for selector in selectors {
        guard let window = resolve(selector, in: windows) else {
            print("error: no window matched '\(selector)'. Run `stack-spike list`.")
            exit(1)
        }
        participants.append(window)
    }
    guard participants.count >= 2 else {
        print("error: need at least two windows to stack.")
        exit(1)
    }

    let target: CGRect = rect ?? defaultTargetRect()

    print("target rect: \(Int(target.minX)),\(Int(target.minY)) \(Int(target.width))x\(Int(target.height))")
    print("participants:")
    for window in participants { print("  #\(window.windowID)  \(window.subrole)  \(window.label)") }
    print("")

    var appliedFrames: [CGWindowID: CGRect] = [:]
    if resize {
        for window in participants {
            guard let actual = applyFrame(window, target) else {
                print("  ! #\(window.windowID) \(window.appName): frame could not be read back")
                continue
            }
            appliedFrames[window.windowID] = actual
            let exact = actual.isApproximatelyEqual(to: target, tolerance: frameTolerance)
            print("  \(exact ? "✓" : "~") #\(window.windowID) \(window.appName): "
                + "\(Int(actual.minX)),\(Int(actual.minY)) \(Int(actual.width))x\(Int(actual.height))"
                + (exact ? "" : "  (clamped — app would not take the exact rect)"))
        }
        print("")
    } else {
        for window in participants { appliedFrames[window.windowID] = AXBridge.frame(of: window.element) ?? .null }
    }

    // Did this run actually exercise the risky case? The hypothesis is about a
    // *fully covered* window still rendering when raised again — macOS only marks
    // a window occluded when none of it is visible. A participant that is not
    // fully contained inside another's rect never gets more than partially
    // covered, which is a much weaker test.
    var fullyCoveredAll = true
    print("occlusion coverage")
    for window in participants {
        let mine = appliedFrames[window.windowID] ?? window.frame
        let covering = participants
            .filter { $0.windowID != window.windowID }
            .filter { (appliedFrames[$0.windowID] ?? $0.frame).contains(mine) }
        if covering.isEmpty {
            fullyCoveredAll = false
            print("  ~ #\(window.windowID) \(window.appName): never fully covered — only partial occlusion tested")
        } else {
            print("  ✓ #\(window.windowID) \(window.appName): fully covered by "
                + covering.map { "#\($0.windowID) \($0.appName)" }.joined(separator: ", "))
        }
    }
    print("")

    let ids = Set(participants.map(\.windowID))
    var latencies: [Double] = []
    var failures = 0
    var drift: [CGWindowID: Int] = [:]

    print("switching \(iterations)× per window — watch the screen for blank frames, stale content or flicker")
    for iteration in 0..<iterations {
        for window in participants {
            if let ms = raiseAndMeasure(window, among: ids) {
                latencies.append(ms)
            } else {
                failures += 1
                print("  ! iteration \(iteration): #\(window.windowID) \(window.appName) never reached the front")
            }
            // Detect self-inflicted re-layout: the frame must not change on raise.
            if let expected = appliedFrames[window.windowID], !expected.isNull,
               let now = AXBridge.frame(of: window.element), !now.isApproximatelyEqual(to: expected, tolerance: frameTolerance) {
                drift[window.windowID, default: 0] += 1
                appliedFrames[window.windowID] = now
            }
            usleep(settle * 1000)
        }
        if (iteration + 1) % 10 == 0 {
            let recent = latencies.suffix(participants.count * 10).sorted()
            print("  \(iteration + 1)/\(iterations) switches — median \(format(percentile(recent, 0.5)))ms")
        }
    }

    let sorted = latencies.sorted()
    print("""

        results
          switches      \(latencies.count + failures) (\(failures) failed to reach front)
          min           \(format(sorted.first ?? 0))ms
          median        \(format(percentile(sorted, 0.5)))ms
          p95           \(format(percentile(sorted, 0.95)))ms
          max           \(format(sorted.last ?? 0))ms
        """)
    if drift.isEmpty {
        print("  frame drift   none — no window moved or resized itself on raise")
    } else {
        print("  frame drift   DETECTED:")
        for (wid, count) in drift {
            let name = participants.first { $0.windowID == wid }?.appName ?? "#\(wid)"
            print("                  \(name) (#\(wid)) changed its own frame \(count)× — needs a per-app quirk")
        }
    }
    let median = percentile(sorted, 0.5)
    let verdict = failures == 0 && median < 50 && drift.isEmpty
    print("\n  verdict       \(verdict ? "PASS" : "INVESTIGATE") (gate: 0 failures, median <50ms, no frame drift)")
    if !fullyCoveredAll {
        print("  caveat        not every participant was fully covered, so the")
        print("                fully-occluded path was only tested for some of them.")
        print("                Re-run with windows that all accept the same frame.")
    }
    print("                plus the human check: no blank/stale frames or flicker.")
}

private extension String {
    func padded(_ width: Int) -> String {
        count >= width ? self : self + String(repeating: " ", count: width - count)
    }
}

// MARK: - Entry point

var arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? "list"
if ["list", "stack", "probe"].contains(command) { arguments.removeFirst() }

var iterations = 50
var rect: CGRect?
var resize = true
var settle: UInt32 = 120
var selectors: [String] = []

var index = 0
while index < arguments.count {
    let argument = arguments[index]
    func next() -> String {
        index += 1
        guard index < arguments.count else {
            print("error: \(argument) needs a value"); exit(1)
        }
        return arguments[index]
    }
    switch argument {
    case "--iterations": iterations = Int(next()) ?? 50
    case "--settle": settle = UInt32(next()) ?? 120
    case "--no-resize": resize = false
    case "--rect":
        let parts = next().split(separator: ",").compactMap { Double($0) }
        guard parts.count == 4 else { print("error: --rect wants x,y,w,h"); exit(1) }
        rect = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    case "--help", "-h":
        print("""
            stack-spike list
            stack-spike stack <selector> <selector> [...] [--iterations N] [--rect x,y,w,h] [--no-resize] [--settle MS]
            stack-spike probe <selector> [--rect x,y,w,h]

            selector: "#<windowID>" or a substring of the app name / bundle id
                      (falls back to window titles only if nothing else matches)

            probe works out which resize sequence a stubborn app accepts, and
            restores the window afterwards.
            """)
        exit(0)
    default:
        if argument.hasPrefix("--") { print("error: unknown option \(argument)"); exit(1) }
        selectors.append(argument)
    }
    index += 1
}

requireAccessibility()

switch command {
case "stack": runStack(selectors: selectors, iterations: iterations, rect: rect, resize: resize, settle: settle)
case "probe":
    guard let selector = selectors.first else {
        print("error: probe needs a window selector, e.g. stack-spike probe Firefox")
        exit(1)
    }
    runProbe(selector: selector, rect: rect)
default: runList()
}
