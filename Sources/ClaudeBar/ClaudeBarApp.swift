import SwiftUI

/// Menu bar application for monitoring Claude usage limits
@main
struct ClaudeBarApp: App {
    @State private var service = UsageService()
    
    var body: some Scene {
        MenuBarExtra {
            UsageView()
                .environment(service)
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
            Image(systemName: attention ? "exclamationmark.triangle" : "gauge.medium")

            if service.showPercentage, let percent = service.usage?.fiveHour?.percent {
                Text("\(percent)%")
                    .font(.caption2)
                    .monospacedDigit()
                    .opacity(attention ? 0.5 : 1)
            }
        }
    }
}
