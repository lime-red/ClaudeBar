import Foundation

/// Spaces out attempts after a failure, so a poll every 30–60 s doesn't hammer a server
/// (and get rate limited, which keeps the failure going). Each endpoint needs its own.
/// The delay doubles with each failure in a row, from `base` up to `cap`; a server's
/// Retry-After wins when it's given, except 0, which would mean no wait at all.
struct RefreshBackoff: Equatable, Sendable {
    static let base: TimeInterval = 60
    static let cap: TimeInterval = 30 * 60

    private(set) var failures = 0
    private(set) var notBefore: Date?

    func allowsAttempt(now: Date = Date()) -> Bool {
        guard let notBefore else { return true }
        return now >= notBefore
    }

    mutating func recordFailure(now: Date = Date(), retryAfter: TimeInterval? = nil) {
        failures += 1
        let exponential = Self.base * pow(2, Double(min(failures - 1, 16)))
        let delay = retryAfter.flatMap { $0 > 0 ? $0 : nil } ?? min(exponential, Self.cap)
        notBefore = now.addingTimeInterval(delay)
    }

    mutating func reset() {
        failures = 0
        notBefore = nil
    }
}
