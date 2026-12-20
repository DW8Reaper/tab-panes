import Foundation

/// One restartable delayed action: scheduling again replaces what was pending, so a
/// burst of triggers costs one action at the end rather than one apiece.
///
/// This is the "invalidate, then schedule" pair that was written out by hand for
/// every settle, coalesce and persist delay in the app. It is a `Task` on the main
/// actor rather than a `Timer`: a timer's block is `@Sendable` and runs nonisolated,
/// so under Swift 6 it cannot touch the main-actor state every one of these actions
/// exists to change. The task inherits the main actor, so the action runs there with
/// the compiler's agreement rather than by run-loop convention.
@MainActor
public final class Debouncer {
    private var task: Task<Void, Never>?

    public init() {}

    public var isPending: Bool { task != nil }

    /// Replaces anything pending. `tolerance` lets the system batch wakeups for a delay
    /// nobody is watching.
    public func schedule(
        after interval: TimeInterval,
        tolerance: TimeInterval = 0,
        _ action: @escaping @MainActor () -> Void
    ) {
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(interval), tolerance: .seconds(tolerance))
            // Cancelled, or the owner is gone: either way the action is not wanted.
            // The second is what `Timer.invalidate()` in a `deinit` used to promise.
            guard let self, !Task.isCancelled else { return }
            // Cleared before the action runs, so an action that reschedules — the
            // frame-verification loop does — is not undone afterwards.
            task = nil
            action()
        }
    }

    public func cancel() {
        task?.cancel()
        task = nil
    }
}

/// A `Debouncer` per key, for delays that run independently per space.
@MainActor
public final class KeyedDebouncer<Key: Hashable> {
    private var debouncers: [Key: Debouncer] = [:]

    public init() {}

    public func isPending(_ key: Key) -> Bool { debouncers[key]?.isPending ?? false }

    public func schedule(_ key: Key, after interval: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        let debouncer = debouncers[key] ?? Debouncer()
        debouncers[key] = debouncer
        debouncer.schedule(after: interval, action)
    }

    public func cancel(_ key: Key) {
        debouncers.removeValue(forKey: key)?.cancel()
    }

    public func cancel(where shouldCancel: (Key) -> Bool) {
        for key in debouncers.keys where shouldCancel(key) { cancel(key) }
    }

    public func cancelAll() {
        debouncers.values.forEach { $0.cancel() }
        debouncers.removeAll()
    }
}

/// Something done every `interval` until stopped — a poll. The repeating counterpart
/// of `Debouncer`, on the main actor for the same reason.
@MainActor
public final class RepeatingTask {
    private var task: Task<Void, Never>?

    public init() {}

    public var isRunning: Bool { task != nil }

    /// Replaces a running poll. `tick` returns whether to keep going, so a poll that
    /// is waiting *for* something stops itself the moment it arrives.
    public func start(
        every interval: TimeInterval,
        tolerance: TimeInterval = 0,
        _ tick: @escaping @MainActor () -> Bool
    ) {
        task?.cancel()
        task = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(interval), tolerance: .seconds(tolerance))
                guard let self, !Task.isCancelled else { return }
                if !tick() {
                    self.task = nil
                    return
                }
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }
}
