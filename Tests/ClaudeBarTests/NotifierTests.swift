import UserNotifications
import XCTest
@testable import ClaudeBar

final class NotifierTests: XCTestCase {

    func testNotAllowedErrorMeansTheUserTurnedNotificationsOff() {
        // What macOS returns after the prompt was declined, as it arrives from the system
        let error = NSError(domain: UNErrorDomain, code: UNError.Code.notificationsNotAllowed.rawValue)
        XCTAssertTrue(Notifier.isDenial(error))
    }

    func testOtherErrorsAreNotADenial() {
        XCTAssertFalse(Notifier.isDenial(NSError(domain: UNErrorDomain, code: UNError.Code.notificationInvalidNoContent.rawValue)))
        XCTAssertFalse(Notifier.isDenial(URLError(.timedOut)))
    }
}
