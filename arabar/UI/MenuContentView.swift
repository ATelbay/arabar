import SwiftUI

enum QuotaWindowVisibility {
    /// An authoritative sibling proves the subscription endpoint answered successfully.
    /// In that case, an empty unknown window was omitted by the provider and should not be
    /// rendered as a permanent `ukwn` lane. JSONL-only snapshots keep both rows because
    /// neither sibling is authoritative.
    static func shouldShow(_ window: WindowSnapshot, sibling: WindowSnapshot) -> Bool {
        let wasOmittedByProvider = window.percentSource == .unknown
            && window.percentUsed == nil
            && window.resetAt == nil
            && window.tokensUsed == 0
            && window.costUSD == 0
        return !(wasOmittedByProvider && sibling.percentSource == .authoritative)
    }
}

enum MenuValueFormatter {
    static func tokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            let millions = Double(count) / 1_000_000
            return String(format: "%.1fM", millions)
        } else if count >= 1_000 {
            let thousands = Double(count) / 1_000
            return String(format: "%.1fk", thousands)
        }
        return "\(count)"
    }

    static func cost(_ usd: Double) -> String {
        String(format: "$%.2f", usd)
    }
}

struct MenuContentView: View {
    @ObservedObject var viewModel: AppViewModel
    @StateObject private var loginItem = LoginItemController()
    @Environment(\.openWindow) private var openWindow
    @AppStorage("display.provider.claude") private var showClaude = true
    @AppStorage("display.provider.openai") private var showOpenAI = true
    @AppStorage("display.provider.gemini") private var showGemini = false
    @AppStorage("display.provider.kimi") private var showKimi = false
    @AppStorage("display.provider.glm") private var showGLM = false

    private var visibleQuotaProviders: [Provider] {
        [showGemini ? Provider.gemini : nil,
         showKimi ? Provider.kimi : nil,
         showGLM ? Provider.glm : nil].compactMap { $0 }
    }

    private let relativeFmt: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // ── Header ──────────────────────────────────────────────────
            Text("arabar")
                .font(.headline)
                .padding(.bottom, 8)

            ScrollView {
                providerSections
            }
            .frame(maxHeight: 460)

            Divider().padding(.vertical, 8)

            // ── Footer ──────────────────────────────────────────────────
            footer
        }
        .padding(12)
        .frame(width: 280)
        .task {
            if viewModel.lastRefreshAt == nil {
                await viewModel.refresh()
            }
        }
    }

    private var providerSections: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showClaude {
                // ── Anthropic primary section ────────────────────────────
                providerSection(
                    icon: "brain",
                    title: viewModel.usesAPIDisplay(for: .claude) ? "Anthropic API" : "Anthropic",
                    snapshot: viewModel.snapshot(for: .claude),
                    status: viewModel.claudeStatus,
                    provider: viewModel.usesAPIDisplay(for: .claude) ? nil : .claude
                )

                // ── Anthropic API secondary section (only when distinct) ─
                if let apiSnap = viewModel.claudeApiSnapshot, !viewModel.usesAPIDisplay(for: .claude) {
                    Divider().padding(.vertical, 4)
                    if viewModel.claudeSnapshot != nil {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                                .font(.caption2)
                            Text("Subscription + API may count same tokens twice")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    providerSection(
                        icon: "bolt.circle",
                        title: "Anthropic API",
                        snapshot: apiSnap,
                        status: nil,
                        provider: nil
                    )
                }
            }

            if showClaude && showOpenAI {
                Divider().padding(.vertical, 8)
            }

            if showOpenAI {
                // ── OpenAI primary section ───────────────────────────────
                providerSection(
                    icon: "message.fill",
                    title: viewModel.usesAPIDisplay(for: .codex) ? "OpenAI API" : "OpenAI",
                    snapshot: viewModel.snapshot(for: .codex),
                    status: viewModel.codexStatus,
                    provider: viewModel.usesAPIDisplay(for: .codex) ? nil : .codex
                )

                // ── OpenAI API secondary section (only when distinct) ────
                if let apiSnap = viewModel.codexApiSnapshot, !viewModel.usesAPIDisplay(for: .codex) {
                    Divider().padding(.vertical, 4)
                    if viewModel.codexSnapshot != nil {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                                .font(.caption2)
                            Text("Subscription + API may count same tokens twice")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    providerSection(
                        icon: "bolt.circle",
                        title: "OpenAI API",
                        snapshot: apiSnap,
                        status: nil,
                        provider: nil
                    )
                }
            }

            ForEach(visibleQuotaProviders, id: \.self) { provider in
                if showClaude || showOpenAI || provider != visibleQuotaProviders.first {
                    Divider().padding(.vertical, 8)
                }
                accountQuotaSection(provider: provider)
            }

            if !showClaude && !showOpenAI && visibleQuotaProviders.isEmpty {
                Text("No providers selected")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Provider section

    private func quotaSectionTitle(for provider: Provider) -> String {
        switch provider {
        case .gemini:
            return AccountQuotaConfiguration.load(provider: .gemini).source == GeminiQuotaSource.antigravity
                ? "Google · Antigravity" : "Google · Gemini CLI"
        case .kimi:
            return "Moonshot · Kimi"
        case .glm:
            return "Z.ai · GLM"
        case .claude, .codex:
            return provider.displayName
        }
    }

    private func accountQuotaSection(provider: Provider) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(quotaSectionTitle(for: provider), systemImage: provider.symbolName)
                .font(.subheadline.weight(.semibold))
            if let snapshot = viewModel.accountQuotas[provider] {
                ForEach(snapshot.windows) { window in
                    let freshness = window.freshness(generatedAt: snapshot.generatedAt, now: Date())
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(window.label)
                                .lineLimit(2)
                            Spacer()
                            Text(freshness == .expired ? "ukwn" : "\(Int((window.remainingFraction * 100).rounded()))% left")
                                .foregroundColor(freshness == .expired ? .secondary : remainingColor(for: window.remainingFraction))
                        }
                        .font(.caption)
                        if freshness != .expired {
                            ProgressView(value: window.remainingFraction)
                                .tint(remainingColor(for: window.remainingFraction))
                        }
                        if let reset = window.resetAt, reset > Date() {
                            Text(resetIn(reset)).font(.caption2).foregroundColor(.secondary)
                        }
                        if freshness != .fresh {
                            Text(freshness == .expired ? "Expired — refresh to update" : "Cached — updated \(shortAge(since: snapshot.generatedAt, now: Date()))")
                                .font(.caption2).foregroundColor(.orange)
                        }
                    }
                }
            }
            if let error = viewModel.accountQuotaErrors[provider] {
                Text(error).font(.caption).foregroundColor(.orange)
            } else if viewModel.accountQuotas[provider] == nil {
                Text(AccountQuotaConfiguration.load(provider: provider).enabled
                     ? "Waiting for account limits…" : "Connect in Settings → Providers.")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private func providerSection(
        icon: String,
        title: String,
        snapshot: UsageSnapshot?,
        status: StatusInfo?,
        provider: Provider?
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Title row
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundColor(.accentColor)
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
            }

            // Cookie TTL warning
            if let provider,
               let expiry = expiryDate(for: provider),
               let warning = expiryWarning(from: expiry) {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(warning.isCritical ? .red : .orange)
                        .font(.caption2)
                    Text(warning.text)
                        .font(.caption2)
                        .foregroundColor(warning.isCritical ? .red : .orange)
                }
            }

            // Session expired → offer to re-login in the browser arabar reads cookies from.
            if let provider, sessionExpired(for: provider) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: "person.crop.circle.badge.exclamationmark")
                            .foregroundColor(.red)
                            .font(.caption2)
                        Text("Session expired — log in to refresh")
                            .font(.caption2)
                            .foregroundColor(.red)
                    }
                    Button {
                        BrowserLauncher.openLogin(for: provider)
                    } label: {
                        Text("Open \(provider == .codex ? "chatgpt.com" : "claude.ai")…")
                            .font(.caption2)
                    }
                    .buttonStyle(.link)
                    .help(
                        "Opens the site in your configured browser. Logging in refreshes "
                            + "the cookie arabar reads; the next refresh will pick it up."
                    )
                }
            }

            if let snapshot = snapshot {
                if let warning = freshnessWarning(for: snapshot) {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(warning.isCritical ? .red : .orange)
                            .font(.caption2)
                        Text(warning.text)
                            .font(.caption2)
                            .foregroundColor(warning.isCritical ? .red : .orange)
                    }
                }

                if QuotaWindowVisibility.shouldShow(
                    snapshot.sessionWindow,
                    sibling: snapshot.weeklyWindow
                ) {
                    windowRow(label: windowLabel(snapshot.sessionWindow), window: snapshot.sessionWindow, generatedAt: snapshot.generatedAt)
                }
                if QuotaWindowVisibility.shouldShow(
                    snapshot.weeklyWindow,
                    sibling: snapshot.sessionWindow
                ) {
                    windowRow(label: windowLabel(snapshot.weeklyWindow), window: snapshot.weeklyWindow, generatedAt: snapshot.generatedAt)
                }


            } else {
                Text(viewModel.isRefreshing ? "Loading…" : "No usage data available. Check your sources in Settings.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
                if let level = status?.level,
                   level != .operational,
                   level != .unknown,
                   let summary = status?.summary {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                            .font(.caption)
                        Text(summary)
                            .font(.caption)
                            .foregroundColor(.orange)
                            .lineLimit(2)
                    }
                }
        }
    }

    // MARK: - Cookie expiry warning helpers

    private func expiryDate(for provider: Provider) -> Date? {
        switch provider {
        case .claude: return viewModel.claudeCookieExpiresAt
        case .codex:  return viewModel.codexCookieExpiresAt
        case .gemini, .kimi, .glm: return nil
        }
    }

    private func sessionExpired(for provider: Provider) -> Bool {
        switch provider {
        case .claude: return viewModel.claudeSessionExpired
        case .codex:  return viewModel.codexSessionExpired
        case .gemini, .kimi, .glm: return false
        }
    }

    private func expiryWarning(from expiry: Date) -> (text: String, isCritical: Bool)? {
        let delta = expiry.timeIntervalSinceNow
        guard delta >= 0 else { return nil }
        let hours = delta / 3600
        if hours < 1 {
            let minutes = Int(delta / 60)
            return ("Session expires in \(minutes)m", true)
        } else if hours < 24 {
            return ("Session expires in \(Int(hours))h", true)
        } else if hours < 72 {
            let days = Int(hours / 24)
            return ("Session expires in \(days) day\(days == 1 ? "" : "s")", false)
        }
        return nil
    }

    // MARK: - Snapshot freshness warning helpers

    private func freshnessWarning(for snapshot: UsageSnapshot) -> (text: String, isCritical: Bool)? {
        let now = Date()
        guard let freshness = SnapshotFreshnessPolicy.freshness(of: snapshot, now: now), freshness != .fresh else {
            return nil
        }
        let prefix = freshness == .expired ? "Expired" : "Stale"
        return ("\(prefix) · updated \(shortAge(since: snapshot.generatedAt, now: now))", freshness == .expired)
    }

    private func shortAge(since date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        let days = hours / 24
        if days == 1 { return "yesterday" }
        return "\(days)d ago"
    }

    // MARK: - Window row (progress bar + labels)

    @ViewBuilder
    private func windowRow(label: String, window: WindowSnapshot, generatedAt: Date) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(width: 20, alignment: .leading)

                ProgressView(value: barFillValue(for: window, generatedAt: generatedAt))
                    .tint(progressBarColor(for: window, generatedAt: generatedAt))
                    .frame(maxWidth: .infinity)

                percentLabel(for: window, generatedAt: generatedAt)
                    .frame(width: 34, alignment: .trailing)
            }

            HStack {
                Spacer().frame(width: 24)
                Text(
                    "\(MenuValueFormatter.tokens(window.tokensUsed)) tokens · "
                        + MenuValueFormatter.cost(window.costUSD)
                )
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Spacer()
                if let resetAt = window.resetAt {
                    Text(resetIn(resetAt))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func percentLabel(for window: WindowSnapshot, generatedAt: Date) -> some View {
        let now = Date()
        if SnapshotFreshnessPolicy.shouldSuppressPercent(for: window, generatedAt: generatedAt, now: now) {
            Text("ukwn")
                .font(.caption)
                .foregroundColor(.secondary)
                .help("Cached usage data expired. Refresh to update.")
        } else if window.percentSource == .authoritative, let pct = window.percentUsed {
            let remaining = 1.0 - pct
            Text("\(Int((remaining * 100).rounded()))%")
                .font(.caption)
                .foregroundColor(remainingColor(for: remaining))
        } else {
            Text("ukwn")
                .font(.caption)
                .foregroundColor(.secondary)
                .help("Subscription limit unknown — enable browser cookies in Settings for an accurate %.")
        }
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Row 1: toggle + last refresh time
            HStack {
                Toggle("Launch at Login", isOn: Binding(
                    get: { loginItem.isEnabled },
                    set: { _ in loginItem.toggle() }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)

                Spacer()

                if let last = viewModel.lastRefreshAt {
                    Text("Updated \(relativeFmt.localizedString(for: last, relativeTo: Date()))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .help("Last successful usage refresh. Failed refresh attempts do not update this time.")
                } else {
                    Text("Not yet refreshed")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .help("No usage refresh has completed successfully yet.")
                }
            }

            if let error = viewModel.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Row 2: action buttons (left-clustered)
            HStack {
                Button {
                    Task { await viewModel.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .disabled(viewModel.isRefreshing)
                .help("Refresh now")

                Button("Settings…") {
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut(",")

                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)

                Spacer()
            }
        }
    }

    // MARK: - Helpers

    private func windowLabel(_ window: WindowSnapshot) -> String {
        window.durationHours % 24 == 0 ? "\(window.durationHours / 24)d" : "\(window.durationHours)h"
    }

    private func remainingColor(for remaining: Double) -> Color {
        switch Int((remaining * 100).rounded()) {
        case 31...: return .accentColor
        case 10...30: return .orange
        default: return .red
        }
    }

    private func progressBarColor(for window: WindowSnapshot, generatedAt: Date) -> Color {
        if !SnapshotFreshnessPolicy.shouldSuppressPercent(for: window, generatedAt: generatedAt, now: Date()),
           window.percentSource == .authoritative,
           let used = window.percentUsed {
            return remainingColor(for: 1.0 - used)
        }
        return Color.secondary.opacity(0.3)
    }

    // Bar fill represents remaining (shrinks as usage grows), matching the "X% left" framing.
    private func barFillValue(for window: WindowSnapshot, generatedAt: Date) -> Double {
        guard !SnapshotFreshnessPolicy.shouldSuppressPercent(for: window, generatedAt: generatedAt, now: Date()),
              let used = window.percentUsed else { return 0 }
        return max(0, min(1.0 - used, 1.0))
    }

    private func resetIn(_ date: Date) -> String {
        let now = Date()
        guard date > now else { return "reset" }
        let comps = Calendar.current.dateComponents([.day, .hour, .minute], from: now, to: date)
        let days = comps.day ?? 0
        let hours = comps.hour ?? 0
        let minutes = comps.minute ?? 0
        if days >= 1 {
            return "in \(days)d \(hours)h"
        } else if hours >= 1 {
            return "in \(hours)h \(minutes)m"
        } else {
            return "in \(max(minutes, 0))m"
        }
    }
}
