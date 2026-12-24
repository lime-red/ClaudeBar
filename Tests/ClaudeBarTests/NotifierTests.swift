import UserNotifications
import XCTest
@testable import ClaudeBar

final class NotifierTests: XCTestCase {

    func testNotAllowedErrorMeansTheUserTurnedNotificationsOff() {
        // What macOS returns after the prompt was declined, as it arrives from the system
        let error = NSError(domain: UNErrorDomain, code: UNError.Code.notificationsNotAllowed.rawValue)
        XCTAssertEqual(NotificationProblem(error), .denied)
    }

    func testOtherErrorsAreReportedWithTheirDescription() {
        let error = NSError(domain: NSCocoaErrorDomain, code: 4097, userInfo: [NSLocalizedDescriptionKey: "connection lost"])
        XCTAssertEqual(NotificationProblem(error), .failed("connection lost"))
        let other = NSError(domain: UNErrorDomain, code: UNError.Code.notificationInvalidNoContent.rawValue)
        XCTAssertNotEqual(NotificationProblem(other), .denied)
    }

    // MARK: - NotificationHealth

    func testALostNotificationSurvivesPermissionBeingGranted() {
        var health = NotificationHealth()
        health.sendFailed(.failed("x")) // while macOS's prompt is still open
        health.permissionAnswered(nil)
        health.permissionChecked(denied: false)
        XCTAssertEqual(health.problem, .failed("x"))
    }

    func testTestingAgainClearsALostNotification() {
        var health = NotificationHealth()
        health.sendFailed(.failed("x"))
        health.testStarted()
        XCTAssertNil(health.problem)
        health.sendFailed(.failed("y"))
        XCTAssertEqual(health.problem, .failed("y"))
    }

    func testTurnedOffIsShownFirstAndClearsWhenTurnedOn() {
        var health = NotificationHealth()
        health.sendFailed(.failed("x"))
        health.sendFailed(.denied)
        XCTAssertEqual(health.problem, .denied)
        health.testStarted() // testing doesn't turn them on
        XCTAssertEqual(health.problem, .denied)
        health.permissionChecked(denied: false)
        XCTAssertNil(health.problem)
    }

    func testAFailedPermissionRequestIsShown() {
        var health = NotificationHealth()
        health.permissionAnswered(.failed("x"))
        health.permissionChecked(denied: false)
        XCTAssertEqual(health.problem, .failed("x"))
        health.permissionAnswered(.denied)
        XCTAssertEqual(health.problem, .denied)
    }
}
