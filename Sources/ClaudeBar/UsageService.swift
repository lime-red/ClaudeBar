import Foundation
import os

/// Kullanım verisini toplayan, ayarları tutan ve bildirimleri tetikleyen merkez.
///
/// Akış: kimlik bilgisini oku → süresi dolmak üzereyse token yenile → kullanım API'sini çağır →
/// eşikleri kontrol edip bildirim gönder. Token yenileme Claude Code ile aynı kilit protokolünü
/// izler (bkz. freshToken), böylece iki taraf aynı refresh token'ı çift kullanıp birbirini
/// oturumdan düşürmez.
@MainActor
@Observable
final class UsageService {

    // MARK: - Public State

    private(set) var usage: UsageResponse?
    /// Plain-language problem shown in the popover. Setting it clears `errorDetail`.
    private(set) var error: String? {
        didSet { errorDetail = nil }
    }
    /// Technical detail for `error` (HTTP status, OAuth code, server text), shown smaller
    private(set) var errorDetail: String?
    private(set) var lastUpdate: Date?
    private(set) var isLoading = false
    private(set) var planType: String?
    private(set) var languageRefreshID = 0
    private var notificationHealth = NotificationHealth()
    /// Why notifications don't appear; Settings shows a warning while it's set
    var notificationProblem: NotificationProblem? { notificationHealth.problem }

    /// The shown numbers are out of date: the last refresh failed, or nothing has come
    /// in for a while. The menu bar icon and a banner in the popover say so.
    /// Reads `pollClock`, not `Date()`, so views observing it redraw at every poll
    var isStale: Bool { isStale(now: pollClock) }

    /// When the last poll began; moved forward on every poll, even one that fails
    private(set) var pollClock = Date()

    func isStale(now: Date) -> Bool {
        guard usage != nil else { return false }
        if error != nil { return true }
        guard let lastUpdate else { return false }
        return now.timeIntervalSince(lastUpdate) > Self.staleAfter(refreshInterval: refreshInterval)
    }

    /// No update for three polls, and at least ten minutes, counts as stale
    nonisolated static func staleAfter(refreshInterval: Int) -> TimeInterval {
        max(TimeInterval(refreshInterval) * 3, 600)
    }

    // MARK: - Settings (persisted)

    var showPercentage: Bool {
        didSet { UserDefaults.standard.set(showPercentage, forKey: "showPercentage") }
    }

    var refreshInterval: Int {
        didSet {
            UserDefaults.standard.set(refreshInterval, forKey: "refreshInterval")
            restartPolling()
        }
    }

    var appLanguage: AppLanguage {
        didSet {
            UserDefaults.standard.set(appLanguage.rawValue, forKey: "appLanguage")
            invalidateBundleCache()
            languageRefreshID += 1
        }
    }

    // MARK: - Notification Settings (persisted)

    var notifyAt50: Bool {
        didSet { UserDefaults.standard.set(notifyAt50, forKey: "notifyAt50") }
    }

    var notifyAt75: Bool {
        didSet { UserDefaults.standard.set(notifyAt75, forKey: "notifyAt75") }
    }

    var notifyAt100: Bool {
        didSet { UserDefaults.standard.set(notifyAt100, forKey: "notifyAt100") }
    }

    var notifyOnReset: Bool {
        didSet { UserDefaults.standard.set(notifyOnReset, forKey: "notifyOnReset") }
    }

    /// The notification switches; they apply to Codex's limits too
    var thresholdSettings: ThresholdSettings {
        ThresholdSettings(at50: notifyAt50, at75: notifyAt75, at100: notifyAt100, onReset: notifyOnReset)
    }

    // MARK: - Dependencies

    private let store: CredentialStore
    private let client: OAuthClient
    private let notifier: Notifier
    private let alerts: LimitAlerts
    /// Sunucunun invalid_grant dediği refresh token; aynı token ile her yoklamada tekrar denemek anlamsız
    private var deadRefreshToken: String?
    /// The reason the dead refresh token was refused, shown until Claude Code logs in again
    private var deadRefreshDetail: String?
    /// Spaces out refresh attempts after a failure that may go away by itself
    private var backoff = RefreshBackoff()
    /// Spaces out usage calls after a 429 or 5xx
    private var usageBackoff = UsageBackoff()
    /// The last transient refresh failure, kept for the message shown during the backoff
    private var lastRefreshFailure: String?
    /// A refresh that succeeded but couldn't be written back to the store. The server may
    /// already have retired the old refresh token, and Claude Code shares the store, so
    /// losing these would log Claude Code out too. Kept in memory and written later.
    private var unsaved: UnsavedRefresh?
    private var timer: Timer?

    private struct UnsavedRefresh {
        let raw: Data
        let source: CredentialStore.Source
        /// The refresh token in the store when we refreshed; if the store still has it, it's stale
        let replacedRefreshToken: String
        let accessToken: String
        let refreshToken: String
        let expiresAt: Date
    }

    private static let log = Logger(subsystem: "com.claudebar.app", category: "auth")

    // MARK: - Lifecycle

    init(notifier: Notifier) {
        store = CredentialStore()
        client = OAuthClient()
        self.notifier = notifier
        alerts = LimitAlerts(notifier: notifier)

        let defaults = UserDefaults.standard
        showPercentage = defaults.object(forKey: "showPercentage") as? Bool ?? true
        refreshInterval = defaults.object(forKey: "refreshInterval") as? Int ?? 60
        notifyAt50 = defaults.object(forKey: "notifyAt50") as? Bool ?? true
        notifyAt75 = defaults.object(forKey: "notifyAt75") as? Bool ?? true
        notifyAt100 = defaults.object(forKey: "notifyAt100") as? Bool ?? true
        notifyOnReset = defaults.object(forKey: "notifyOnReset") as? Bool ?? false
        let langRaw = defaults.string(forKey: "appLanguage") ?? "system"
        appLanguage = AppLanguage(rawValue: langRaw) ?? .system

        notifier.onFailure = { [weak self] in self?.notificationHealth.sendFailed($0) }
        Task { [weak self] in
            guard let self else { return }
            let answer = await notifier.requestAuthorization()
            notificationHealth.permissionAnswered(answer)
        }
        Task { await refresh() }
        startPolling()
    }

    deinit {
        MainActor.assumeIsolated {
            timer?.invalidate()
        }
    }

    // MARK: - Public Methods

    /// En güncel kullanım verisini çeker. `force` is the refresh button.
    func refresh(force: Bool = false) async {
        pollClock = Date()
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        guard let snapshot = await readCredentials() else {
            error = L("error.not_logged_in")
            return
        }
        guard let oauth = snapshot.oauth else {
            error = L("error.no_access_token")
            return
        }

        planType = PlanBadge.text(subscriptionType: oauth.subscriptionType, rateLimitTier: oauth.rateLimitTier)

        var token = oauth.accessToken
        var expiresAt = oauth.expiresAt.map { Date(timeIntervalSince1970: $0 / 1000) }
        if let pending = await retryUnsaved(current: snapshot) {
            // The store still holds the tokens we replaced; ours are the live ones
            token = pending.accessToken
            expiresAt = pending.expiresAt
        }
        let expiringSoon = expiresAt.map { $0.timeIntervalSinceNow < 300 } ?? false

        // Süresi dolmak üzereyse boşa 401 yemek yerine önce yenile
        if expiringSoon {
            if let fresh = await freshToken(replacing: snapshot) {
                token = fresh
            } else if (expiresAt ?? .distantFuture) <= Date() || usageBackoff.waiting(force: force) != nil {
                // The refresh failed or is backing off, and there's nothing to call with, or
                // no call to make: leave the refresh's own message, it may ask for a login
                return
            }
            // Otherwise the current token is good for a few more minutes: use it
        }

        // Checked here and not earlier: the token refresh above must run even while usage
        // calls wait, or a refreshed login could stay unsaved
        if let problem = usageBackoff.waiting(force: force) {
            show(problem)
            warnIfUnsaved()
            return
        }

        var result = await client.fetchUsage(token: token)
        // Before the refresh below, which may fail: a 401 ends a wait the refresh button skipped
        usageBackoff.record(result)
        if result == .unauthorized {
            // expiresAt güncel olmasa da sunucu reddettiyse yenile ve bir kez daha dene
            Self.log.notice("usage API returned 401; refreshing the token")
            guard let fresh = await freshToken(replacing: snapshot) else { return }
            result = await client.fetchUsage(token: fresh)
            usageBackoff.record(result)
        }

        switch result {
        case .success(let data):
            parse(data)
        case .unauthorized:
            error = L("error.request_failed_detail", L("error.http", 401))
        case .rateLimited, .serverError:
            if let problem = usageBackoff.problem {
                let wait = Int((usageBackoff.backoff.notBefore?.timeIntervalSinceNow ?? 0).rounded())
                Self.log.error("usage API failed (\(self.usageBackoff.backoff.failures, privacy: .public) in a row; next try in \(wait, privacy: .public) s): \(problem.detail, privacy: .public)")
                show(problem)
            }
        case .failure(let message):
            Self.log.error("usage API failed: \(message, privacy: .public)")
            error = message
        }

        warnIfUnsaved()
    }

    /// The refreshed login is only in memory: quitting now could log Claude Code out. That
    /// matters more than any problem with the numbers, so it replaces their message.
    private func warnIfUnsaved() {
        if unsaved != nil { error = L("error.save_failed") }
    }

    private func show(_ problem: UsageBackoff.Problem) {
        switch problem {
        case .rateLimited: error = L("error.usage_rate_limited")
        case .serverError: error = L("error.usage_server")
        }
        errorDetail = problem.detail // after `error`, which clears it
    }

    // MARK: - Parsing

    private func parse(_ data: Data) {
        do {
            let decoded = try JSONDecoder().decode(UsageResponse.self, from: data)
            notifyThresholds(for: decoded)
            usage = decoded
            error = nil
            lastUpdate = Date()
        } catch {
            self.error = L("error.parse")
        }
    }

    // MARK: - Token Refresh

    /// Yarış güvenli token yenileme. Claude Code'un kendi akışıyla aynı adımlar:
    /// 1. Yenileme kilidini al (~/.claude.lock). Alınamazsa Claude Code büyük olasılıkla şu an yeniliyor.
    /// 2. Depoyu yeniden oku. Token bu arada değiştiyse başkası yenilemiştir, onu kullan ve çık.
    /// 3. Değişmediyse refresh token ile yenile, sonucu ham JSON'a işleyip depoya yaz.
    ///
    /// On failure it sets `error` to a message that carries the reason, logs it, and returns nil.
    private func freshToken(replacing stale: CredentialStore.Snapshot) async -> String? {
        let lock = DirectoryLock(path: store.refreshLockPath)
        let locked = await lock.acquire(retries: 5, minDelay: 1.0, maxDelay: 2.0)
        defer { if locked { lock.release() } }

        guard let current = await readCredentials(), let oauth = current.oauth else {
            error = L("error.not_logged_in")
            return nil
        }
        if oauth.accessToken != stale.oauth?.accessToken, !oauth.isExpiringSoon() {
            // Claude Code (or a new login) wrote fresh credentials: start over clean
            recovered(reason: "the store has a new access token")
            unsaved = nil
            return oauth.accessToken
        }
        guard let storedRefreshToken = oauth.refreshToken else {
            error = L("error.no_refresh_token")
            return nil
        }
        // An earlier refresh that couldn't be saved holds the live refresh token
        var base = current.raw
        var refreshToken = storedRefreshToken
        if let pending = unsaved, pending.replacedRefreshToken == storedRefreshToken {
            base = pending.raw
            refreshToken = pending.refreshToken
        }
        if refreshToken == deadRefreshToken {
            error = L("error.login_expired")
            errorDetail = deadRefreshDetail
            return nil
        }
        guard locked else {
            error = L("error.refresh_in_progress")
            return nil
        }
        guard backoff.allowsAttempt() else {
            if let lastRefreshFailure {
                error = L("error.refresh_retrying")
                errorDetail = lastRefreshFailure
            }
            return nil
        }

        let stored = oauth.scopes ?? []
        let response: TokenRefreshResponse
        do {
            do {
                let scopes = stored.isEmpty ? OAuthClient.defaultScopes : OAuthClient.mergedScopes(stored: stored)
                response = try await client.refresh(refreshToken: refreshToken, scopes: scopes)
            } catch OAuthClient.RefreshError.invalidScope where !stored.isEmpty {
                // Birleştirilmiş küme reddedildiyse token'ın verildiği scope'larla yeniden dene
                Self.log.notice("token refresh: merged scopes refused; retrying with the stored scopes")
                response = try await client.refresh(refreshToken: refreshToken, scopes: stored)
            }
        } catch let failure as OAuthClient.RefreshError {
            refreshFailed(failure, refreshToken: refreshToken)
            return nil
        } catch {
            refreshFailed(.transport(error.localizedDescription), refreshToken: refreshToken)
            return nil
        }

        let expiresIn = response.expiresIn ?? 3600
        let rotated = response.refreshToken != nil
        Self.log.notice("token refresh succeeded; expires in \(expiresIn, privacy: .public) s; refresh token rotated: \(rotated, privacy: .public)")
        recovered(reason: "refresh succeeded")

        let expiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
        let newRefreshToken = response.refreshToken ?? refreshToken
        let merged: Data
        do {
            merged = try CredentialMerger.merge(
                raw: base,
                accessToken: response.accessToken,
                refreshToken: newRefreshToken,
                expiresAt: expiresAt
            )
        } catch {
            Self.log.error("token refresh: couldn't merge the new tokens into the stored record: \(String(describing: error), privacy: .public)")
            return response.accessToken
        }

        do {
            try await writeCredentials(merged, to: current.source)
            unsaved = nil
        } catch {
            // The server may already have retired the old refresh token, and Claude Code
            // reads the same store. Keep the new tokens, use them, and retry the write on
            // the next poll.
            Self.log.error("token refresh: couldn't save the new tokens (\(String(describing: error), privacy: .public)); keeping them in memory")
            unsaved = UnsavedRefresh(
                raw: merged,
                source: current.source,
                replacedRefreshToken: storedRefreshToken,
                accessToken: response.accessToken,
                refreshToken: newRefreshToken,
                expiresAt: expiresAt
            )
        }
        return response.accessToken
    }

    private func refreshFailed(_ failure: OAuthClient.RefreshError, refreshToken: String) {
        let detail = failure.detail
        if failure.needsLogin {
            Self.log.error("token refresh refused, a new login is needed: \(detail, privacy: .public)")
            if deadRefreshToken != refreshToken {
                notifier.send(title: L("notification.login_title"), body: L("error.login_expired"))
            }
            deadRefreshToken = refreshToken
            deadRefreshDetail = detail
            error = L("error.login_expired")
            errorDetail = detail
        } else {
            var retryAfter: TimeInterval?
            if case .rateLimited(let after) = failure { retryAfter = after }
            backoff.recordFailure(retryAfter: retryAfter)
            lastRefreshFailure = detail
            let failures = backoff.failures
            let wait = Int((backoff.notBefore?.timeIntervalSinceNow ?? 0).rounded())
            Self.log.error("token refresh failed (\(failures, privacy: .public) in a row; next try in \(wait, privacy: .public) s): \(detail, privacy: .public)")
            error = L("error.refresh_retrying")
            errorDetail = detail
        }
    }

    private func recovered(reason: String) {
        if backoff.failures > 0 || deadRefreshToken != nil {
            Self.log.notice("token refresh recovered: \(reason, privacy: .public)")
        }
        backoff.reset()
        lastRefreshFailure = nil
        deadRefreshToken = nil
        deadRefreshDetail = nil
    }

    /// Writes back a refresh that couldn't be saved before. Returns it while the store
    /// still holds the tokens it replaced, so the caller uses it; drops it once the store
    /// has moved on (Claude Code refreshed or logged in since).
    private func retryUnsaved(current: CredentialStore.Snapshot) async -> UnsavedRefresh? {
        guard let pending = unsaved else { return nil }
        guard current.oauth?.refreshToken == pending.replacedRefreshToken else {
            Self.log.notice("dropping unsaved tokens: the store has newer credentials")
            unsaved = nil
            return nil
        }
        do {
            try await writeCredentials(pending.raw, to: pending.source)
            Self.log.notice("saved the tokens from an earlier refresh")
            unsaved = nil
        } catch {
            Self.log.error("still can't save the refreshed tokens: \(String(describing: error), privacy: .public)")
        }
        return pending
    }

    // MARK: - Credential I/O

    /// `security` süreci ana iş parçacığını kilitlemesin diye okuma arka planda yapılır
    private func readCredentials() async -> CredentialStore.Snapshot? {
        let store = self.store
        return await Task.detached(priority: .userInitiated) { store.read() }.value
    }

    /// Yazma, Claude Code'un depo kilidi altında yapılır; kilit alınamazsa yazılmaz,
    /// çünkü yarım kalmış bir Claude Code yazmasının üzerine binmek kaydı bozabilir.
    private func writeCredentials(_ raw: Data, to source: CredentialStore.Source) async throws {
        let lock = DirectoryLock(path: store.storageLockPath)
        let locked = await lock.acquire(retries: 10, minDelay: 0.1, maxDelay: 1.0)
        guard locked else { throw CredentialStore.StoreError.fileWriteFailed("storage lock busy") }
        defer { lock.release() }

        let store = self.store
        try await Task.detached(priority: .userInitiated) { try store.write(raw, to: source) }.value
    }

    // MARK: - Polling

    private func startPolling() {
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(refreshInterval), repeats: true) { [weak self] _ in
            Task { await self?.refresh() }
        }
    }

    private func restartPolling() {
        timer?.invalidate()
        startPolling()
    }

    // MARK: - Notifications

    /// Checks again, since the permission can change in System Settings while we run
    func updateNotificationStatus() async {
        guard let denied = await notifier.isDenied() else { return }
        notificationHealth.permissionChecked(denied: denied)
    }

    func sendTestNotification() {
        notificationHealth.testStarted()

        let resetTime = L("time.hours_minutes", 2, 34)

        notifier.send(title: L("notification.50_title"), body: L("notification.test_50_body"))

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.notifier.send(title: L("notification.75_title"), body: L("notification.test_75_body"))
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.notifier.send(title: L("notification.limit_title"), body: L("notification.test_limit_body", resetTime))
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { [weak self] in
            self?.notifier.send(title: L("notification.reset_title"), body: L("notification.test_reset_body"))
        }
    }

    /// İzlenen her kova için önceki durumla karşılaştırıp bildirim üretir.
    /// Kova anahtarı API alan adıdır; model bazlı kovalar model adıyla anahtarlanır.
    private func notifyThresholds(for new: UsageResponse) {
        var tracked: [LimitAlerts.Tracked] = []
        if let bucket = new.fiveHour, bucket.hasData {
            tracked.append(.init(key: "five_hour", name: L("limit.current_session"), bucket: bucket))
        }
        if let bucket = new.sevenDay, bucket.hasData {
            tracked.append(.init(key: "seven_day", name: L("limit.weekly"), bucket: bucket))
        }
        if let bucket = new.sevenDaySonnet, bucket.hasData {
            tracked.append(.init(key: "seven_day_sonnet", name: L("limit.sonnet_weekly"), bucket: bucket))
        }
        if let bucket = new.sevenDayOpus, bucket.hasData {
            tracked.append(.init(key: "seven_day_opus", name: L("limit.opus_weekly"), bucket: bucket))
        }
        for limit in new.modelLimits {
            guard let name = limit.modelName else { continue }
            tracked.append(.init(key: "model:\(name.lowercased())", name: L("limit.model_weekly", name), bucket: limit.bucket))
        }
        if let extra = new.extraUsage, extra.isEnabled {
            let bucket = UsageBucket(utilization: Double(extra.percent), resetsAt: nil)
            tracked.append(.init(key: "extra_usage", name: L("limit.extra_usage"), bucket: bucket))
        }

        alerts.check(tracked, settings: thresholdSettings)
    }
}
