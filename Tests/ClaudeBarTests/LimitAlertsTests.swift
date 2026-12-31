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
        let alerts = LimitAlerts(product: "Codex", namesProduct: { false }, send: { title, _ in sent.append(title) })
        alerts.check(weekly(99), settings: all)
        alerts.check(weekly(99.6), settings: all)
        XCTAssertEqual(sent.count, 0)
        alerts.check(weekly(100), settings: all)
        alerts.check(weekly(100), settings: all)
        XCTAssertEqual(sent.count, 1)
    }

    func testSessionLimitUsesSessionWording() {
        let title = L("notification.limit_title")
        let body = L("notification.session_limit_body", "session")
        XCTAssertEqual(sent(both(session: 99, weekly: 10), both(session: 100, weekly: 10)),
                       ["\(title): \(body)"])
    }

    func testAnotherAccountIsNotComparedWithTheLast() {
        var sent: [String] = []
        let alerts = LimitAlerts(product: "Codex", namesProduct: { false }, send: { title, _ in sent.append(title) })
        alerts.check(weekly(10), settings: all)
        alerts.reset()
        alerts.check(weekly(98), settings: all)
        XCTAssertEqual(sent.count, 0)
    }

    // MARK: - Session resets (#16)

    private func both(session: Double, weekly: Double) -> [LimitAlerts.Tracked] {
        [.init(key: "session", name: "session", bucket: UsageBucket(utilization: session, resetsAt: nil), within: "weekly"),
         .init(key: "weekly", name: "week", bucket: UsageBucket(utilization: weekly, resetsAt: nil))]
    }

    /// What's sent when the limits go from one state to the next, as "title: body"
    private func sent(_ states: [LimitAlerts.Tracked]...) -> [String] {
        var sent: [String] = []
        let alerts = LimitAlerts(product: "Codex", namesProduct: { false }, send: { sent.append("\($0): \($1)") })
        for state in states { alerts.check(state, settings: all) }
        return sent
    }

    private func reset(_ name: String) -> String {
        "\(L("notification.reset_title")): \(L("notification.reset_body", name))"
    }

    func testSessionResetIsNotAnnouncedWhileTheWeekIsUsedUp() {
        XCTAssertEqual(sent(both(session: 60, weekly: 100), both(session: 0, weekly: 100)), [])
        // The week's own reset is the one that matters
        XCTAssertEqual(sent(both(session: 60, weekly: 100), both(session: 0, weekly: 100), both(session: 0, weekly: 0)),
                       [reset("week")])
    }

    func testSessionResetIsAnnouncedWhenItHelps() {
        XCTAssertEqual(sent(both(session: 60, weekly: 99), both(session: 0, weekly: 99)), [reset("session")])
        // Shown as 100%, but not used up
        XCTAssertEqual(sent(both(session: 60, weekly: 99.6), both(session: 0, weekly: 99.6)), [reset("session")])
        XCTAssertEqual(sent(both(session: 60, weekly: 100), both(session: 0, weekly: 0)), [reset("session"), reset("week")])
        // No weekly limit reported
        XCTAssertEqual(sent([both(session: 60, weekly: 0)[0]], [both(session: 0, weekly: 0)[0]]), [reset("session")])
    }

    // MARK: - Menu bar (#13)

    func testUnknownUsageIsNotShownAsZero() {
        XCTAssertNil(UsageBucket(utilization: nil, resetsAt: nil).knownPercent)
        XCTAssertEqual(UsageBucket(utilization: 0, resetsAt: nil).knownPercent, 0)
        XCTAssertEqual(UsageBucket(utilization: 41.6, resetsAt: nil).knownPercent, 42)
    }

    // MARK: - Product name (#20)

    func testTitleNamesTheProductOnlyWhenBothAreInUse() {
        var sent: [String] = []
        var both = false
        let alerts = LimitAlerts(product: "Codex", namesProduct: { both }, send: { title, _ in sent.append(title) })
        alerts.check(weekly(98), settings: all)
        alerts.check(weekly(100), settings: all)
        both = true // asked each time: the other product can be switched on later
        alerts.check(weekly(98), settings: all)
        alerts.check(weekly(100), settings: all)
        let title = L("notification.limit_title")
        XCTAssertEqual(sent, [title, "Codex: \(title)"])
    }
}
