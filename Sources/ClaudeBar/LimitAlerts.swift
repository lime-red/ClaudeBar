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

    private let product: String
    /// Whether the other product is in use too, so the title has to say which one is meant
    private let namesProduct: () -> Bool
    private let send: (_ title: String, _ body: String) -> Void
    private var previous: [String: BucketSnapshot] = [:]

    init(product: String, namesProduct: @escaping () -> Bool, send: @escaping (_ title: String, _ body: String) -> Void) {
        self.product = product
        self.namesProduct = namesProduct
        self.send = send
    }

    convenience init(product: String, namesProduct: @escaping () -> Bool, notifier: Notifier) {
        self.init(product: product, namesProduct: namesProduct, send: { notifier.send(title: $0, body: $1) })
    }

    /// "Codex: Limit Reached", or without the name when there's only one product
    func title(_ key: String) -> String {
        namesProduct() ? "\(product): \(L(key))" : L(key)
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
            let percent = usedUp.contains(item.key) ? 100 : min(item.bucket.percent, 99)
            let snapshot = BucketSnapshot(percent: percent, resetsAt: item.bucket.resetsAt)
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
            send(title("notification.50_title"), L("notification.50_body", item.name))
        case .reached75:
            send(title("notification.75_title"), L("notification.75_body", item.name))
        case .limitReached:
            let body: String
            let key = item.within == nil ? "notification.limit_body" : "notification.session_limit_body"
            if let remaining = item.bucket.remainingText() {
                body = L(key + "_resets", item.name, remaining)
            } else {
                body = L(key, item.name)
            }
            send(title("notification.limit_title"), body)
        case .reset:
            send(title("notification.reset_title"), L("notification.reset_body", item.name))
        }
    }
}
