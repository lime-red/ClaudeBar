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
}
