import Foundation

/// Polls Codex's plan limits. Its state is separate from UsageService's, so a Codex
/// failure can't mark Claude's numbers stale, or the other way round.
@MainActor
@Observable
final class CodexService {
    private(set) var limits: CodexLimits? {
        // Evaluate once per reply so a redraw can't start a provisional countdown.
        didSet { sessionBucket = limits?.session?.sessionBucket(at: Date()) }
    }
    private(set) var sessionBucket: UsageBucket?
    /// Plain-language problem shown in the Codex section
    private(set) var error: String?
    private(set) var errorDetail: String?
    private(set) var isInstalled = false

    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "codexEnabled")
            restartPolling()
        }
    }
    /// Full path to codex, for installs we don't find ourselves (nvm, for example)
    var binaryPath: String {
        didSet {
            guard binaryPath != oldValue else { return }
            UserDefaults.standard.set(binaryPath, forKey: "codexBinaryPath")
            restartPolling()
        }
    }

    var isVisible: Bool { isEnabled && (isInstalled || !binaryPath.isEmpty) }
    var isStale: Bool { isVisible && limits != nil && error != nil }

    /// Settings stay hidden for people without Codex. Looks at the disk rather than at
    /// `isInstalled`, which stays false while Codex is switched off. nvm installs count,
    /// because they need the path field.
    var showsSettings: Bool {
        !binaryPath.isEmpty || CodexClient.locateBinary(override: "") != nil || CodexClient.hasNvmInstall()
    }

    /// The number for the menu bar: nil while Codex is hidden
    var menuBarPercent: Int? {
        guard isVisible else { return nil }
        return limits?.menuBarPercent
    }

    /// Each poll starts a process, so don't follow Claude's 30 s setting
    private static let pollInterval: TimeInterval = 120

    private let alerts: LimitAlerts
    private let thresholdSettings: () -> ThresholdSettings
    private var backoff = RefreshBackoff()
    private var timer: Timer?
    private var isLoading = false
    /// Goes up when a setting changes, so an answer to an older request is dropped
    private var generation = 0

    init(alerts: LimitAlerts, thresholdSettings: @escaping () -> ThresholdSettings) {
        self.alerts = alerts
        self.thresholdSettings = thresholdSettings
        isEnabled = UserDefaults.standard.object(forKey: "codexEnabled") as? Bool ?? true
        binaryPath = UserDefaults.standard.string(forKey: "codexBinaryPath") ?? ""
        restartPolling()
    }

    /// `force` skips the wait after a failure; for the refresh button
    func refresh(force: Bool = false) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        var ignoreBackoff = force
        var started: Int
        repeat {
            started = generation
            await poll(ignoreBackoff: ignoreBackoff)
            ignoreBackoff = false
        } while started != generation // a setting changed meanwhile: ask again with the new one
    }

    private func poll(ignoreBackoff: Bool) async {
        guard isEnabled else { return }
        guard let binary = CodexClient.locateBinary(override: binaryPath) else {
            isInstalled = false
            limits = nil
            fail(L("codex.error.not_found"), detail: nil)
            return
        }
        isInstalled = true
        guard ignoreBackoff || backoff.allowsAttempt() else { return }

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let client = CodexClient(binary: binary, clientVersion: version)
        let started = generation
        let result = await Task.detached(priority: .utility) { Result { try client.fetchLimits() } }.value
        guard started == generation else { return }

        switch result {
        case .success(let fresh):
            if limits == nil || limits?.accountId != fresh.accountId { alerts.reset() }
            limits = fresh
            error = nil
            errorDetail = nil
            backoff.reset()
            alerts.check(tracked(fresh), settings: thresholdSettings())
        case .failure(CodexClient.FetchError.notLoggedIn(let detail)):
            // Not a transient failure: keep polling so a new login is picked up
            limits = nil
            backoff.reset()
            fail(L("codex.error.login"), detail: detail)
        case .failure(let failure):
            backoff.recordFailure()
            fail(L("codex.error.retrying"),
                 detail: (failure as? CodexClient.FetchError)?.detail ?? failure.localizedDescription)
        }
    }

    private func tracked(_ limits: CodexLimits) -> [LimitAlerts.Tracked] {
        var tracked: [LimitAlerts.Tracked] = []
        if let window = limits.session {
            tracked.append(.init(key: "codex:session", name: L("limit.current_session"), bucket: window.bucket, within: "codex:weekly"))
        }
        if let window = limits.weekly {
            tracked.append(.init(key: "codex:weekly", name: L("limit.weekly"), bucket: window.bucket))
        }
        return tracked
    }

    private func fail(_ message: String, detail: String?) {
        error = message
        errorDetail = detail
    }

    private func restartPolling() {
        generation += 1
        timer?.invalidate()
        timer = nil
        // Don't show another binary's numbers while the first answer is on its way
        limits = nil
        error = nil
        errorDetail = nil
        guard isEnabled else { return }
        backoff.reset()
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { await self?.refresh() }
        }
    }
}
