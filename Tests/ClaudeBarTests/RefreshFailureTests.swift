import XCTest
@testable import ClaudeBar

/// How a failed token refresh is classified and reported, and how retries are spaced
final class RefreshFailureTests: XCTestCase {

    private func classify(_ status: Int, _ body: String, retryAfter: String? = nil) -> OAuthClient.RefreshError {
        OAuthClient.refreshError(status: status, data: Data(body.utf8), retryAfterHeader: retryAfter)
    }

    // MARK: - Classification

    func testInvalidGrantKeepsServerDescription() {
        let error = classify(400, #"{"error":"invalid_grant","error_description":"Refresh token expired"}"#)
        XCTAssertEqual(error, .invalidGrant(status: 400, .init(code: "invalid_grant", description: "Refresh token expired")))
        XCTAssertTrue(error.needsLogin)
        XCTAssertEqual(error.detail, "HTTP 400: invalid_grant: Refresh token expired")
    }

    /// The case from issue #1: the server refused the refresh with something other than
    /// invalid_grant, and the app only said "Token refresh failed"
    func testOtherClientErrorsNeedLogin() {
        let error = classify(401, #"{"error":{"type":"authentication_error","message":"Session revoked"}}"#)
        XCTAssertEqual(error, .rejected(status: 401, .init(code: "authentication_error", description: "Session revoked")))
        XCTAssertTrue(error.needsLogin)
        XCTAssertEqual(error.detail, "HTTP 401: authentication_error: Session revoked")
    }

    func testClientErrorWithoutBodyStillNeedsLogin() {
        let error = classify(403, "")
        XCTAssertEqual(error, .rejected(status: 403, nil))
        XCTAssertTrue(error.needsLogin)
        XCTAssertEqual(error.detail, "HTTP 403")
    }

    func testInvalidGrantFoundInNonJSONBody() {
        let error = classify(400, "error=invalid_grant")
        XCTAssertEqual(error, .invalidGrant(status: 400, nil))
    }

    func testInvalidScopeIsRetriedNotLogin() {
        let error = classify(400, #"{"error":"invalid_scope"}"#)
        XCTAssertEqual(error, .invalidScope)
        XCTAssertFalse(error.needsLogin)
    }

    func testRateLimitReadsRetryAfter() {
        let error = classify(429, "", retryAfter: "120")
        XCTAssertEqual(error, .rateLimited(retryAfter: 120))
        XCTAssertFalse(error.needsLogin)
        XCTAssertEqual(error.detail, "HTTP 429, retry after 120 s")
        XCTAssertEqual(classify(429, "", retryAfter: "soon"), .rateLimited(retryAfter: nil))
        // #8: used to crash while building `detail`
        XCTAssertEqual(classify(429, "", retryAfter: "99999999999999999999").detail, "HTTP 429")
    }

    func testServerErrorsAreTransient() {
        let error = classify(503, #"{"error":{"type":"overloaded_error","message":"Overloaded"}}"#)
        XCTAssertEqual(error, .http(503, .init(code: "overloaded_error", description: "Overloaded")))
        XCTAssertFalse(error.needsLogin)
        XCTAssertFalse(OAuthClient.RefreshError.transport("offline").needsLogin)
    }

    func testLongDescriptionIsTrimmed() throws {
        let long = String(repeating: "x", count: 5000)
        let body = try XCTUnwrap(OAuthClient.OAuthErrorBody(data: Data(#"{"error":"server_error","error_description":"\#(long)"}"#.utf8)))
        XCTAssertEqual(body.description?.count, OAuthClient.OAuthErrorBody.maxDescription)
    }

    // MARK: - Backoff

    func testBackoffDoublesUpToCap() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var backoff = RefreshBackoff()
        XCTAssertTrue(backoff.allowsAttempt(now: now))

        var delays: [TimeInterval] = []
        for _ in 0..<8 {
            backoff.recordFailure(now: now)
            delays.append(backoff.notBefore!.timeIntervalSince(now))
        }
        XCTAssertEqual(delays, [60, 120, 240, 480, 960, 1800, 1800, 1800])
        XCTAssertFalse(backoff.allowsAttempt(now: now.addingTimeInterval(1799)))
        XCTAssertTrue(backoff.allowsAttempt(now: now.addingTimeInterval(1800)))
    }

    func testBackoffHonoursRetryAfterAndResets() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var backoff = RefreshBackoff()
        backoff.recordFailure(now: now, retryAfter: 7)
        XCTAssertEqual(backoff.notBefore, now.addingTimeInterval(7))
        backoff.reset()
        XCTAssertEqual(backoff, RefreshBackoff())
        backoff.recordFailure(now: now, retryAfter: 0) // would be no backoff at all
        XCTAssertEqual(backoff.notBefore, now.addingTimeInterval(RefreshBackoff.base))
        backoff.reset()
        XCTAssertTrue(backoff.allowsAttempt(now: now))
    }

    // MARK: - Staleness

    func testStaleAfterThreePollsOrTenMinutes() {
        XCTAssertEqual(UsageService.staleAfter(refreshInterval: 60), 600)
        XCTAssertEqual(UsageService.staleAfter(refreshInterval: 300), 900)
    }
}
