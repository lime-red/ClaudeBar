import SwiftUI

/// Menu bar application for monitoring Claude and Codex usage limits
@main
struct ClaudeBarApp: App {
    @State private var service: UsageService
    @State private var codex: CodexService

    init() {
        let notifier = Notifier()
        // Each asks whether the other is in use, so the first gets its answer set afterwards
        var codexInUse: () -> Bool = { false }
        let service = UsageService(notifier: notifier, codexInUse: { codexInUse() })
        let codex = CodexService(
            alerts: LimitAlerts(product: "Codex", namesProduct: { service.hasClaudeLogin }, notifier: notifier),
            thresholdSettings: { service.thresholdSettings }
        )
        codexInUse = { codex.isVisible }
        _service = State(initialValue: service)
        _codex = State(initialValue: codex)
    }

    var body: some Scene {
        MenuBarExtra {
            UsageView()
                .environment(service)
                .environment(codex)
        } label: {
            menuBarLabel
        }
        .menuBarExtraStyle(.window)
    }
    
    /// Menu bar icon with current session usage percentage
    private var menuBarLabel: some View {
        // A warning icon while the numbers aren't updating (refresh failing, login expired),
        // so it shows without opening the menu or restarting the app
        let attention = service.isStale || (service.usage == nil && service.error != nil)
        return HStack(spacing: 3) {
            Image(systemName: attention || codex.isStale ? "exclamationmark.triangle" : "gauge.medium")

            if service.showPercentage,
               let text = MenuBarText.make(claude: service.usage?.menuBarPercent, codex: codex.menuBarPercent) {
                Text(text)
                    .font(.caption2)
                    .monospacedDigit()
                    .opacity(attention ? 0.5 : 1)
            }
        }
    }
}

/// The text beside the menu bar icon. One string, because MenuBarExtra labels may not
/// show several separate text views.
enum MenuBarText {
    /// The number for one product: the session, unless the week is used up. Then nothing
    /// is left to use, whatever the session says. Without a session window, the week.
    static func percent(session: UsageBucket?, weekly: UsageBucket?) -> Int? {
        // The raw value, like LimitAlerts: 99.6 rounds to 100 but isn't used up
        if let weekly, let used = weekly.utilization, used >= 100 { return weekly.percent }
        return session?.knownPercent ?? weekly?.knownPercent
    }

    static func make(claude: Int?, codex: Int?) -> String? {
        switch (claude, codex) {
        case (let claude?, let codex?): return "C \(claude)% · X \(codex)%"
        case (let claude?, nil): return "\(claude)%"
        case (nil, let codex?): return "X \(codex)%"
        case (nil, nil): return nil
        }
    }
}
