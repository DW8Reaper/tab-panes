import AppKit
import TabPanesCore
import TabPanesPlatform

/// Watches mouse drags so a window can be dropped into a column.
///
/// The tap is **listen-only** and always returns its event untouched: this app
/// must never be able to swallow a click. Accessibility permission already
/// covers it, so no extra prompt appears.
///
/// A press-and-drag inside a window is not enough to mean "the user is moving
/// this window" — it could be a text selection. So a drag is only reported once
/// the window's own frame has actually changed, which is the same correlation
/// the AX move notification would give us, read directly.
final class DragMonitor {
    /// Resolves the window under a point (injected so this stays testable and
    /// does not reach into the registry directly).
    var windowLocator: ((CGPoint) -> WindowID?)?
    /// Whether a window may be dropped into a column at all.
    var isDraggable: ((WindowID) -> Bool)?
    /// Current AX frame of a window, for detecting that it really moved.
    var frameProvider: ((WindowID) -> CGRect?)?

    var onDragBegan: ((WindowID, CGPoint) -> Void)?
    var onDragMoved: ((WindowID, CGPoint) -> Void)?
    var onDragEnded: ((WindowID, CGPoint) -> Void)?

    private(set) var isRunning = false

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private var candidate: WindowID?
    private var candidateFrame: CGRect?
    private var pressLocation: CGPoint?
    private var draggingWindow: WindowID?
    private var lastMoveReport = Date.distantPast

    /// Movement required before we even consider it a drag.
    private let dragThreshold: CGFloat = 6
    /// Cap on how often drop-zone highlighting is recomputed.
    private let moveReportInterval: TimeInterval = 1.0 / 30.0

    func start() {
        guard tap == nil else { return }
        let mask: CGEventMask =
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue)

        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<DragMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                // The tap's source is on the main run loop; asserted, since a C callback
                // carries no isolation of its own.
                MainActor.assumeIsolated { monitor.handle(type: type, event: event) }
                // Never consume: the event continues to its real destination.
                return Unmanaged.passUnretained(event)
            },
            userInfo: context
        ) else {
            appLog(Log.platform, "platform", "could not create mouse event tap — drag-to-column disabled")
            return
        }

        self.tap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        isRunning = true
        appLog(Log.platform, "platform", "drag monitor started")
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        runLoopSource = nil
        tap = nil
        isRunning = false
        reset()
    }

    isolated deinit { stop() }

    private func handle(type: CGEventType, event: CGEvent) {
        // Our own synthetic drag, posted by `WindowSpaceMover` to carry a window to
        // another desktop. It looks identical to the user dragging a window, so
        // without this the overlays would come up and mouse-up would be committed
        // as a drop into whatever column the pointer happened to be over.
        guard !SyntheticInput.isOurs(event) else { return }
        // Event locations are already in AX coordinates (top-left origin).
        let location = event.location

        switch type {
        case .leftMouseDown:
            pressLocation = location
            candidate = windowLocator?(location)
            candidateFrame = candidate.flatMap { frameProvider?($0) }

        case .leftMouseDragged:
            if let dragging = draggingWindow {
                guard Date().timeIntervalSince(lastMoveReport) >= moveReportInterval else { return }
                lastMoveReport = Date()
                onDragMoved?(dragging, location)
                return
            }
            guard let candidate, let pressLocation, let candidateFrame,
                  isDraggable?(candidate) ?? false else { return }
            guard hypot(location.x - pressLocation.x, location.y - pressLocation.y) >= dragThreshold else { return }
            // Only a window whose own frame has moved counts as a window drag —
            // this is what distinguishes it from selecting text or dragging a
            // scrollbar inside the window.
            guard let now = frameProvider?(candidate), now.origin != candidateFrame.origin else { return }
            draggingWindow = candidate
            onDragBegan?(candidate, location)

        case .leftMouseUp:
            if let dragging = draggingWindow {
                onDragEnded?(dragging, location)
            }
            reset()

        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The system disables slow taps. Ours is listen-only and cheap, but
            // re-enable defensively rather than silently losing drag support.
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
                appLog(Log.platform, "platform", "mouse tap was disabled by the system — re-enabled")
            }

        default:
            break
        }
    }

    private func reset() {
        candidate = nil
        candidateFrame = nil
        pressLocation = nil
        draggingWindow = nil
    }
}
