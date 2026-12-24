import AppKit
import ApplicationServices
import TabPanesCore
import TabPanesPlatform

final class TrackedWindow {
    let element: AXUIElement
    let windowID: WindowID
    let pid: pid_t
    var snapshot: WindowSnapshot

    init(element: AXUIElement, windowID: WindowID, pid: pid_t, snapshot: WindowSnapshot) {
        self.element = element
        self.windowID = windowID
        self.pid = pid
        self.snapshot = snapshot
    }
}

/// Live inventory of windows on the **current** space, with AX observers for
/// change notifications.
///
/// Only on-screen windows are tracked. `CGWindowListCopyWindowInfo` with
/// `.optionOnScreenOnly` lists exactly the windows on the active space (plus
/// all-spaces windows), which is the public way to answer "is this window
/// here?" without private APIs. It also means callers must only reconcile the
/// *active* space's column membership — windows on other spaces are absent, not
/// gone.
final class WindowRegistry {
    private(set) var windows: [WindowID: TrackedWindow] = [:]

    /// Coalesced "something changed, re-evaluate" signal.
    var onChange: (() -> Void)?
    /// A window the user (or an app) focused, so the model can follow.
    var onFocusChanged: ((WindowID) -> Void)?
    /// A window moved or was resized by someone other than us — the drag
    /// pipeline and layout repair both hang off this.
    var onUserMovedWindow: ((WindowID) -> Void)?
    /// A window renamed itself — an editor switching file or project, a terminal
    /// running a command. Only the tab labels care, so this is not `onChange`: a
    /// title is no reason to re-lay-out, and some apps retitle many times a second.
    var onTitleChanged: ((WindowID) -> Void)?

    private var observers: [pid_t: AppObserver] = [:]
    /// AX move/resize notifications we caused ourselves, ignored to avoid
    /// feedback loops between placement and the registry.
    private var suppressedUntil: [pid_t: Date] = [:]
    private let coalesce = Debouncer()
    private let safetyNet = RepeatingTask()

    init() {}

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(appLaunched), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appTerminated), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        // Cmd-Tab reaches the model through nothing else. AX focus notifications
        // are per-application, so switching *between* apps is invisible without
        // this — which is why the tab bar used to keep highlighting the window the
        // user had just switched away from.
        center.addObserver(self, selector: #selector(appActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        refresh(fullSnapshot: true)
        // Safety net: AX notifications are best-effort and some apps drop them.
        // This only compares the cheap on-screen id set and does real work when
        // it actually differs, so it costs effectively nothing when idle.
        safetyNet.start(every: 2.0, tolerance: 1.0) { [weak self] in
            self?.safetyNetCheck()
            return true
        }
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        safetyNet.stop()
        coalesce.cancel()
        observers.values.forEach { $0.tearDown() }
        observers.removeAll()
    }

    isolated deinit { stop() }

    // MARK: - Suppression

    /// Ignore this app's own move/resize notifications for a moment because we
    /// are the ones moving it.
    func suppress(pid: pid_t, for duration: TimeInterval = 0.4) {
        suppressedUntil[pid] = Date().addingTimeInterval(duration)
    }

    private func isSuppressed(_ pid: pid_t) -> Bool {
        guard let until = suppressedUntil[pid] else { return false }
        if until < Date() {
            suppressedUntil.removeValue(forKey: pid)
            return false
        }
        return true
    }

    // MARK: - Inventory

    /// Front-to-back z-order of normal windows, used to verify raises.
    func zOrder() -> [WindowID] {
        userWindows().map(\.windowID)
    }

    /// The on-screen normal-level windows **of other apps**, front to back. Our headers
    /// and dividers are normal-level windows too (see `PanelLevel`), and everything
    /// asking "which window is in front", "which window is under the pointer" or "did
    /// a window appear" means the user's.
    private func userWindows() -> [OnScreenWindow] {
        OnScreenWindows.normal().filter { $0.pid != Self.ownPID }
    }

    private static let ownPID = ProcessInfo.processInfo.processIdentifier

    func refresh(fullSnapshot: Bool = true) {
        let onScreen = OnScreenWindows.all()
        let liveIDs = Set(onScreen.map(\.windowID))

        // Drop windows that are gone (closed, minimized, or on another space).
        for windowID in windows.keys where !liveIDs.contains(windowID) {
            windows.removeValue(forKey: windowID)
        }

        // Make sure every app with on-screen windows is observed.
        for pid in Set(onScreen.map(\.pid)) {
            ensureObserver(for: pid)
        }

        var elementsByPID: [pid_t: [WindowID: AXUIElement]] = [:]
        for entry in onScreen {
            if let tracked = windows[entry.windowID] {
                if fullSnapshot {
                    tracked.snapshot = makeSnapshot(element: tracked.element, base: entry, pid: entry.pid)
                }
                continue
            }
            // Unknown window: enumerate this app's AX windows once to find its element.
            if elementsByPID[entry.pid] == nil {
                elementsByPID[entry.pid] = Dictionary(
                    AXBridge.windows(ofApplication: entry.pid).map { ($0.windowID, $0.element) },
                    uniquingKeysWith: { first, _ in first }
                )
            }
            guard let element = elementsByPID[entry.pid]?[entry.windowID] else { continue }
            let tracked = TrackedWindow(
                element: element,
                windowID: entry.windowID,
                pid: entry.pid,
                snapshot: makeSnapshot(element: element, base: entry, pid: entry.pid)
            )
            windows[entry.windowID] = tracked
            observers[entry.pid]?.observe(window: element, windowID: entry.windowID)
        }
    }

    /// Re-read one window's attributes after a move, resize or rename.
    func refreshSnapshot(of windowID: WindowID) {
        guard let tracked = windows[windowID] else { return }
        let onScreen = OnScreenWindows.all().first { $0.windowID == windowID }
        tracked.snapshot = makeSnapshot(
            element: tracked.element,
            base: onScreen ?? OnScreenWindow(
                windowID: windowID,
                pid: tracked.pid,
                bounds: tracked.snapshot.frame,
                layer: tracked.snapshot.layer
            ),
            pid: tracked.pid
        )
    }

    private func makeSnapshot(
        element: AXUIElement,
        base: OnScreenWindow,
        pid: pid_t
    ) -> WindowSnapshot {
        let app = NSRunningApplication(processIdentifier: pid)
        let subrole = AXBridge.string(element, kAXSubroleAttribute as String) ?? ""
        // Only a window claiming to be standard needs its title bar read: that is the
        // only case the classifier consults it in, and it is two AX reads per window
        // per refresh.
        let buttons = subrole == WindowClassifier.standardWindowSubrole ? AXBridge.titleBarButtons(of: element) : nil
        return WindowSnapshot(
            windowID: base.windowID,
            pid: pid,
            bundleID: app?.bundleIdentifier ?? "",
            appName: app?.localizedName ?? "pid \(pid)",
            // Titles come from AX, never kCGWindowName — that is what keeps this
            // app off the Screen Recording permission.
            title: AXBridge.string(element, kAXTitleAttribute as String) ?? "",
            role: AXBridge.string(element, kAXRoleAttribute as String) ?? "",
            subrole: subrole,
            layer: base.layer,
            frame: AXBridge.frame(of: element) ?? base.bounds,
            isResizable: AXBridge.isSettable(element, kAXSizeAttribute as String),
            isFullscreen: AXBridge.bool(element, "AXFullScreen") ?? false,
            isMinimized: AXBridge.bool(element, kAXMinimizedAttribute as String) ?? false,
            hasFullScreenButton: buttons?.hasFullScreen ?? true,
            canMinimize: buttons?.canMinimize ?? true
        )
    }

    /// Record a frame we just applied ourselves.
    ///
    /// Our own moves suppress the app's AX move notification, so without this the
    /// cached frame would stay at its pre-layout value — which would then mislead
    /// display assignment and drag hit-testing. Cheaper and more exact than
    /// re-reading the whole snapshot.
    func updateFrame(of windowID: WindowID, to frame: CGRect) {
        guard let tracked = windows[windowID], !frame.isNull else { return }
        tracked.snapshot.frame = frame
    }

    func snapshot(of windowID: WindowID) -> WindowSnapshot? { windows[windowID]?.snapshot }
    func element(of windowID: WindowID) -> AXUIElement? { windows[windowID]?.element }

    var allSnapshots: [WindowSnapshot] { windows.values.map(\.snapshot) }
    var snapshotsByID: [WindowID: WindowSnapshot] { windows.mapValues(\.snapshot) }

    /// The topmost normal window containing a point — how a drag is attributed
    /// to a window.
    func window(at pointAX: CGPoint) -> WindowID? {
        for entry in userWindows() {
            guard let tracked = windows[entry.windowID] else { continue }
            if tracked.snapshot.frame.contains(pointAX) { return entry.windowID }
        }
        return nil
    }

    // MARK: - Observers

    private func ensureObserver(for pid: pid_t) {
        // Not our own app: the headers and dividers are normal-level panels re-ordered
        // on every pass, and each one coming on screen arrived as "window created" and a
        // full refresh. Our windows are still inventoried by `refresh`; nothing of ours
        // needs following, since none of it is ever tabbed.
        guard pid != Self.ownPID,
              observers[pid] == nil,
              let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy != .prohibited else { return }
        guard let observer = AppObserver(pid: pid, registry: self) else { return }
        observers[pid] = observer
    }

    @objc private func appLaunched(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        // Apps rarely have windows the instant they launch.
        let pid = app.processIdentifier
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.5))
            self?.ensureObserver(for: pid)
            self?.refresh()
            self?.notifyChanged()
        }
    }

    @objc private func appTerminated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        observers.removeValue(forKey: pid)?.tearDown()
        for (windowID, tracked) in windows where tracked.pid == pid {
            windows.removeValue(forKey: windowID)
        }
        notifyChanged()
    }

    /// The user switched applications — with Cmd-Tab, the Dock, or a click.
    ///
    /// Routed through `onFocusChanged`, the same entry point tab clicks and AX
    /// focus notifications already use, so there is one way into the model rather
    /// than three that can disagree. The controller decides whether the window
    /// means anything to it.
    @objc private func appActivated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        // Our own status item and settings window must not disturb the highlight.
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        ensureObserver(for: pid)

        let appElement = AXBridge.applicationElement(pid: pid)
        // Some apps report only one of the two, and which one differs by toolkit.
        let focused = AXBridge.element(appElement, kAXFocusedWindowAttribute as String)
            ?? AXBridge.element(appElement, kAXMainWindowAttribute as String)
        guard let focused, let windowID = AXBridge.windowID(of: focused) else { return }
        if windows[windowID] == nil { refresh(fullSnapshot: false) }
        onFocusChanged?(windowID)
    }

    private func safetyNetCheck() {
        // Ours excluded on both sides: a header band or divider coming and going is not a
        // window appearing, and would otherwise cost a resync every time.
        let liveIDs = Set(userWindows().map(\.windowID))
        let trackedIDs = Set(windows.filter { $0.value.snapshot.isNormalLayer && $0.value.pid != Self.ownPID }.keys)
        guard liveIDs != trackedIDs else { return }
        appLog(Log.windows, "windows", "safety-net resync (\(liveIDs.count) on screen, \(trackedIDs.count) tracked)")
        refresh()
        notifyChanged()
    }

    /// Coalesce bursts of AX notifications into one model update, reading the window list
    /// once, at the end.
    ///
    /// At the end because the window server can still list a window when its app reports it
    /// closed. The list was read straight away until 2026-12-24, and a closed IntelliJ
    /// dialog then sometimes kept its tab until the safety net came round, 2 s later.
    func notifyChanged() {
        coalesce.schedule(after: 0.1) { [weak self] in
            self?.refresh(fullSnapshot: false)
            self?.onChange?()
        }
    }

    // MARK: - AX notification handling

    fileprivate func handle(notification: String, element: AXUIElement, pid: pid_t) {
        switch notification {
        case kAXWindowCreatedNotification:
            refresh(fullSnapshot: false)
            if let windowID = AXBridge.windowID(of: element) {
                observers[pid]?.observe(window: element, windowID: windowID)
                appLog(Log.windows, "windows", "window created \(WindowNaming.label(id: windowID, appName: snapshot(of: windowID)?.appName))")
            }
            notifyChanged()

        case kAXUIElementDestroyedNotification:
            // A destroyed element usually can no longer be queried; the resync finds it.
            if let windowID = AXBridge.windowID(of: element) {
                windows.removeValue(forKey: windowID)
            }
            notifyChanged()

        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            guard !isSuppressed(pid), let windowID = AXBridge.windowID(of: element) else { return }
            refreshSnapshot(of: windowID)
            onUserMovedWindow?(windowID)

        // Cycling an app's own windows with Cmd-` sends one or the other,
        // depending on the toolkit — some apps never send the focused variant.
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
            guard let windowID = AXBridge.windowID(of: element) else { return }
            if windows[windowID] == nil { refresh(fullSnapshot: false) }
            onFocusChanged?(windowID)

        // Without this a tab kept the title its window had when first seen: titles
        // were otherwise re-read only by a full snapshot, which no rename triggers.
        // VS Code retitling on every editor switch is how it showed. Only the title is
        // re-read — the window's other attributes have not changed.
        case kAXTitleChangedNotification:
            guard let windowID = AXBridge.windowID(of: element),
                  let tracked = windows[windowID],
                  let title = AXBridge.string(tracked.element, kAXTitleAttribute as String),
                  title != tracked.snapshot.title else { return }
            tracked.snapshot.title = title
            onTitleChanged?(windowID)

        default:
            notifyChanged()
        }
    }
}

/// One `AXObserver` per application. Application-level notifications catch new
/// and focused windows; per-window registrations are needed for move/resize,
/// which are not delivered from the application element.
private final class AppObserver {
    private let pid: pid_t
    private let observer: AXObserver
    private let appElement: AXUIElement
    private weak var registry: WindowRegistry?
    private var observedWindows: Set<WindowID> = []

    private static let applicationNotifications = [
        kAXWindowCreatedNotification as String,
        kAXFocusedWindowChangedNotification as String,
        kAXMainWindowChangedNotification as String,
    ]

    private static let windowNotifications = [
        kAXUIElementDestroyedNotification as String,
        kAXWindowMovedNotification as String,
        kAXWindowResizedNotification as String,
        kAXWindowMiniaturizedNotification as String,
        kAXWindowDeminiaturizedNotification as String,
        kAXTitleChangedNotification as String,
    ]

    init?(pid: pid_t, registry: WindowRegistry) {
        self.pid = pid
        self.registry = registry
        self.appElement = AXBridge.applicationElement(pid: pid)

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let box = Unmanaged<ObserverContext>.fromOpaque(refcon).takeUnretainedValue()
            // AX callbacks arrive on the run loop we registered with, i.e. main. Asserted
            // rather than assumed silently: a C callback carries no isolation of its own.
            MainActor.assumeIsolated {
                box.registry?.handle(notification: notification as String, element: element, pid: box.pid)
            }
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return nil }
        self.observer = observer

        let context = ObserverContext(registry: registry, pid: pid)
        self.context = context
        let refcon = Unmanaged.passUnretained(context).toOpaque()
        for notification in Self.applicationNotifications {
            AXObserverAddNotification(observer, appElement, notification as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    /// Held so the C callback's `refcon` stays valid for the observer's lifetime.
    private var context: ObserverContext!

    func observe(window element: AXUIElement, windowID: WindowID) {
        guard observedWindows.insert(windowID).inserted else { return }
        let refcon = Unmanaged.passUnretained(context).toOpaque()
        for notification in Self.windowNotifications {
            AXObserverAddNotification(observer, element, notification as CFString, refcon)
        }
    }

    func tearDown() {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        for notification in Self.applicationNotifications {
            AXObserverRemoveNotification(observer, appElement, notification as CFString)
        }
        observedWindows.removeAll()
    }
}

private final class ObserverContext {
    weak var registry: WindowRegistry?
    let pid: pid_t

    init(registry: WindowRegistry, pid: pid_t) {
        self.registry = registry
        self.pid = pid
    }
}
