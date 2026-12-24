import Foundation
import TabPanesCore

/// Asks GitHub, at launch, once a day and when the setting is turned on, whether there is a newer full release.
///
/// **The app's only network code.** It reports; it never downloads or installs. The README's
/// Privacy section says exactly what is sent, so anything added to the request here changes
/// that section too.
final class UpdateChecker {
    /// The newer version, or nil. A failed check keeps the last answer: being offline does
    /// not make a known update go away.
    private(set) var available: ReleaseVersion?
    /// What the last check found, for Diagnostics.
    private(set) var status = "not checked yet"
    var onChange: (() -> Void)?

    private let running: ReleaseVersion?
    private let endpoint: URL
    private let daily = RepeatingTask()
    private var check: Task<Void, Never>?

    /// - Parameter running: nil for an unbundled build, which has no version to compare and
    ///   so never checks.
    init(
        running: ReleaseVersion? = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            .flatMap(ReleaseVersion.init),
        endpoint: URL = AppLinks.latestReleaseAPI
    ) {
        self.running = running
        self.endpoint = endpoint
    }

    /// Safe to call on every configuration change: only an actual change does anything.
    func setEnabled(_ enabled: Bool) {
        guard let running else {
            status = "never checks — this build has no version"
            return
        }
        guard enabled else {
            daily.stop()
            check?.cancel()
            available = nil
            status = "turned off in Settings"
            onChange?()
            return
        }
        guard !daily.isRunning else { return }
        status = "not checked yet"
        startCheck(running)
        daily.start(every: 24 * 60 * 60, tolerance: 60 * 60) { [weak self] in
            self?.startCheck(running)
            return true
        }
    }

    private func startCheck(_ running: ReleaseVersion) {
        check?.cancel()
        check = Task { [weak self, endpoint] in
            let outcome = await Self.latestRelease(at: endpoint)
            // Cancelled means turned off, or replaced by a later check.
            guard let self, !Task.isCancelled else { return }
            switch outcome {
            case .found(let latest):
                available = latest > running ? latest : nil
                status = latest > running ? "\(latest) is available" : "up to date (latest release is \(latest))"
            case .none:
                available = nil
                status = "no full release published"
            case .failed(let reason):
                status = "last check failed: \(reason)"
            }
            appLog(Log.app, "app", "update check: \(status)")
            onChange?()
        }
    }

    private enum Outcome {
        case found(ReleaseVersion)
        case none
        case failed(String)
    }

    private static func latestRelease(at endpoint: URL) async -> Outcome {
        // Ephemeral: no cookies and nothing cached on disk.
        let configuration = URLSessionConfiguration.ephemeral
        // Opened at login, we are usually ahead of the Wi-Fi.
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForResource = 60 * 60
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: endpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // GitHub requires a User-Agent. Left alone, these two would name the app and macOS
        // versions and the user's languages.
        request.setValue("TabPanes", forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")

        do {
            let (data, response) = try await session.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200:
                return ReleaseVersion(gitHubRelease: data).map(Outcome.found) ?? .failed("the reply names no version")
            // `releases/latest` skips drafts and pre-releases, and is a 404 when that leaves none.
            case 404:
                return .none
            case let code:
                return .failed("HTTP \(code ?? 0)")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
