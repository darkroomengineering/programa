import Foundation

/// The two usage windows a warning covers. Other windows (a provider's own odd durations) are
/// never warned about.
enum ProviderUsageWarningWindow: String, CaseIterable, Sendable {
    case fiveHour = "5h"
    case sevenDay = "7d"

    init?(durationMinutes: Int?) {
        switch durationMinutes {
        case 300: self = .fiveHour
        case 10_080: self = .sevenDay
        default: return nil
        }
    }
}

struct ProviderUsageWarning: Equatable, Sendable {
    let provider: ProviderUsageProvider
    let window: ProviderUsageWarningWindow
    let usedPercent: Int
    let resetsAt: Date
}

/// Which windows already got a warning. Each entry is "warned for the window ending at X" keyed
/// by provider and window; it stops mattering once X passes, or when a reading under the
/// threshold reports a different reset time (an early reset), so a later crossing warns again.
struct ProviderUsageWarningLedger: Equatable, Sendable {
    struct Key: Hashable, Sendable {
        let provider: ProviderUsageProvider
        let window: ProviderUsageWarningWindow

        var storageKey: String {
            switch provider {
            case .claude: "claude.\(window.rawValue)"
            case .codex: "codex.\(window.rawValue)"
            case .antigravity: "antigravity.\(window.rawValue)"
            }
        }
    }

    static let threshold = 80

    private(set) var warnedWindowEnds: [Key: Date] = [:]

    init() {}

    init(storage: [String: Double]) {
        for provider in ProviderUsageProvider.allCases {
            for window in ProviderUsageWarningWindow.allCases {
                let key = Key(provider: provider, window: window)
                if let seconds = storage[key.storageKey], seconds.isFinite {
                    warnedWindowEnds[key] = Date(timeIntervalSince1970: seconds)
                }
            }
        }
    }

    var storage: [String: Double] {
        Dictionary(uniqueKeysWithValues: warnedWindowEnds.map { ($0.key.storageKey, $0.value.timeIntervalSince1970) })
    }

    /// A provider with several model groups reports one window per group for the same duration.
    /// The ledger tracks one entry per provider and duration, so only the most used live one counts.
    private static func mostUsedWindowPerDuration(_ windows: [ProviderUsageWindow], now: Date) -> [ProviderUsageWindow] {
        var mostUsed: [ProviderUsageWarningWindow: ProviderUsageWindow] = [:]
        var others: [ProviderUsageWindow] = []
        for usage in windows {
            guard let window = ProviderUsageWarningWindow(durationMinutes: usage.durationMinutes),
                  let resetsAt = usage.resetsAt else {
                others.append(usage)
                continue
            }
            guard resetsAt > now else { continue }
            if let current = mostUsed[window], current.usedPercent >= usage.usedPercent { continue }
            mostUsed[window] = usage
        }
        return ProviderUsageWarningWindow.allCases.compactMap { mostUsed[$0] } + others
    }

    /// Warnings due for `results`, recording each one so it is not returned again for the same
    /// window. Only available results count: a failed or missing read leaves the ledger alone.
    mutating func claimWarnings(
        for results: [ProviderUsageResult],
        now: Date,
        threshold: Int = ProviderUsageWarningLedger.threshold
    ) -> [ProviderUsageWarning] {
        warnedWindowEnds = warnedWindowEnds.filter { $0.value > now }

        var warnings: [ProviderUsageWarning] = []
        for case let .available(snapshot) in results {
            for usage in Self.mostUsedWindowPerDuration(snapshot.windows, now: now) {
                guard let window = ProviderUsageWarningWindow(durationMinutes: usage.durationMinutes),
                      let resetsAt = usage.resetsAt else { continue }
                let key = Key(provider: snapshot.provider, window: window)
                guard usage.usedPercent >= threshold else {
                    // A reading under the threshold only rearms the window when the reset time
                    // moved, i.e. the provider started a new window early.
                    if let warnedEnd = warnedWindowEnds[key], abs(warnedEnd.timeIntervalSince(resetsAt)) > 60 {
                        warnedWindowEnds[key] = nil
                    }
                    continue
                }
                guard resetsAt > now, warnedWindowEnds[key] == nil else { continue }
                warnedWindowEnds[key] = resetsAt
                warnings.append(ProviderUsageWarning(
                    provider: snapshot.provider,
                    window: window,
                    usedPercent: usage.usedPercent,
                    resetsAt: resetsAt
                ))
            }
        }
        return warnings
    }
}

enum ProviderUsageWarningSettings {
    static let enabledKey = "usageWarningEnabled"
    static let defaultEnabled = true
    static let ledgerKey = "usageWarningLedger"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? defaultEnabled
    }
}

/// Polls provider usage through the same `ProviderUsageStore` the sidebar popover uses and posts
/// one app notification per window crossing. Posting only schedules a system notification, so it
/// never activates the app or moves focus.
@MainActor
final class ProviderUsageWarningMonitor {
    static let shared = ProviderUsageWarningMonitor()
    static let pollInterval: Duration = .seconds(300)

    private let store: ProviderUsageStore
    private let defaults: UserDefaults
    private let now: () -> Date
    private let post: (_ title: String, _ body: String) -> Void
    private let canDeliver: () -> Bool
    private var pollTask: Task<Void, Never>?

    init(
        store: ProviderUsageStore? = nil,
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        post: ((_ title: String, _ body: String) -> Void)? = nil,
        canDeliver: (() -> Bool)? = nil
    ) {
        self.store = store ?? ProviderUsageStore.shared
        self.defaults = defaults
        self.now = now
        // Denied permission makes the notification store open a settings sheet that takes key
        // focus, which a background poll must not do. Skip, and leave the window unwarned.
        self.canDeliver = canDeliver ?? { TerminalNotificationStore.shared.authorizationState != .denied }
        self.post = post ?? { title, body in
            TerminalNotificationStore.shared.postAppNotification(title: title, body: body)
        }
    }

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    func poll() async {
        guard ProviderUsageWarningSettings.isEnabled(defaults: defaults) else { return }
        TerminalNotificationStore.shared.refreshAuthorizationStatus()
        await store.refresh()
        evaluate(results: store.results)
    }

    func evaluate(results: [ProviderUsageResult]) {
        guard ProviderUsageWarningSettings.isEnabled(defaults: defaults), canDeliver() else { return }
        let current = now()
        var ledger = ProviderUsageWarningLedger(
            storage: defaults.dictionary(forKey: ProviderUsageWarningSettings.ledgerKey) as? [String: Double] ?? [:]
        )
        let warnings = ledger.claimWarnings(for: results, now: current)
        defaults.set(ledger.storage, forKey: ProviderUsageWarningSettings.ledgerKey)
        for warning in warnings {
            post(Self.title, Self.body(for: warning, now: current))
        }
    }

    static var title: String {
        String(localized: "usage.warning.title", defaultValue: "Usage warning")
    }

    static func body(for warning: ProviderUsageWarning, now: Date) -> String {
        let provider: String
        switch warning.provider {
        case .claude: provider = "Claude"
        case .codex: provider = "Codex"
        case .antigravity: provider = "Antigravity"
        }
        let window: String
        switch warning.window {
        case .fiveHour:
            window = String(localized: "usage.warning.window.fiveHour", defaultValue: "5-hour")
        case .sevenDay:
            window = String(localized: "usage.warning.window.sevenDay", defaultValue: "7-day")
        }
        let sameDay = Calendar.current.isDate(warning.resetsAt, inSameDayAs: now)
        let resets = warning.resetsAt.formatted(date: sameDay ? .omitted : .abbreviated, time: .shortened)
        let percent = warning.usedPercent
        return String(
            localized: "usage.warning.body",
            defaultValue: "\(provider)'s \(window) window is at \(percent)%. It resets at \(resets)."
        )
    }
}
