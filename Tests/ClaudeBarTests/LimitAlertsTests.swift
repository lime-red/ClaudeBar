import XCTest
@testable import ClaudeBar

@MainActor
final class LimitAlertsTests: XCTestCase {

    private let all = ThresholdSettings(at50: true, at75: true, at100: true, onReset: true)

    private func weekly(_ percent: Double) -> [LimitAlerts.Tracked] {
        [.init(key: "codex:weekly", name: "week", bucket: UsageBucket(utilization: percent, resetsAt: nil))]
    }

    func testCrossingALimitNotifiesOnce() {
        var sent: [String] = []
        let alerts = LimitAlerts(send: { title, _ in sent.append(title) })
        alerts.check(weekly(98), settings: all)
        XCTAssertEqual(sent.count, 0)
        alerts.check(weekly(100), settings: all)
        alerts.check(weekly(100), settings: all)
        XCTAssertEqual(sent.count, 1)
    }

    func testAnotherAccountIsNotComparedWithTheLast() {
        var sent: [String] = []
        let alerts = LimitAlerts(send: { title, _ in sent.append(title) })
        alerts.check(weekly(10), settings: all)
        alerts.reset()
        alerts.check(weekly(98), settings: all)
        XCTAssertEqual(sent.count, 0)
    }
}
