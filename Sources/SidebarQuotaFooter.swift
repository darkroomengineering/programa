import SwiftUI

extension ProviderUsageProvider {
    var localizedDisplayName: String {
        switch self {
        case .claude:
            String(localized: "sidebar.usage.provider.claude", defaultValue: "Claude")
        case .codex:
            String(localized: "sidebar.usage.provider.codex", defaultValue: "OpenAI")
        case .antigravity:
            String(localized: "sidebar.usage.provider.antigravity", defaultValue: "Antigravity")
        }
    }
}

struct SidebarQuotaPresentation {
    struct Failure: Identifiable, Equatable {
        let provider: ProviderUsageProvider
        let message: String

        var id: ProviderUsageProvider { provider }
    }

    let availableSnapshots: [ProviderUsageSnapshot]
    let failures: [Failure]

    var showsEmptyState: Bool {
        availableSnapshots.isEmpty && failures.isEmpty
    }

    init(results: [ProviderUsageResult]) {
        availableSnapshots = results.compactMap { result in
            guard case let .available(snapshot) = result else { return nil }
            return snapshot
        }
        failures = results.compactMap { result in
            guard case let .failed(provider, message) = result else { return nil }
            return Failure(provider: provider, message: message)
        }
    }
}

/// Provider usage content hosted by the sidebar footer's on-demand popover.
struct SidebarQuotaFooter: View {
    @ObservedObject var store: ProviderUsageStore

    private var presentation: SidebarQuotaPresentation {
        SidebarQuotaPresentation(results: store.results)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if store.results.isEmpty, !store.fleetState.isVisible, store.isRefreshing {
                        loadingState
                    } else {
                        if presentation.showsEmptyState && !store.fleetState.isVisible {
                            emptyState
                        }

                        ForEach(presentation.availableSnapshots, id: \.provider) { snapshot in
                            if snapshot.provider != presentation.availableSnapshots.first?.provider {
                                Divider()
                            }
                            providerSection(snapshot)
                        }

                        ForEach(presentation.failures) { failure in
                            if !presentation.availableSnapshots.isEmpty || failure.provider != presentation.failures.first?.provider {
                                Divider()
                            }
                            failureSection(provider: failure.provider, message: failure.message)
                        }

                        if store.fleetState.isVisible {
                            if !presentation.availableSnapshots.isEmpty || !presentation.failures.isEmpty {
                                Divider()
                            }
                            fleetSection(store.fleetState)
                        }

                        if !presentation.availableSnapshots.isEmpty, store.engineSyncState != .idle {
                            Divider()
                            engineSyncFooter
                        }
                    }
                }
                .padding(14)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .overlay(alignment: .topTrailing) {
            if (store.isRefreshing || store.fleetState.isLoading),
               (!store.results.isEmpty || store.fleetState.isVisible) {
                ProgressView()
                    .controlSize(.mini)
                    .padding(14)
                    .accessibilityLabel(
                        String(localized: "sidebar.usage.refreshing", defaultValue: "Refreshing usage")
                    )
            }
        }
        .frame(width: 280)
        // The limit sits inside `fixedSize` so the scroll view gets the limited
        // height. The other way round it takes its full height and can't scroll.
        .frame(maxHeight: Self.maxHeight, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The popover opens beside the sidebar of the key window, so that window's
    /// screen decides how tall it can get. The margin leaves room for the
    /// popover's own frame and a gap at the screen edges.
    private static var maxHeight: CGFloat {
        let screenMargin: CGFloat = 40
        guard let screen = NSScreen.main else { return 480 }
        return max(screen.visibleFrame.height - screenMargin, 240)
    }

    @ViewBuilder
    private var engineSyncFooter: some View {
        switch store.engineSyncState {
        case .idle:
            EmptyView()
        case .synced(let syncedAt):
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 10))
                Text(
                    String.localizedStringWithFormat(
                        String(
                            localized: "sidebar.usage.engine.autoSynced",
                            defaultValue: "Synced for Engine · %@"
                        ),
                        syncedAt.formatted(date: .omitted, time: .shortened)
                    )
                )
                .font(.system(size: 10))
                .lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .help(
                String(
                    localized: "sidebar.usage.engine.autoSyncHelp",
                    defaultValue: "Local quota readings sync automatically to ~/.engine/programa-capacity.json. Engine verifies accounts before running audits."
                )
            )
        case .failed:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(
                    String(
                        localized: "sidebar.usage.engine.failed",
                        defaultValue: "Could not save. Check that ~/.engine is a private directory."
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(String(localized: "common.retry", defaultValue: "Retry")) {
                    store.retryEngineCapacitySync()
                }
                .controlSize(.small)
                .disabled(store.isRefreshing)
            }
        }
    }

    private var loadingState: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(String(localized: "sidebar.usage.loading", defaultValue: "Loading usage…"))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 80, alignment: .center)
        .accessibilityElement(children: .combine)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "sidebar.usage.empty.title", defaultValue: "No usage available"))
                .font(.system(size: 12, weight: .semibold))
            Text(
                String(
                    localized: "sidebar.usage.empty.subtitle",
                    defaultValue: "Sign in to a supported provider to view usage."
                )
            )
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func providerSection(_ snapshot: ProviderUsageSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(snapshot.provider.localizedDisplayName)
                    .font(.system(size: 12, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if let summaryText = Self.summaryText(snapshot.summary) {
                    Text(summaryText)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: store.isRefreshing ? 16 : 0)
            }

            ForEach(snapshot.windows) { window in
                usageRow(window)
            }
        }
    }

    private func usageRow(_ window: ProviderUsageWindow) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(window.label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(Self.remainingText(window.usedPercent))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.15))
                    Capsule()
                        .fill(Self.barColor(for: window.usedPercent))
                        .frame(width: proxy.size.width * CGFloat(100 - min(max(window.usedPercent, 0), 100)) / 100)
                }
            }
            .frame(height: 4)

            if let resetsAt = window.resetsAt {
                Text(Self.resetDescription(resetsAt))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(for: window))
    }

    private static func accessibilityLabel(for window: ProviderUsageWindow) -> String {
        guard let resetsAt = window.resetsAt else {
            return String.localizedStringWithFormat(
                String(
                    localized: "sidebar.usage.window.accessibilityNoReset",
                    defaultValue: "%1$@, %2$@"
                ),
                window.label,
                remainingText(window.usedPercent)
            )
        }
        return String.localizedStringWithFormat(
            String(
                localized: "sidebar.usage.window.accessibility",
                defaultValue: "%1$@, %2$@, %3$@"
            ),
            window.label,
            remainingText(window.usedPercent),
            resetDescription(resetsAt)
        )
    }

    private func failureSection(provider: ProviderUsageProvider, message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(provider.localizedDisplayName)
                .font(.system(size: 12, weight: .semibold))
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func fleetSection(_ state: FleetMonitorState) -> some View {
        let snapshot = state.snapshot
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(localized: "sidebar.usage.fleet.title", defaultValue: "Fleet"))
                    .font(.system(size: 12, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if let snapshot {
                    Text(Self.fleetSummaryText(snapshot))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: (store.isRefreshing || state.isLoading) ? 16 : 0)
            }

            if let snapshot {
                ForEach(snapshot.boxes) { box in
                    fleetBoxRow(box)
                }

                ForEach(snapshot.stopped) { box in
                    fleetStoppedRow(box)
                }

                if snapshot.queue.waiting > 0 || snapshot.queue.refused > 0 {
                    fleetQueueRow(snapshot.queue)
                }

                if !snapshot.scopes.isEmpty {
                    fleetScopesRow(snapshot.scopes)
                }
            }

            if case .failed(let message, _) = state {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fleetBoxRow(_ box: FleetStatusSnapshot.Box) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(verbatim: "\(box.provider.capitalized) · \(box.id)")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(
                    String.localizedStringWithFormat(
                        String(localized: "sidebar.usage.fleet.slots", defaultValue: "%1$d/%2$d slots"),
                        box.busySlots,
                        box.slots
                    )
                )
                .font(.system(size: 10, weight: .medium, design: .monospaced))
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.15))
                    Capsule()
                        .fill(Self.barColor(for: box.usedPercent))
                        .frame(width: proxy.size.width * CGFloat(box.usedPercent) / 100)
                }
            }
            .frame(height: 4)

            if let detail = Self.fleetBoxDetailText(box) {
                Text(verbatim: detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func fleetStoppedRow(_ box: FleetStatusSnapshot.StoppedBox) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: "\(box.provider.capitalized) · \(box.id)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(
                String.localizedStringWithFormat(
                    String(localized: "sidebar.usage.fleet.warmWipesIn", defaultValue: "Warm · wipes in %@"),
                    Self.fleetDurationText(box.remainingSeconds)
                )
            )
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func fleetQueueRow(_ queue: FleetStatusSnapshot.QueueSummary) -> some View {
        var parts: [String] = []
        if queue.waiting > 0 {
            if queue.longestWaitSeconds > 0 {
                parts.append(
                    String.localizedStringWithFormat(
                        String(localized: "sidebar.usage.fleet.queueWaitingWithMax", defaultValue: "%1$d waiting (%2$@ max)"),
                        queue.waiting,
                        Self.fleetDurationText(queue.longestWaitSeconds)
                    )
                )
            } else {
                parts.append(
                    String.localizedStringWithFormat(
                        String(localized: "sidebar.usage.fleet.queueWaiting", defaultValue: "%d waiting"),
                        queue.waiting
                    )
                )
            }
        }
        if queue.refused > 0 {
            parts.append(
                String.localizedStringWithFormat(
                    String(localized: "sidebar.usage.fleet.queueRefused", defaultValue: "%d refused"),
                    queue.refused
                )
            )
        }
        return Label(parts.joined(separator: " · "), systemImage: "clock")
            .font(.system(size: 10))
            .foregroundStyle(queue.refused > 0 ? .red : .orange)
            .lineLimit(1)
    }

    private func fleetScopesRow(_ scopes: [FleetStatusSnapshot.ScopeStatus]) -> some View {
        HStack(spacing: 12) {
            ForEach(scopes) { scope in
                HStack(spacing: 4) {
                    Circle()
                        .fill(Self.fleetScopeColor(for: scope))
                        .frame(width: 6, height: 6)
                    Text(verbatim: scope.scope)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Self.fleetScopeAccessibilityLabel(for: scope))
            }
            Spacer(minLength: 0)
        }
    }

    private static func fleetSummaryText(_ snapshot: FleetStatusSnapshot) -> String {
        if !snapshot.boxes.isEmpty {
            let boxCount = snapshot.boxes.count == 1
                ? String(localized: "sidebar.usage.fleet.oneBox", defaultValue: "1 box")
                : String.localizedStringWithFormat(
                    String(localized: "sidebar.usage.fleet.manyBoxes", defaultValue: "%d boxes"),
                    snapshot.boxes.count
                )
            var parts = [
                boxCount,
                String.localizedStringWithFormat(
                    String(localized: "sidebar.usage.fleet.slots", defaultValue: "%1$d/%2$d slots"),
                    snapshot.busySlots,
                    snapshot.totalSlots
                ),
            ]
            if let rate = snapshot.totalUsdPerHour {
                parts.append(String(format: "$%.2f/hr", rate))
            }
            return parts.joined(separator: " · ")
        }
        if !snapshot.stopped.isEmpty {
            return snapshot.stopped.count == 1
                ? String(localized: "sidebar.usage.fleet.oneWarm", defaultValue: "1 warm")
                : String.localizedStringWithFormat(
                    String(localized: "sidebar.usage.fleet.manyWarm", defaultValue: "%d warm"),
                    snapshot.stopped.count
                )
        }
        return String(localized: "sidebar.usage.fleet.noBoxes", defaultValue: "No boxes running")
    }

    private static func fleetBoxDetailText(_ box: FleetStatusSnapshot.Box) -> String? {
        var parts: [String] = []
        if let tok = box.tokensPerSecond {
            parts.append(String(format: "%.1f tok/s", tok))
        }
        if let usd = box.usdPerHour {
            parts.append(String(format: "$%.2f/hr", usd))
        }
        if !box.models.isEmpty {
            parts.append(box.models.joined(separator: ", "))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func fleetScopeColor(for scope: FleetStatusSnapshot.ScopeStatus) -> Color {
        if scope.boxes > 0 {
            return scope.action == "none" ? .green : .orange
        }
        return .secondary.opacity(0.45)
    }

    private static func fleetScopeAccessibilityLabel(for scope: FleetStatusSnapshot.ScopeStatus) -> String {
        let statusText: String
        if scope.boxes > 0 {
            statusText = scope.action == "none"
                ? String(localized: "sidebar.usage.fleet.scope.ready", defaultValue: "ready")
                : String(localized: "sidebar.usage.fleet.scope.busy", defaultValue: "busy")
        } else {
            statusText = String(localized: "sidebar.usage.fleet.scope.cold", defaultValue: "no boxes running")
        }
        return "\(scope.scope), \(statusText)"
    }

    private static func fleetDurationText(_ seconds: Int) -> String {
        let clamped = max(seconds, 0)
        if clamped < 60 {
            return String.localizedStringWithFormat(
                String(localized: "sidebar.usage.fleet.seconds", defaultValue: "%ds"),
                clamped
            )
        }
        let minutes = clamped / 60
        if minutes < 60 {
            return String.localizedStringWithFormat(
                String(localized: "sidebar.quota.resetMinutes", defaultValue: "%@m"),
                String(minutes)
            )
        }
        let hours = minutes / 60
        return String.localizedStringWithFormat(
            String(localized: "sidebar.quota.resetHours", defaultValue: "%@h"),
            String(hours)
        )
    }

    private static func barColor(for usedPercent: Int) -> Color {
        switch usedPercent {
        case ..<60:
            .secondary
        case 60..<85:
            .orange
        default:
            .red
        }
    }

    private static func remainingText(_ usedPercent: Int) -> String {
        String.localizedStringWithFormat(
            String(localized: "sidebar.usage.window.remaining", defaultValue: "%@%% left"),
            String(100 - min(max(usedPercent, 0), 100))
        )
    }

    private static func resetDescription(_ resetsAt: Date) -> String {
        guard resetsAt.timeIntervalSinceNow > 0 else {
            return String(localized: "sidebar.usage.window.resetsNow", defaultValue: "Resets now")
        }
        return String.localizedStringWithFormat(
            String(localized: "sidebar.usage.window.resetsIn", defaultValue: "Resets in %@"),
            resetText(resetsAt)
        )
    }

    private static func summaryText(_ summary: ProviderUsageSummary?) -> String? {
        guard let summary else { return nil }
        var components: [String] = []

        if let plan = summary.plan {
            components.append(
                String.localizedStringWithFormat(
                    String(localized: "sidebar.usage.summary.plan", defaultValue: "%@ plan"),
                    plan.capitalized
                )
            )
        }
        if let credits = summary.credits {
            if credits.isUnlimited {
                components.append(
                    String(
                        localized: "sidebar.usage.summary.unlimitedCredits",
                        defaultValue: "Unlimited credits"
                    )
                )
            } else if let balance = credits.displayBalance() {
                components.append(
                    String.localizedStringWithFormat(
                        String(
                            localized: "sidebar.usage.summary.creditBalance",
                            defaultValue: "%@ credits"
                        ),
                        balance
                    )
                )
            }
        }
        if let count = summary.resetCreditsAvailable {
            components.append(
                String.localizedStringWithFormat(
                    String(
                        localized: "sidebar.usage.summary.resetCredits",
                        defaultValue: "%@ reset credits"
                    ),
                    String(count)
                )
            )
        }

        return components.isEmpty ? nil : components.joined(separator: " · ")
    }

    private static func resetText(_ resetsAt: Date) -> String {
        let remaining = resetsAt.timeIntervalSinceNow
        guard remaining > 0 else {
            return String(localized: "sidebar.quota.resetNow", defaultValue: "now")
        }

        let totalMinutes = Int(remaining / 60)
        if totalMinutes < 60 {
            return String.localizedStringWithFormat(
                String(localized: "sidebar.quota.resetMinutes", defaultValue: "%@m"),
                String(max(totalMinutes, 1))
            )
        }

        let totalHours = totalMinutes / 60
        if totalHours < 24 {
            return String.localizedStringWithFormat(
                String(localized: "sidebar.quota.resetHours", defaultValue: "%@h"),
                String(totalHours)
            )
        }

        return String.localizedStringWithFormat(
            String(localized: "sidebar.quota.resetDays", defaultValue: "%@d"),
            String(totalHours / 24)
        )
    }
}
