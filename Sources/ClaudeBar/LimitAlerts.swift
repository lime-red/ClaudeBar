import Foundation

/// Compares each limit with the previous poll and sends the threshold notifications.
/// Use one instance per service: every check replaces the whole history, so a shared one
/// would forget the other service's limits.
@MainActor
final class LimitAlerts {
    struct Tracked {
        let key: String
        let name: String
        let bucket: UsageBucket
        /// Key of a limit that also has to have room before this one is any use: a fresh
        /// session doesn't help while the week is used up
        var within: String?
    }

    private let send: (_ title: String, _ body: String) -> Void
    private var previous: [String: BucketSnapshot] = [:]

    init(send: @escaping (_ title: String, _ body: String) -> Void) {
        self.send = send
    }

    convenience init(notifier: Notifier) {
        self.init(send: { notifier.send(title: $0, body: $1) })
    }

    /// Forgets the history, so numbers from another account aren't compared with it
    func reset() {
        previous.removeAll()
    }

    func check(_ tracked: [Tracked], settings: ThresholdSettings) {
        var next: [String: BucketSnapshot] = [:]
        // Not `percent`: that rounds 99.6 up, while there's still something left
        let usedUp = Set(tracked.filter { ($0.bucket.utilization ?? 0) >= 100 }.map(\.key))
        for item in tracked {
            let snapshot = BucketSnapshot(percent: item.bucket.percent, resetsAt: item.bucket.resetsAt)
            for event in UsageThresholds.events(previous: previous[item.key], current: snapshot, settings: settings) {
                // Not worth announcing; the outer limit's own reset will be
                if event == .reset, let outer = item.within, usedUp.contains(outer) { continue }
                deliver(event, for: item)
            }
            next[item.key] = snapshot
        }
        previous = next
    }

    private func deliver(_ event: UsageEvent, for item: Tracked) {
        switch event {
        case .reached50:
            send(L("notification.50_title"), L("notification.50_body", item.name))
        case .reached75:
            send(L("notification.75_title"), L("notification.75_body", item.name))
        case .limitReached:
            let body: String
            if let remaining = item.bucket.remainingText() {
                body = L("notification.limit_body_resets", item.name, remaining)
            } else {
                body = L("notification.limit_body", item.name)
            }
            send(L("notification.limit_title"), body)
        case .reset:
            send(L("notification.reset_title"), L("notification.reset_body", item.name))
        }
    }
}
