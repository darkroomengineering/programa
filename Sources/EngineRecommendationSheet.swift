import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct EngineRecommendationSheet: View {
    private enum LoadState: Equatable {
        case loading
        case empty(EngineRecommendationRunner.UnavailableReason)
        case invalid
        case loaded(EngineRecommendationRunner.Resolved)
    }

    private static let lastOpenedPathKey = "engineRecommendationLastPath"
    static let title = String(localized: "sidebar.usage.recommendation.title", defaultValue: "Engine recommendation")

    let workspaceTitle: String?
    let workspaceDirectory: String?
    let onLaunchSeat: ((EngineVerifiedLaunchCommand) -> Bool)?

    @Environment(\.dismiss) private var dismiss
    @State private var state = LoadState.loading
    @State private var manualURL: URL?
    @State private var loadGeneration = 0

    init(
        workspaceTitle: String? = nil,
        workspaceDirectory: String? = nil,
        onLaunchSeat: ((EngineVerifiedLaunchCommand) -> Bool)? = nil
    ) {
        self.workspaceTitle = workspaceTitle
        self.workspaceDirectory = workspaceDirectory
        self.onLaunchSeat = onLaunchSeat
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text(Self.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button {
                    reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(isLoading)
                .safeHelp(String(localized: "common.refresh", defaultValue: "Refresh"))
                .accessibilityLabel(String(localized: "common.refresh", defaultValue: "Refresh"))

                Menu {
                    Button(String(localized: "sidebar.usage.recommendation.openSavedReport", defaultValue: "Open Saved Report…"), action: choose)
                    if manualURL != nil {
                        Button(String(localized: "sidebar.usage.recommendation.returnLive", defaultValue: "Return to Live Routing")) {
                            manualURL = nil
                            reload()
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(isLoading)
                .safeHelp(String(localized: "sidebar.usage.recommendation.moreActions", defaultValue: "More options"))
                .accessibilityLabel(String(localized: "sidebar.usage.recommendation.moreActions", defaultValue: "More options"))
                .accessibilityIdentifier("EngineRecommendationOverflowMenu")
            }

            switch state {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "sidebar.usage.recommendation.checking", defaultValue: "Checking Engine routing…"))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 12)
            case .empty(let reason):
                VStack(alignment: .leading, spacing: 8) {
                    Text(emptyTitle(for: reason))
                        .font(.headline)
                    Text(emptyBody(for: reason))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(String(localized: "sidebar.usage.recommendation.openSavedReport", defaultValue: "Open Saved Report…"), action: choose)
                        .buttonStyle(.link)
                        .disabled(isLoading)
                }
                .padding(.vertical, 4)
            case .invalid:
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "sidebar.usage.recommendation.invalid", defaultValue: "Choose a valid Engine preview saved on this Mac as a JSON file up to 64 KB."))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(String(localized: "sidebar.usage.recommendation.openSavedReport", defaultValue: "Open Saved Report…"), action: choose)
                        .buttonStyle(.link)
                        .disabled(isLoading)
                }
            case .loaded(let resolved):
                sourceBanner(for: resolved.source)
                EngineRecommendationDetails(
                    report: resolved.report,
                    source: resolved.source,
                    onLaunchSeat: onLaunchSeat,
                    onDismiss: { dismiss() }
                )
            }

            Text(String(localized: "sidebar.usage.recommendation.footnote", defaultValue: "Read-only preview until you explicitly confirm and launch. Never changes default providers or grants Engine permissions."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                if let workspaceDirectory, !workspaceDirectory.isEmpty {
                    Text(verbatim: URL(fileURLWithPath: workspaceDirectory).lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(String(localized: "common.close", defaultValue: "Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task {
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reload(quiet: true)
        }
    }

    @ViewBuilder
    private func sourceBanner(for source: EngineRecommendationRunner.Source) -> some View {
        switch source {
        case .liveLocalPreview:
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(String(localized: "sidebar.usage.recommendation.source.liveLocalPreview", defaultValue: "Live (Local Preview)"))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                        .foregroundStyle(.orange)
                    if let workspaceTitle, !workspaceTitle.isEmpty {
                        Text(verbatim: workspaceTitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Text(String(localized: "sidebar.usage.recommendation.source.liveLocalPreviewNote", defaultValue: "Computed live from local provider quotas and installed harnesses — not a server-approved Engine policy."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .savedPolicyReport(let label):
            HStack(spacing: 6) {
                Text(String(localized: "sidebar.usage.recommendation.source.savedPolicyReport", defaultValue: "Saved Policy Report"))
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                    .foregroundStyle(Color.accentColor)
                if !label.isEmpty {
                    Text(verbatim: label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private func emptyTitle(for reason: EngineRecommendationRunner.UnavailableReason) -> String {
        switch reason {
        case .engineNotInstalled:
            String(localized: "sidebar.usage.recommendation.emptyEngineMissingTitle", defaultValue: "Engine CLI is not installed locally")
        case .executionFailed:
            String(localized: "sidebar.usage.recommendation.emptyExecutionFailedTitle", defaultValue: "No recommendation available")
        }
    }

    private func emptyBody(for reason: EngineRecommendationRunner.UnavailableReason) -> String {
        switch reason {
        case .engineNotInstalled:
            String(localized: "sidebar.usage.recommendation.emptyEngineMissingBody", defaultValue: "Install the Engine runtime with Bun to compute live workspace routing automatically, or open a saved Engine --explain JSON report below.")
        case .executionFailed:
            String(localized: "sidebar.usage.recommendation.emptyExecutionFailedBody", defaultValue: "Could not compute live Engine routing and no saved recommendation was found in ~/.engine. Refresh to retry, or open a saved report below.")
        }
    }

    private var isLoading: Bool {
        if case .loading = state { return true }
        return false
    }

    private func reload(quiet: Bool = false) {
        loadGeneration &+= 1
        let generation = loadGeneration
        if !quiet {
            state = .loading
        }
        let explicitURL = manualURL
        let savedPath = UserDefaults.standard.string(forKey: Self.lastOpenedPathKey)
        let activeWorkspaceName = workspaceTitle ?? workspaceDirectory.map { URL(fileURLWithPath: $0).lastPathComponent }
        Task {
            let nextState = await Task.detached(priority: .userInitiated) { () -> LoadState in
                let now = Int64(Date.now.timeIntervalSince1970 * 1000)
                let savedAuto = EngineRecommendation.discoverLatest()

                if let explicitURL, let explicitReport = EngineRecommendation.read(explicitURL) {
                    if let savedAuto, savedAuto.report.asOf > explicitReport.asOf {
                        return .loaded(EngineRecommendationRunner.Resolved(
                            report: savedAuto.report,
                            source: .savedPolicyReport(label: savedAuto.url.lastPathComponent),
                            fileURL: savedAuto.url
                        ))
                    }
                    return .loaded(EngineRecommendationRunner.Resolved(
                        report: explicitReport,
                        source: .savedPolicyReport(label: explicitURL.lastPathComponent),
                        fileURL: explicitURL
                    ))
                }

                // Prefer a fresh saved policy report in ~/.engine/ when present.
                if let savedAuto, savedAuto.report.display(at: now).showsChoices {
                    return .loaded(EngineRecommendationRunner.Resolved(
                        report: savedAuto.report,
                        source: .savedPolicyReport(label: savedAuto.url.lastPathComponent),
                        fileURL: savedAuto.url
                    ))
                }

                switch EngineRecommendationRunner.runLive(workspaceName: activeWorkspaceName) {
                case .loaded(let live):
                    if let savedAuto, savedAuto.report.asOf > live.report.asOf {
                        return .loaded(EngineRecommendationRunner.Resolved(
                            report: savedAuto.report,
                            source: .savedPolicyReport(label: savedAuto.url.lastPathComponent),
                            fileURL: savedAuto.url
                        ))
                    }
                    return .loaded(live)
                case .unavailable(let reason):
                    if let savedAuto {
                        return .loaded(EngineRecommendationRunner.Resolved(
                            report: savedAuto.report,
                            source: .savedPolicyReport(label: savedAuto.url.lastPathComponent),
                            fileURL: savedAuto.url
                        ))
                    }
                    if let savedPath {
                        let savedURL = URL(fileURLWithPath: savedPath)
                        if let savedReport = EngineRecommendation.read(savedURL) {
                            return .loaded(EngineRecommendationRunner.Resolved(
                                report: savedReport,
                                source: .savedPolicyReport(label: savedURL.lastPathComponent),
                                fileURL: savedURL
                            ))
                        }
                    }
                    return .empty(reason)
                }
            }.value
            guard generation == loadGeneration else { return }
            if quiet, case .loaded(let current) = state, case .loaded(let incoming) = nextState, current == incoming {
                return
            }
            if !quiet || isLoading || nextState != .empty(.executionFailed) {
                state = nextState
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        let engineDir = EngineRecommendation.defaultDirectory
        if EngineCapacityExport.isConfigured() {
            panel.directoryURL = engineDir
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        state = .loading
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                EngineRecommendation.read(url)
            }.value
            guard generation == loadGeneration else { return }
            if let report {
                manualURL = url
                UserDefaults.standard.set(url.path, forKey: Self.lastOpenedPathKey)
                state = .loaded(EngineRecommendationRunner.Resolved(
                    report: report,
                    source: .savedPolicyReport(label: url.lastPathComponent),
                    fileURL: url
                ))
            } else {
                state = .invalid
            }
        }
    }
}

@MainActor
final class EngineRecommendationClock: ObservableObject {
    @Published private(set) var now: Int64
    private let readTime: () -> Int64
    private let schedule: (Timer) -> Void
    private var active: (report: EngineRecommendation, alarm: Timer?)?

    init(
        readTime: @escaping () -> Int64 = { Int64(Date.now.timeIntervalSince1970 * 1000) },
        schedule: @escaping (Timer) -> Void = { RunLoop.main.add($0, forMode: .common) }
    ) {
        self.readTime = readTime
        self.schedule = schedule
        now = readTime()
    }

    deinit { active?.alarm?.invalidate() }

    func start(_ report: EngineRecommendation) {
        active?.alarm?.invalidate()
        now = readTime()
        guard let next = report.nextChange(after: now) else {
            active = (report, nil)
            return
        }
        let date = Date(timeIntervalSince1970: Double(next) / 1000)
        let alarm = Timer(fire: date, interval: 0, repeats: false) { [weak self] fired in
            MainActor.assumeIsolated {
                guard self?.active?.alarm === fired else { return }
                self?.refresh()
            }
        }
        active = (report, alarm)
        schedule(alarm)
    }

    func refresh() {
        if let active { start(active.report) }
    }

    func stop() {
        active?.alarm?.invalidate()
        active = nil
    }
}

struct EngineRecommendationDetails: View {
    private enum ConfirmationState: Equatable {
        case idle
        case reviewing
        case verifying
        case confirmed(
            handoff: EngineRecommendation.LaunchHandoff,
            bindings: [EngineRecommendation.Stage: EngineAccountBinding],
            refusal: EngineLaunchRefusal?,
            copied: Bool
        )
        case launching(
            handoff: EngineRecommendation.LaunchHandoff,
            bindings: [EngineRecommendation.Stage: EngineAccountBinding],
            copied: Bool
        )
        case refused(EngineLaunchRefusal)
    }

    let report: EngineRecommendation
    let source: EngineRecommendationRunner.Source
    let onLaunchSeat: ((EngineVerifiedLaunchCommand) -> Bool)?
    let onDismiss: (() -> Void)?
    @StateObject private var clock = EngineRecommendationClock()
    @State private var confirmationState: ConfirmationState = .idle
    @State private var confirmationGeneration = 0

    init(
        report: EngineRecommendation,
        source: EngineRecommendationRunner.Source = .savedPolicyReport(label: ""),
        onLaunchSeat: ((EngineVerifiedLaunchCommand) -> Bool)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.report = report
        self.source = source
        self.onLaunchSeat = onLaunchSeat
        self.onDismiss = onDismiss
    }

    var body: some View {
        details(now: clock.now)
            .onChange(of: report, initial: true) {
                confirmationGeneration &+= 1
                confirmationState = .idle
                clock.start(report)
            }
            .onChange(of: clock.now) {
                invalidateConfirmationIfNeeded(at: clock.now)
            }
            .onReceive(
                NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                    .merge(with: NotificationCenter.default.publisher(for: .NSSystemClockDidChange),
                           NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))
                    .receive(on: RunLoop.main)
            ) { _ in clock.refresh() }
            .onDisappear { clock.stop() }
    }

    private func invalidateConfirmationIfNeeded(at now: Int64) {
        switch confirmationState {
        case .idle, .refused:
            break
        case .reviewing, .verifying:
            if !report.canConfirm(at: now) {
                confirmationGeneration &+= 1
                confirmationState = .idle
            }
        case .confirmed(let handoff, _, _, _), .launching(let handoff, _, _):
            if !report.isHandoffValid(handoff, at: now) {
                confirmationGeneration &+= 1
                confirmationState = .idle
            }
        }
    }

    private func details(now: Int64) -> some View {
        let display = report.display(at: now)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                Text(verbatim: report.project).font(.headline)
                Text(verbatim: [String(localized: "sidebar.usage.recommendation.saved", defaultValue: "Saved"), date(report.asOf)].joined(separator: " · "))
                Text(verbatim: [profile, report.revision.map { String(localized: "sidebar.usage.recommendation.policy", defaultValue: "Policy") + " " + $0 }]
                    .compactMap { $0 }.joined(separator: " · "))
                if let expiry = report.expiresAt, expiry != EngineRecommendation.noExpiry {
                    Text(verbatim: [String(localized: "sidebar.usage.recommendation.expiry", defaultValue: "Policy expiry"), date(expiry)].joined(separator: " · "))
                }
                Text(summary(display.outcome)).fontWeight(.medium)
                switch display {
                case .current: EmptyView()
                case .future:
                    SettingsStatusLabel(String(localized: "sidebar.usage.recommendation.invalid", defaultValue: "Choose a valid Engine preview saved on this Mac as a JSON file up to 64 KB."), severity: .error)
                case .expired:
                    SettingsStatusLabel(String(localized: "sidebar.usage.recommendation.expired", defaultValue: "Project policy expired. Get a new preview before deciding."), severity: .error)
                case .old:
                    SettingsStatusLabel(String(localized: "sidebar.usage.recommendation.old", defaultValue: "This preview is over 10 minutes old. Check the latest usage before deciding."), severity: .warning)
                case .staleCapacity:
                    SettingsStatusLabel(String(localized: "sidebar.usage.recommendation.stale", defaultValue: "Old reading"), severity: .warning)
                }
                stage(.director, now: now, display: display, title: String(localized: "sidebar.usage.recommendation.director", defaultValue: "Audit direction and final report"))
                if report.performance {
                    stage(.performance, now: now, display: display, title: String(localized: "sidebar.usage.recommendation.performance", defaultValue: "Performance analysis"))
                }
                confirmationSection(now: now)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.trailing, 12)
        }
        .frame(height: 360)
    }

    @ViewBuilder
    private func confirmationSection(now: Int64) -> some View {
        let candidate = report.confirmSelection(at: now)
        Divider()
        switch confirmationState {
        case .idle:
            idleConfirmationView(candidate: candidate, refusal: nil)
        case .refused(let refusal):
            idleConfirmationView(candidate: candidate, refusal: refusal)
        case .reviewing:
            if let candidate {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "sidebar.usage.recommendation.confirm.reviewTitle", defaultValue: "Review exact seat selection before confirming"))
                        .font(.headline)
                    Text(verbatim: [profile, String(localized: "sidebar.usage.recommendation.policy", defaultValue: "Policy") + " " + candidate.recommendationRevision]
                        .joined(separator: " · "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    ForEach(candidate.seats.indices, id: \.self) { index in
                        confirmationSeatRow(candidate.seats[index], now: now)
                    }
                    Text(String(localized: "sidebar.usage.recommendation.confirm.reviewNote", defaultValue: "Confirming locks this exact model, harness, account, and policy revision into a non-executing handoff summary. No provider starts automatically and no unconfirmed fallback can run."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button(String(localized: "sidebar.usage.recommendation.confirm.action", defaultValue: "Confirm Seat Selection")) {
                            startConfirmationBinding()
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("EngineRecommendationConfirmActionButton")
                        Button(String(localized: "common.cancel", defaultValue: "Cancel")) {
                            confirmationGeneration &+= 1
                            confirmationState = .idle
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        case .verifying:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(String(localized: "sidebar.usage.recommendation.confirm.verifying", defaultValue: "Verifying signed-in account identity…"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        case .confirmed(let handoff, let bindings, let refusal, let copied):
            confirmedSection(handoff: handoff, bindings: bindings, refusal: refusal, copied: copied, isLaunching: false, now: now)
        case .launching(let handoff, let bindings, let copied):
            confirmedSection(handoff: handoff, bindings: bindings, refusal: nil, copied: copied, isLaunching: true, now: now)
        }
    }

    private func idleConfirmationView(
        candidate: EngineRecommendation.LaunchHandoff?,
        refusal: EngineLaunchRefusal?
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let refusal {
                Text(refusal.userMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("EngineRecommendationLaunchRefusalText")
            }
            Button(String(localized: "sidebar.usage.recommendation.confirm.start", defaultValue: "Confirm Seat Selection…")) {
                if report.canConfirm(at: clock.now) {
                    confirmationState = .reviewing
                }
            }
            .disabled(candidate == nil)
            .accessibilityIdentifier("EngineRecommendationConfirmStartButton")
            if candidate == nil {
                Text(String(localized: "sidebar.usage.recommendation.confirm.unavailable", defaultValue: "Confirmation is disabled until the recommendation is fresh, non-expired, and has an eligible selected seat. Choose a provider manually instead."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func confirmedSection(
        handoff: EngineRecommendation.LaunchHandoff,
        bindings: [EngineRecommendation.Stage: EngineAccountBinding],
        refusal: EngineLaunchRefusal?,
        copied: Bool,
        isLaunching: Bool,
        now: Int64
    ) -> some View {
        if report.isHandoffValid(handoff, at: now) {
            let primarySeat = handoff.seats.first
            let primaryBinding = primarySeat.flatMap { bindings[$0.stage] }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    Text(String(localized: "sidebar.usage.recommendation.confirm.confirmedTitle", defaultValue: "Seat selection confirmed (not started)"))
                        .font(.headline)
                }
                Text(verbatim: [
                    handoff.project,
                    profile,
                    String(localized: "sidebar.usage.recommendation.policy", defaultValue: "Policy") + " " + handoff.recommendationRevision,
                    String(localized: "sidebar.usage.recommendation.confirm.noFallback", defaultValue: "No silent fallback"),
                ].joined(separator: " · "))
                .font(.callout)
                .foregroundStyle(.secondary)
                ForEach(handoff.seats.indices, id: \.self) { index in
                    confirmationSeatRow(handoff.seats[index], now: now)
                }
                if let refusal {
                    Text(refusal.userMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("EngineRecommendationLaunchRefusalText")
                } else if primaryBinding != nil {
                    Text(String(localized: "sidebar.usage.recommendation.confirm.accountBound", defaultValue: "Signed-in account bound for launch. Re-verified immediately before opening a split."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    if let primarySeat,
                       EngineRecommendationRunner.launchCommand(for: primarySeat.harness) != nil,
                       let onLaunchSeat {
                        Button(
                            isLaunching
                                ? String(localized: "sidebar.usage.recommendation.confirm.verifyingLaunch", defaultValue: "Verifying account…")
                                : String.localizedStringWithFormat(
                                    String(localized: "sidebar.usage.recommendation.confirm.launchSplit", defaultValue: "Open %@ Split"),
                                    harnessDisplayName(primarySeat.harness)
                                )
                        ) {
                            startAccountBoundLaunch(
                                handoff: handoff,
                                seat: primarySeat,
                                bindings: bindings,
                                copied: copied,
                                onLaunchSeat: onLaunchSeat
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isLaunching || primaryBinding == nil || !report.isHandoffValid(handoff, at: now))
                        .accessibilityIdentifier("EngineRecommendationLaunchSplitButton")
                    }
                    Button(copied
                           ? String(localized: "sidebar.usage.recommendation.confirm.copied", defaultValue: "Copied Handoff JSON")
                           : String(localized: "sidebar.usage.recommendation.confirm.copy", defaultValue: "Copy Handoff JSON")) {
                        if let json = handoff.formattedJSON() {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(json, forType: .string)
                            confirmationState = .confirmed(handoff: handoff, bindings: bindings, refusal: refusal, copied: true)
                        }
                    }
                    .disabled(isLaunching)
                    .accessibilityIdentifier("EngineRecommendationCopyHandoffButton")
                    Button(String(localized: "sidebar.usage.recommendation.confirm.clear", defaultValue: "Clear")) {
                        confirmationGeneration &+= 1
                        confirmationState = .idle
                    }
                    .disabled(isLaunching)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func startConfirmationBinding() {
        confirmationGeneration &+= 1
        let generation = confirmationGeneration
        let activeReport = report
        confirmationState = .verifying
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                EngineConfirmedLauncher.confirmAndBind(
                    report: activeReport,
                    clock: { Int64(Date.now.timeIntervalSince1970 * 1000) }
                )
            }.value
            guard generation == confirmationGeneration else { return }
            clock.refresh()
            switch result {
            case .success(let outcome):
                if report.isHandoffValid(outcome.handoff, at: clock.now) {
                    confirmationState = .confirmed(
                        handoff: outcome.handoff,
                        bindings: outcome.bindings,
                        refusal: outcome.launchBlockedReason,
                        copied: false
                    )
                } else {
                    confirmationState = .refused(.stalePolicyOrReading)
                }
            case .failure(let refusal):
                confirmationState = .refused(refusal)
            }
        }
    }

    private func startAccountBoundLaunch(
        handoff: EngineRecommendation.LaunchHandoff,
        seat: EngineRecommendation.SeatHandoff,
        bindings: [EngineRecommendation.Stage: EngineAccountBinding],
        copied: Bool,
        onLaunchSeat: @escaping (EngineVerifiedLaunchCommand) -> Bool
    ) {
        confirmationGeneration &+= 1
        let generation = confirmationGeneration
        let activeReport = report
        let binding = bindings[seat.stage]
        confirmationState = .launching(handoff: handoff, bindings: bindings, copied: copied)
        Task {
            let verification = await Task.detached(priority: .userInitiated) { () -> Result<EngineVerifiedLaunchCommand, EngineLaunchRefusal> in
                EngineConfirmedLauncher.launch(
                    report: activeReport,
                    handoff: handoff,
                    seat: seat,
                    confirmedBinding: binding,
                    clock: { Int64(Date.now.timeIntervalSince1970 * 1000) },
                    dispatch: { _ in true }
                )
            }.value
            guard generation == confirmationGeneration else { return }
            clock.refresh()
            switch verification {
            case .success(let verifiedCommand):
                let dispatchNow = Int64(Date.now.timeIntervalSince1970 * 1000)
                if let refusal = EngineConfirmedLauncher.validateAtDispatch(
                    verifiedCommand,
                    report: report,
                    handoff: handoff,
                    now: dispatchNow
                ) {
                    if report.isHandoffValid(handoff, at: dispatchNow) {
                        confirmationState = .confirmed(
                            handoff: handoff,
                            bindings: bindings,
                            refusal: refusal,
                            copied: copied
                        )
                    } else {
                        confirmationState = .refused(refusal)
                    }
                    return
                }
                if onLaunchSeat(verifiedCommand) {
                    onDismiss?()
                } else {
                    confirmationState = .confirmed(
                        handoff: handoff,
                        bindings: bindings,
                        refusal: .dispatchFailed,
                        copied: copied
                    )
                }
            case .failure(let refusal):
                if report.isHandoffValid(handoff, at: clock.now) {
                    confirmationState = .confirmed(
                        handoff: handoff,
                        bindings: bindings,
                        refusal: refusal,
                        copied: copied
                    )
                } else {
                    confirmationState = .refused(refusal)
                }
            }
        }
    }

    private func harnessDisplayName(_ harness: String) -> String {
        switch harness {
        case "codex": "Codex"
        case "claude": "Claude Code"
        case "agy": "Antigravity"
        default: harness
        }
    }

    private func confirmationSeatRow(_ seat: EngineRecommendation.SeatHandoff, now: Int64) -> some View {
        let stageTitle = seat.stage == .director
            ? String(localized: "sidebar.usage.recommendation.director", defaultValue: "Audit direction and final report")
            : String(localized: "sidebar.usage.recommendation.performance", defaultValue: "Performance analysis")
        let account = seat.expectedAccount == "current"
            ? String(localized: "sidebar.usage.recommendation.current", defaultValue: "Current account")
            : seat.expectedAccount
        let freshnessText: String
        if seat.freshness == "fresh", let observed = seat.observedAt, observed <= now {
            freshnessText = String(localized: "sidebar.usage.recommendation.fresh", defaultValue: "Checked") + " " + date(observed)
        } else {
            freshnessText = String(localized: "sidebar.usage.recommendation.unknown", defaultValue: "Usage unknown")
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: [stageTitle, seat.model, seat.harness].joined(separator: " · "))
                .font(.callout.weight(.medium))
            Text(verbatim: [account, freshnessText].joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func stage(_ stage: EngineRecommendation.Stage, now: Int64, display: EngineRecommendation.Display, title: String) -> some View {
        let seats = report.options.filter { $0.stage == stage }
        Divider()
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
        if display.showsChoices, let selected = seats.first(where: { $0.status == .selected }) {
            row(selected, now: now, display: display)
        } else {
            Text(String(localized: "sidebar.usage.recommendation.noChoice", defaultValue: "No selection for this step"))
        }
        ForEach(seats.indices, id: \.self) { index in
            if !display.showsChoices || seats[index].status != .selected {
                row(seats[index], now: now, display: display)
            }
        }
        let blocks = report.visibleBlocks(for: stage, at: now)
        ForEach(blocks.indices, id: \.self) { index in
            let block = blocks[index]
            Text(verbatim: [block.model, reason(block.reason)].joined(separator: " · "))
                .font(.callout)
        }
    }

    private func row(_ seat: EngineRecommendation.Seat, now: Int64, display: EngineRecommendation.Display) -> some View {
        let account = seat.account == "current" ? String(localized: "sidebar.usage.recommendation.current", defaultValue: "Current account") : seat.account
        let label = display.status(of: seat, at: now).map(status)
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: [label, seat.model, account].compactMap { $0 }.joined(separator: " · "))
                .fontWeight(display.showsChoices && seat.status == .selected ? .semibold : .regular)
            Text(verbatim: [seat.harness, seat.pool == seat.harness ? nil : seat.pool, usage(seat, now: now)]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private func usage(_ seat: EngineRecommendation.Seat, now: Int64) -> String {
        guard let remaining = seat.remaining, let observed = seat.observedAt, observed <= now else {
            return String(localized: "sidebar.usage.recommendation.unknown", defaultValue: "Usage unknown")
        }
        let label = seat.stale(at: now) ? String(localized: "sidebar.usage.recommendation.stale", defaultValue: "Old reading") : String(localized: "sidebar.usage.recommendation.fresh", defaultValue: "Checked")
        return [String(localized: "sidebar.usage.recommendation.left", defaultValue: "Remaining") + " " + (remaining / 100).formatted(.percent), label + " " + date(observed)]
            .joined(separator: " · ")
    }

    private func date(_ ms: Int64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .standard)
    }

    private func summary(_ outcome: EngineRecommendation.Outcome) -> String {
        switch outcome {
        case .review: String(localized: "sidebar.usage.recommendation.review", defaultValue: "Review required. Confirm the account and project in Engine before a public audit.")
        case .manual: String(localized: "sidebar.usage.recommendation.manual", defaultValue: "Choose manually. No complete recommendation is available.")
        case .previewOnly: String(localized: "sidebar.usage.recommendation.preview", defaultValue: "Preview only. The policy or selected account prevents a public run.")
        }
    }

    private var profile: String {
        switch report.profile {
        case "approved-cloud": String(localized: "sidebar.usage.recommendation.cloud", defaultValue: "Cloud profile")
        case "restricted": String(localized: "sidebar.usage.recommendation.restricted", defaultValue: "Restricted use")
        case "local-only": String(localized: "sidebar.usage.recommendation.local", defaultValue: "Local use only")
        case "disabled": String(localized: "sidebar.usage.recommendation.disabled", defaultValue: "AI use turned off")
        default: String(localized: "sidebar.usage.recommendation.none", defaultValue: "No matching project policy")
        }
    }

    private func status(_ status: EngineRecommendation.Status) -> String {
        switch status {
        case .selected: String(localized: "sidebar.usage.recommendation.selected", defaultValue: "Selected")
        case .eligible: String(localized: "sidebar.usage.recommendation.eligible", defaultValue: "Available")
        case .unavailable: String(localized: "sidebar.usage.recommendation.unavailable", defaultValue: "Unavailable")
        case .exhausted: String(localized: "sidebar.usage.recommendation.exhausted", defaultValue: "Limit reached")
        }
    }

    private func reason(_ reason: String) -> String {
        switch reason {
        case "missing-policy": String(localized: "sidebar.usage.recommendation.missing-policy", defaultValue: "No policy was provided")
        case "project-mismatch": String(localized: "sidebar.usage.recommendation.project-mismatch", defaultValue: "The policy belongs to another project")
        case "revision-changed": String(localized: "sidebar.usage.recommendation.revision-changed", defaultValue: "The policy changed")
        case "policy-not-effective": String(localized: "sidebar.usage.recommendation.policy-not-effective", defaultValue: "The policy is not yet active")
        case "expired-policy": String(localized: "sidebar.usage.recommendation.expired-policy", defaultValue: "Policy expired")
        case "ai-disabled": String(localized: "sidebar.usage.recommendation.ai-disabled", defaultValue: "The project does not allow AI")
        case "no-local-planner": String(localized: "sidebar.usage.recommendation.no-local-planner", defaultValue: "No local planner is available")
        case "unsupported": String(localized: "sidebar.usage.recommendation.unsupported", defaultValue: "Requested model unsupported")
        case "denied": String(localized: "sidebar.usage.recommendation.denied", defaultValue: "Not allowed by project policy")
        case "unavailable": String(localized: "sidebar.usage.recommendation.unavailable", defaultValue: "Unavailable")
        case "exhausted": String(localized: "sidebar.usage.recommendation.exhausted", defaultValue: "Limit reached")
        default: reason
        }
    }
}
