import SwiftUI
import ServiceManagement

/// Menü çubuğu penceresi: kullanım limitleri, ayarlar ve hakkında panelleri
struct UsageView: View {
    @Environment(UsageService.self) private var service
    @Environment(CodexService.self) private var codex
    @State private var showSettings = false
    @State private var showAbout = false
    /// The panels are taller than the screen allows, so they really have to scroll
    @State private var panelsOverflow = false
    /// The path field's text; applied on Return, so half-typed paths aren't tried
    @State private var codexPathDraft = ""

    /// Bir kullanım satırının görünüm verisi; hangi API alanından geldiği burada önemsizdir
    private struct LimitRow: Identifiable {
        let id: String
        let title: String
        let subtitle: String?
        let bucket: UsageBucket
    }

    private func barColor(for percent: Int) -> Color {
        switch percent {
        case 0..<50: return .green
        case 50..<75: return .yellow
        case 75..<100: return .orange
        default: return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The footer stays put; what's above it scrolls when the screen is too short
            CappedHeight(maxHeight: maxPanelHeight) {
                ScrollView(.vertical) {
                    // Not onGeometryChange, which needs the Xcode 16 SDK to build
                    panels.background(GeometryReader { geo in
                        Color.clear.onChange(of: geo.size.height > maxPanelHeight + 0.5, initial: true) { _, overflow in
                            panelsOverflow = overflow
                        }
                    })
                }
                .scrollBounceBehavior(.basedOnSize)
                // While the window grows or shrinks, the content is briefly taller than it.
                // Left alone, the scrollbar would flash each time a panel opens or closes.
                .scrollIndicators(panelsOverflow ? .automatic : .never)
            }
            footer
        }
        .frame(minWidth: 340, idealWidth: 340)
        .fixedSize(horizontal: true, vertical: false)
        .id(service.languageRefreshID)
    }

    /// The screen below the menu bar, less room for the footer and the window's margins
    private var maxPanelHeight: CGFloat {
        max(200, (NSScreen.main?.visibleFrame.height ?? 800) - 60)
    }

    private var panels: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let usage = service.usage {
                // The numbers below are old: say why, instead of only showing them
                if service.isStale {
                    staleBanner
                    divider
                }
                sectionHeader(L("section.plan_usage"), plan: service.planType)
                if let bucket = usage.fiveHour, bucket.hasData {
                    usageRow(
                        title: L("usage.current_session"),
                        subtitle: bucket.resetText(style: .relative),
                        bucket: bucket
                    )
                }

                let weekly = weeklyRows(for: usage)
                if !weekly.isEmpty {
                    divider
                    sectionHeader(L("section.weekly"))
                    ForEach(weekly) { row in
                        usageRow(title: row.title, subtitle: row.subtitle, bucket: row.bucket)
                    }
                }

                if let credit = usage.oneTimeCredit, credit.hasData {
                    divider
                    sectionHeader(L("section.credits"))
                    usageRow(
                        title: L("usage.one_time_credit"),
                        subtitle: credit.resetText(style: .expires),
                        bucket: credit
                    )
                }

                if let extra = usage.extraUsage, extra.isVisible {
                    divider
                    sectionHeader(L("section.extra_usage"))
                    extraUsageRow(extra)
                }

            } else if let error = service.error {
                errorView(error)
            } else {
                loadingView
            }

            if codex.isVisible {
                divider
                codexSection
            }

            divider

            if showSettings {
                settingsPanel
                divider
            }

            if showAbout {
                aboutPanel
                divider
            }
        }
        .frame(minWidth: 340, alignment: .leading)
    }

    // MARK: - Weekly Rows

    /// Haftalık bölümün satırları. Sıra Claude Code'un /usage ekranıyla aynı:
    /// tüm modeller, Sonnet, Opus (yalnızca kullanıldıysa), sonra limits[] içindeki model kovaları.
    private func weeklyRows(for usage: UsageResponse) -> [LimitRow] {
        var rows: [LimitRow] = []

        if let bucket = usage.sevenDay, bucket.hasData {
            rows.append(LimitRow(
                id: "seven_day",
                title: L("usage.all_models"),
                subtitle: bucket.resetText(style: .absolute),
                bucket: bucket
            ))
        }

        if let bucket = usage.sevenDaySonnet, bucket.hasData {
            rows.append(LimitRow(
                id: "seven_day_sonnet",
                title: L("usage.sonnet_only"),
                subtitle: bucket.percent == 0 ? L("usage.sonnet_not_used") : bucket.resetText(style: .absolute),
                bucket: bucket
            ))
        }

        if let bucket = usage.sevenDayOpus, bucket.hasData, bucket.percent > 0 {
            rows.append(LimitRow(
                id: "seven_day_opus",
                title: L("usage.opus_only"),
                subtitle: bucket.resetText(style: .absolute),
                bucket: bucket
            ))
        }

        for limit in usage.modelLimits {
            guard let name = limit.modelName else { continue }
            rows.append(LimitRow(
                id: "model:\(name.lowercased())",
                title: L("usage.model_only", name),
                subtitle: limit.bucket.resetText(style: .absolute),
                bucket: limit.bucket
            ))
        }

        return rows
    }

    // MARK: - Codex

    @ViewBuilder
    private var codexSection: some View {
        sectionHeader(
            L("codex.section"),
            plan: PlanBadge.text(subscriptionType: codex.limits?.snapshot.planType, rateLimitTier: nil)
        )
        if let limits = codex.limits {
            if let bucket = limits.session?.bucket {
                usageRow(
                    title: L("usage.current_session"),
                    subtitle: bucket.resetText(style: .relative),
                    bucket: bucket
                )
            }
            if let bucket = limits.weekly?.bucket {
                usageRow(
                    title: L("codex.weekly"),
                    subtitle: bucket.resetText(style: .absolute),
                    bucket: bucket
                )
            }
            if limits.session == nil, limits.weekly == nil {
                codexNote(L("codex.no_limits"))
            }
        }
        if let error = codex.error {
            codexNote(error, detail: codex.errorDetail)
        } else if codex.limits == nil {
            loadingView
        }
    }

    private func codexNote(_ message: String, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let detail {
                errorDetailText(detail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - Section Header

    private func sectionHeader(_ title: String, plan: String? = nil) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13, weight: .semibold))

            Spacer()

            if let plan {
                planBadge(plan)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    // MARK: - Plan Badge

    private func planBadge(_ plan: String) -> some View {
        Text(L("plan.badge", plan))
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.accentColor)
            .clipShape(Capsule())
    }

    // MARK: - Usage Row

    private func usageRow(title: String, subtitle: String?, bucket: UsageBucket) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 13))
                    .frame(width: 100, alignment: .leading)

                progressBar(percent: bucket.percent)

                Text(L("usage.percent_used", bucket.percent))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }

            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - Extra Usage Row

    private func extraUsageRow(_ extra: ExtraUsage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Text(L("usage.spent", extra.usedAmount))
                    .font(.system(size: 13))
                    .frame(width: 100, alignment: .leading)

                progressBar(percent: extra.percent)

                Text(L("usage.percent_used", extra.percent))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }

            // Kapatılmışsa gerekçe, açıksa sıfırlanma tarihi ve limit
            Text(extra.disabledReasonText ?? L("usage.resets_limit", extra.resetDateText(), extra.limitAmount))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - Progress Bar

    private func progressBar(percent: Int) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(.primary.opacity(0.1))
                RoundedRectangle(cornerRadius: 4)
                    .fill(barColor(for: percent))
                    .frame(width: max(4, geo.size.width * CGFloat(min(percent, 100)) / 100))
            }
        }
        .frame(height: 8)
    }

    // MARK: - Divider

    private var divider: some View {
        Rectangle()
            .fill(.primary.opacity(0.1))
            .frame(height: 1)
            .padding(.vertical, 8)
    }

    // MARK: - About Panel

    private var versionText: String {
        // Paket dışında (swift run) Info.plist yoktur; "dev" göstermek yanlış sürüm göstermekten iyidir
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return "v\(version ?? "dev")"
    }

    private var aboutPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("about.title"))
                .font(.system(size: 13, weight: .semibold))

            Text(L(codex.isVisible ? "about.description_codex" : "about.description"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Text(L("about.created_by"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                if let url = URL(string: "https://github.com/kemalasliyuksek") {
                    Link(destination: url) {
                        HStack(spacing: 6) {
                            Image(systemName: "person.fill")
                                .font(.system(size: 10))
                            Text("Kemal Aslıyüksek")
                                .font(.system(size: 12, weight: .medium))
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.primary)
                }
            }

            HStack(spacing: 12) {
                if let url = URL(string: "https://github.com/kemalasliyuksek/claudebar") {
                    Link(destination: url) {
                        HStack(spacing: 4) {
                            Image(systemName: "link")
                                .font(.system(size: 10))
                            Text(L("about.github"))
                                .font(.system(size: 11))
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }

                if let url = URL(string: "https://github.com/kemalasliyuksek/claudebar/issues") {
                    Link(destination: url) {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.bubble")
                                .font(.system(size: 10))
                            Text(L("about.report_issue"))
                                .font(.system(size: 11))
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Text(versionText)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - Settings Panel

    /// ClaudeBar's own page in System Settings > Notifications
    private static let notificationSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "")"
    )

    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("settings.title"))
                .font(.system(size: 13, weight: .semibold))

            SettingsRow(title: L("settings.launch_at_login")) {
                Toggle("", isOn: Binding(
                    get: { SMAppService.mainApp.status == .enabled },
                    set: { newValue in
                        try? newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            SettingsRow(title: L("settings.show_percentage")) {
                Toggle("", isOn: Binding(
                    get: { service.showPercentage },
                    set: { service.showPercentage = $0 }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            SettingsRow(title: L("settings.language")) {
                Picker("", selection: Binding(
                    get: { service.appLanguage },
                    set: { service.appLanguage = $0 }
                )) {
                    ForEach(AppLanguage.allCases, id: \.self) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 100)
            }

            SettingsRow(title: L("settings.refresh_interval")) {
                Picker("", selection: Binding(
                    get: { service.refreshInterval },
                    set: { service.refreshInterval = $0 }
                )) {
                    Text(L("interval.30s")).tag(30)
                    Text(L("interval.1m")).tag(60)
                    Text(L("interval.2m")).tag(120)
                    Text(L("interval.5m")).tag(300)
                }
                .pickerStyle(.menu)
                .frame(width: 70)
            }

            if codex.showsSettings {
                SettingsRow(title: L("settings.codex_show")) {
                    Toggle("", isOn: Binding(
                        get: { codex.isEnabled },
                        set: { codex.isEnabled = $0 }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }

                if codex.isEnabled {
                    SettingsRow(title: L("settings.codex_path")) {
                        TextField(L("settings.codex_path_auto"), text: $codexPathDraft)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11))
                            .frame(width: 180)
                            .onAppear { codexPathDraft = codex.binaryPath }
                            .onSubmit {
                                codex.binaryPath = codexPathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                    }
                }
            }

            Divider()
                .padding(.vertical, 2)

            HStack {
                Text(L("settings.notifications"))
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Button(L("settings.test")) {
                    service.sendTestNotification()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            switch service.notificationProblem {
            case .denied:
                HStack {
                    Text(L("settings.notifications_denied"))
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(L("settings.notifications_open")) {
                        if let url = Self.notificationSettingsURL { NSWorkspace.shared.open(url) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            case .failed(let detail):
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("settings.notifications_failed"))
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    errorDetailText(detail)
                }
            case nil:
                EmptyView()
            }

            SettingsRow(title: L("settings.notify_50")) {
                Toggle("", isOn: Binding(
                    get: { service.notifyAt50 },
                    set: { service.notifyAt50 = $0 }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            SettingsRow(title: L("settings.notify_75")) {
                Toggle("", isOn: Binding(
                    get: { service.notifyAt75 },
                    set: { service.notifyAt75 = $0 }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            SettingsRow(title: L("settings.notify_limit")) {
                Toggle("", isOn: Binding(
                    get: { service.notifyAt100 },
                    set: { service.notifyAt100 = $0 }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            SettingsRow(title: L("settings.notify_reset")) {
                Toggle("", isOn: Binding(
                    get: { service.notifyOnReset },
                    set: { service.notifyOnReset = $0 }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .task { await service.updateNotificationStatus() }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 6) {
            if let date = service.lastUpdate {
                Text(L("footer.last_updated", relativeTime(from: date)))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showAbout.toggle()
                    if showAbout { showSettings = false }
                }
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(showAbout ? .primary : .secondary)
            .focusable(false)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showSettings.toggle()
                    if showSettings { showAbout = false }
                }
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(showSettings ? .primary : .secondary)
            .focusable(false)

            Button {
                // Separate tasks: a slow Codex answer shouldn't hold up Claude's
                Task { await service.refresh(force: true) }
                Task { await codex.refresh(force: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .focusable(false)

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .focusable(false)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private func relativeTime(from date: Date) -> String {
        let seconds = Int(Date().timeIntervalSince(date))
        if seconds < 60 {
            return L("footer.less_than_minute")
        } else if seconds < 3600 {
            let mins = seconds / 60
            let key = mins == 1 ? "footer.minute_ago" : "footer.minutes_ago"
            return L(key, mins)
        } else {
            let hrs = seconds / 3600
            let key = hrs == 1 ? "footer.hour_ago" : "footer.hours_ago"
            return L(key, hrs)
        }
    }

    // MARK: - Loading / Error

    private var loadingView: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(L("loading"))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .padding(20)
    }

    private var staleBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 13))
            VStack(alignment: .leading, spacing: 2) {
                Text(L("status.stale_title"))
                    .font(.system(size: 12, weight: .semibold))
                Text(service.error ?? L("status.stale_no_update"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if service.error != nil, let detail = service.errorDetail {
                    errorDetailText(detail)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.08))
    }

    private func errorView(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = service.errorDetail {
                errorDetailText(detail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    /// The technical part of an error, small and selectable so it can be copied into an issue
    private func errorDetailText(_ detail: String) -> some View {
        Text(detail)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

// MARK: - Capped Height

/// Gives its one child the height it asks for, up to `maxHeight`. A plain
/// `frame(maxHeight:)` would stretch a ScrollView to the maximum even with little in it.
private struct CappedHeight: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: ideal.width, height: min(ideal.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

// MARK: - Settings Row

private struct SettingsRow<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
            Spacer()
            content()
        }
    }
}
