import Foundation

/// Decides whether the usage API may be called, and remembers why it can't be. Separate
/// from the token refresh's backoff: they're different endpoints, and a refresh must still
/// run while usage calls wait.
struct UsageBackoff: Equatable, Sendable {
    enum Problem: Equatable, Sendable {
        case rateLimited(retryAfter: TimeInterval?)
        case serverError(Int, retryAfter: TimeInterval?)

        /// Untranslated detail for the UI and the log
        var detail: String {
            let status: Int, retryAfter: TimeInterval?
            switch self {
            case .rateLimited(let seconds): (status, retryAfter) = (429, seconds)
            case .serverError(let code, let seconds): (status, retryAfter) = (code, seconds)
            }
            return "HTTP \(status)" + (retryAfter.map { ", retry after \(Int($0.rounded(.up))) s" } ?? "")
        }
    }

    private(set) var backoff = RefreshBackoff()
    private(set) var problem: Problem?
    private(set) var limitedAfterManualRefresh = false

    /// The problem still being waited out, or nil if a call may be made. `force` is the
    /// refresh button: it may retry a server error, unless the server asked us to wait.
    func waiting(force: Bool, now: Date = Date()) -> Problem? {
        guard let problem, !backoff.allowsAttempt(now: now) else { return nil }
        if force, case .serverError(_, retryAfter: nil) = problem { return nil }
        return problem
    }

    /// Only 429 and 5xx wait. Anything else recovers at the next poll, and ends a wait that
    /// the refresh button skipped: being offline or waking from sleep must not cost half an hour.
    mutating func record(_ result: OAuthClient.FetchResult, manual: Bool = false, now: Date = Date()) {
        limitedAfterManualRefresh = false
        switch result {
        case .success:
            self = UsageBackoff()
        case .rateLimited(let retryAfter):
            limitedAfterManualRefresh = manual
            problem = .rateLimited(retryAfter: retryAfter)
            backoff.recordFailure(now: now, retryAfter: retryAfter)
        case .serverError(let status, let retryAfter):
            problem = .serverError(status, retryAfter: retryAfter)
            backoff.recordFailure(now: now, retryAfter: retryAfter)
        case .unauthorized, .failure:
            problem = nil // the count stays: only a success shows that the server is well
        }
    }
}
