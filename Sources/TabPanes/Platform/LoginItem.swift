import AppKit
import ServiceManagement
import TabPanesCore

/// Opening at login, through `SMAppService.mainApp` — the app itself as a login item, the
/// entry System Settings › General › Login Items shows and lets the user switch off.
///
/// **macOS is the only record of this setting.** Nothing is written to the config: the
/// user can turn it off in System Settings without us hearing about it, and a stored copy
/// would then disagree with the truth — or, re-applied on launch, overrule the user. So
/// every reader asks `state`, which asks the system.
enum LoginItem {
    enum State: Equatable {
        case on
        case off
        /// Registered, but the user has not allowed it in Login Items yet, so it will not
        /// launch. Counted as *wanted*: the checkbox stays ticked and says what is left.
        case needsApproval
        /// This copy cannot register — see `LoginItemEligibility`.
        case unavailable(reason: String)
    }

    static var state: State {
        if let reason = LoginItemEligibility.refusal(
            bundlePath: Bundle.main.bundlePath,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path
        ) {
            return .unavailable(reason: reason)
        }
        switch SMAppService.mainApp.status {
        case .enabled: return .on
        case .requiresApproval: return .needsApproval
        // **`.notFound` is "never registered", not "cannot be".** Read as unavailable it
        // disabled the checkbox for good on the installed copy (2026-12-06): `mainApp`
        // reports `.notFound` until the first `register()`, since macOS has no record of
        // the item yet. If this copy really cannot register, `register()` throws, and
        // that error is what the control shows.
        case .notRegistered, .notFound: return .off
        @unknown default: return .off
        }
    }

    /// Register or unregister, and log either way. Throws what ServiceManagement threw,
    /// so the caller can show it — the state it leaves is re-read from `state`, never
    /// assumed from the request.
    static func setEnabled(_ enabled: Bool) throws {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            appLog(Log.app, "app", "open at login \(enabled ? "on" : "off") → \(state)")
        } catch {
            appLog(Log.app, "app", "open at login \(enabled ? "on" : "off") FAILED: \(error.localizedDescription)")
            throw error
        }
    }

    static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// One line for Diagnostics.
    static var summary: String {
        switch state {
        case .on: "on"
        case .off: "off"
        case .needsApproval: "registered, waiting for approval in System Settings › Login Items"
        case .unavailable(let reason): "unavailable — \(reason)"
        }
    }
}
