import XCTest
@testable import ClaudeBar

/// How the usage API's answers are classified, and when it may be called again
final class UsageBackoffTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_000_000)

    func testManualRateLimitContextLastsUntilNextRequest() {
        var state = UsageBackoff()
        state.record(result(429), manual: true, now: now)
        XCTAssertNotNil(state.waiting(force: false, now: now))
        XCTAssertTrue(state.limitedAfterManualRefresh)
        state.record(result(429), now: now.addingTimeInterval(600))
        XCTAssertFalse(state.limitedAfterManualRefresh)
    }

    private func result(_ status: Int, retryAfter: String? = nil) -> OAuthClient.FetchResult {
        OAuthClient.usageResult(status: status, data: Data("x".utf8), retryAfterHeader: retryAfter)
    }

    func testParseRetryAfter() {
        XCTAssertEqual(OAuthClient.parseRetryAfter("120"), 120)
        XCTAssertEqual(OAuthClient.parseRetryAfter(" 1.5 "), 1.5)
        XCTAssertEqual(OAuthClient.parseRetryAfter("86400"), 86_400)
        for bad in [nil, "", "0", "0.0", "-1", "soon", "nan", "inf", "86401", "99999999999999999999", "Wed, 21 Oct 2026 07:28:00 GMT"] {
            XCTAssertNil(OAuthClient.parseRetryAfter(bad), bad ?? "missing")
        }
    }

    func testUsageResult() {
        XCTAssertEqual(result(200), .success(Data("x".utf8)))
        XCTAssertEqual(result(401), .unauthorized)
        XCTAssertEqual(result(429, retryAfter: "120"), .rateLimited(retryAfter: 120))
        XCTAssertEqual(result(429, retryAfter: "soon"), .rateLimited(retryAfter: nil))
        XCTAssertEqual(result(500), .serverError(500, retryAfter: nil))
        XCTAssertEqual(result(503, retryAfter: "600"), .serverError(503, retryAfter: 600))
        XCTAssertEqual(result(529, retryAfter: "soon"), .serverError(529, retryAfter: nil))
        XCTAssertEqual(result(404), .failure(L("error.http", 404)))
    }

    func testRateLimitIsWaitedOutEvenByTheRefreshButton() {
        var backoff = UsageBackoff()
        XCTAssertNil(backoff.waiting(force: false, now: now))
        backoff.record(.rateLimited(retryAfter: 120), now: now)
        for force in [false, true] {
            XCTAssertEqual(backoff.waiting(force: force, now: now.addingTimeInterval(119)), .rateLimited(retryAfter: 120))
            XCTAssertNil(backoff.waiting(force: force, now: now.addingTimeInterval(120)))
        }
        XCTAssertEqual(backoff.problem?.detail, "HTTP 429, retry after 120 s")
    }

    /// The usage API sends "Retry-After: 0" with some 429s (#24)
    func testZeroRetryAfterCountsAsNone() {
        var backoff = UsageBackoff()
        backoff.record(result(429, retryAfter: "0"), now: now)
        XCTAssertEqual(backoff.problem?.detail, "HTTP 429")
        XCTAssertNotNil(backoff.waiting(force: true, now: now.addingTimeInterval(59)))
        XCTAssertNil(backoff.waiting(force: false, now: now.addingTimeInterval(60)))

        // No wait was asked for, so the refresh button may retry a server error
        backoff = UsageBackoff()
        backoff.record(result(503, retryAfter: "0"), now: now)
        XCTAssertNil(backoff.waiting(force: true, now: now))

        XCTAssertEqual(UsageBackoff.Problem.rateLimited(retryAfter: 0.4).detail, "HTTP 429, retry after 1 s")
    }

    func testServerErrorsDoubleAndTheRefreshButtonMayRetry() {
        var backoff = UsageBackoff()
        backoff.record(.serverError(503, retryAfter: nil), now: now)
        XCTAssertNotNil(backoff.waiting(force: false, now: now.addingTimeInterval(59)))
        XCTAssertNil(backoff.waiting(force: true, now: now))
        XCTAssertNil(backoff.waiting(force: false, now: now.addingTimeInterval(60)))
        backoff.record(.rateLimited(retryAfter: 0), now: now)
        XCTAssertNotNil(backoff.waiting(force: false, now: now.addingTimeInterval(119)))
        XCTAssertNil(backoff.waiting(force: false, now: now.addingTimeInterval(120)))
    }

    func testServerErrorWithRetryAfterIsWaitedOut() {
        var backoff = UsageBackoff()
        backoff.record(.serverError(503, retryAfter: 600), now: now)
        for force in [false, true] {
            XCTAssertNotNil(backoff.waiting(force: force, now: now.addingTimeInterval(599)))
            XCTAssertNil(backoff.waiting(force: force, now: now.addingTimeInterval(600)))
        }
        XCTAssertEqual(backoff.problem?.detail, "HTTP 503, retry after 600 s")
    }

    /// The refresh button skipped a wait, and the call failed for another reason
    func testAnotherFailureEndsTheWait() {
        for other in [OAuthClient.FetchResult.failure("offline"), .unauthorized] {
            var backoff = UsageBackoff()
            for _ in 0..<6 { backoff.record(.serverError(503, retryAfter: nil), now: now) }
            XCTAssertNotNil(backoff.waiting(force: false, now: now))
            backoff.record(other, now: now)
            XCTAssertNil(backoff.waiting(force: false, now: now))
        }
    }

    func testSuccessResetsAndOtherFailuresDontWait() {
        var backoff = UsageBackoff()
        backoff.record(.failure("offline"), now: now)
        backoff.record(.unauthorized, now: now)
        XCTAssertNil(backoff.waiting(force: false, now: now))
        backoff.record(.serverError(500, retryAfter: nil), now: now)
        backoff.record(.success(Data()), now: now)
        XCTAssertEqual(backoff, UsageBackoff())
    }
}
