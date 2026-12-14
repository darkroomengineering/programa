import SwiftUI
import UniformTypeIdentifiers

struct EngineRecommendationSheet: View {
    private enum LoadState {
        case loading
        case empty
        case invalid
        case loaded(EngineRecommendation.Discovered)
    }

    private static let lastOpenedPathKey = "engineRecommendationLastPath"
    static let title = String(localized: "sidebar.usage.recommendation.title", defaultValue: "Engine recommendation")
    @Environment(\.dismiss) private var dismiss
    @State private var state = LoadState.loading
    @State private var manualURL: URL?
    @State private var loadGeneration = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(Self.title).font(.title2.bold())
                if case .loaded(let discovered) = state {
                    Text(verbatim: discovered.url.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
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
            }

            switch state {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "sidebar.usage.recommendation.loading", defaultValue: "Checking ~/.engine for saved recommendations…"))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            case .empty:
                VStack(alignment: .leading, spacing: 6) {
                    Text(String(localized: "sidebar.usage.recommendation.emptyTitle", defaultValue: "No saved recommendation in ~/.engine"))
                        .font(.headline)
                    Text(String(localized: "sidebar.usage.recommendation.emptyBody", defaultValue: "Engine recommendations show which model and account Engine selects for an audit based on your project policy and synced provider quotas. Save an Engine --explain JSON file to ~/.engine/ to load it automatically, or open a saved file below."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            case .invalid:
                Text(String(localized: "sidebar.usage.recommendation.invalid", defaultValue: "Choose a valid Engine preview saved on this Mac as a JSON file up to 64 KB."))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            case .loaded(let discovered):
                EngineRecommendationDetails(report: discovered.report)
            }

            Text(String(localized: "sidebar.usage.recommendation.footnote", defaultValue: "Read-only local preview. Cannot confirm accounts, grant permission, or start agents."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button(String(localized: "sidebar.usage.recommendation.chooseFile", defaultValue: "Choose File…"), action: choose)
                    .disabled(isLoading)
                Spacer()
                Button(String(localized: "common.close", defaultValue: "Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 510)
        .task {
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reload(quiet: true)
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
        Task {
            let discovered = await Task.detached(priority: .userInitiated) { () -> EngineRecommendation.Discovered? in
                let auto = EngineRecommendation.discoverLatest()
                if let explicitURL, let report = EngineRecommendation.read(explicitURL) {
                    if let auto, auto.report.asOf > report.asOf {
                        return auto
                    }
                    return EngineRecommendation.Discovered(url: explicitURL, report: report)
                }
                if let auto {
                    return auto
                }
                if let savedPath {
                    let savedURL = URL(fileURLWithPath: savedPath)
                    if let report = EngineRecommendation.read(savedURL) {
                        return EngineRecommendation.Discovered(url: savedURL, report: report)
                    }
                }
                return nil
            }.value
            guard generation == loadGeneration else { return }
            if let discovered {
                state = .loaded(discovered)
            } else if !quiet || isLoading {
                state = .empty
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
                state = .loaded(EngineRecommendation.Discovered(url: url, report: report))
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
    let report: EngineRecommendation
    @StateObject private var clock = EngineRecommendationClock()

    var body: some View {
        details(now: clock.now)
            .onChange(of: report, initial: true) { clock.start(report) }
            .onReceive(
                NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                    .merge(with: NotificationCenter.default.publisher(for: .NSSystemClockDidChange),
                           NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))
                    .receive(on: RunLoop.main)
            ) { _ in clock.refresh() }
            .onDisappear { clock.stop() }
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
                    Text(String(localized: "sidebar.usage.recommendation.invalid", defaultValue: "Choose a valid Engine preview saved on this Mac as a JSON file up to 64 KB.")).foregroundStyle(.red)
                case .expired:
                    Text(String(localized: "sidebar.usage.recommendation.expired", defaultValue: "Project policy expired. Get a new preview before deciding.")).foregroundStyle(.red)
                case .old:
                    Text(String(localized: "sidebar.usage.recommendation.old", defaultValue: "This preview is over 10 minutes old. Check the latest usage before deciding.")).foregroundStyle(.secondary)
                case .staleCapacity:
                    Text(String(localized: "sidebar.usage.recommendation.stale", defaultValue: "Old reading")).foregroundStyle(.secondary)
                }
                stage(.director, now: now, display: display, title: String(localized: "sidebar.usage.recommendation.director", defaultValue: "Audit direction and final report"))
                if report.performance {
                    stage(.performance, now: now, display: display, title: String(localized: "sidebar.usage.recommendation.performance", defaultValue: "Performance analysis"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.trailing, 12)
        }
        .frame(height: 340)
    }

    @ViewBuilder
    private func stage(_ stage: EngineRecommendation.Stage, now: Int64, display: EngineRecommendation.Display, title: String) -> some View {
        let seats = report.options.filter { $0.stage == stage }
        Divider()
        Text(title).font(.headline)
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
