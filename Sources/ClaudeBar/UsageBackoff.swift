import Foundation

/// Decides whether the usage API may be called, and remembers why it can't be. Separate
/// from the token refresh's backoff: they're different endpoints, and a refresh must still
/// run while usage calls wait.
struct UsageBackoff: Equatable, Sendable {
    enum Problem: Equatable, Sendable {
        case rateLimited(retryAfter: TimeInterval?)
        case serverError(Int)

        /// Untranslated detail for the UI and the log
        var detail: String {
            switch self {
            case .rateLimited(let retryAfter?): return "HTTP 429, retry after \(Int(retryAfter)) s"
            case .rateLimited(nil): return "HTTP 429"
            case .serverError(let status): return "HTTP \(status)"
            }
        }
    }

    private(set) var backoff = RefreshBackoff()
    private(set) var problem: Problem?

    /// The problem still being waited out, or nil if a call may be made. `force` is the
    /// refresh button: it may retry a server error, but a rate limit asked us to wait.
    func waiting(force: Bool, now: Date = Date()) -> Problem? {
        guard let problem, !backoff.allowsAttempt(now: now) else { return nil }
        if force, case .serverError = problem { return nil }
        return problem
    }

    /// Only 429 and 5xx wait. Anything else recovers at the next poll: being offline or
    /// waking from sleep must not cost half an hour.
    mutating func record(_ result: OAuthClient.FetchResult, now: Date = Date()) {
        switch result {
        case .success:
            self = UsageBackoff()
        case .rateLimited(let retryAfter):
            problem = .rateLimited(retryAfter: retryAfter)
            backoff.recordFailure(now: now, retryAfter: retryAfter)
        case .serverError(let status):
            problem = .serverError(status)
            backoff.recordFailure(now: now)
        case .unauthorized, .failure:
            break
        }
    }
}
