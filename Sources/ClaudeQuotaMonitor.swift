import Combine
import CoreFoundation
import Darwin
import Foundation

/// One rate-limit window ("5h" or "7d") read from `~/.claude/tmp/rate-limits.json`.
struct ClaudeQuotaWindow: Equatable {
    let reportedPercent: Int
    var usedPercent: Int { min(max(reportedPercent, 0), 100) }
    let resetsAt: Date
}

/// A single point-in-time read of the Engine statusline's local rate-limit file.
///
/// Claude Code writes only the windows it currently has, so either may be absent; at least one is
/// always present.
struct ClaudeQuotaSnapshot: Equatable {
    let fiveHour: ClaudeQuotaWindow?
    let sevenDay: ClaudeQuotaWindow?
    let updatedAt: Date
}

/// Parses `~/.claude/tmp/rate-limits.json` contents into a `ClaudeQuotaSnapshot`.
///
/// Parsing is total: any missing key, wrong type, or unparseable timestamp yields `nil`
/// rather than throwing or producing a partial/garbage value. The file is written by an
/// external tool (Engine) we don't control, so this must never crash on malformed
/// input.
enum ClaudeQuotaSnapshotParser {
    static func parse(data: Data) -> ClaudeQuotaSnapshot? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard
            let fiveHour = optionalWindow(json["five_hour"]),
            let sevenDay = optionalWindow(json["seven_day"]),
            fiveHour != nil || sevenDay != nil,
            let updatedAtMillis = integer(json["updated_at"])
        else {
            return nil
        }

        let updatedAt = Date(timeIntervalSince1970: Double(updatedAtMillis) / 1000)
        return ClaudeQuotaSnapshot(fiveHour: fiveHour, sevenDay: sevenDay, updatedAt: updatedAt)
    }

    /// `.some(nil)` for an absent window; `nil` for a present window that does not parse.
    private static func optionalWindow(_ raw: Any?) -> ClaudeQuotaWindow?? {
        guard let raw, !(raw is NSNull) else { return .some(nil) }
        guard let dictionary = raw as? [String: Any], let window = parseWindow(dictionary) else {
            return nil
        }
        return .some(window)
    }

    private static func integer(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number as? Int
    }

    private static func parseWindow(_ raw: [String: Any]) -> ClaudeQuotaWindow? {
        guard
            let usedPercentage = integer(raw["used_percentage"]),
            let resetsAtString = raw["resets_at"] as? String,
            let resetsAtEpochSeconds = Double(resetsAtString),
            resetsAtEpochSeconds.isFinite,
            resetsAtEpochSeconds >= 0,
            resetsAtEpochSeconds <= Date.distantFuture.timeIntervalSince1970
        else {
            return nil
        }

        return ClaudeQuotaWindow(
            reportedPercent: usedPercentage,
            resetsAt: Date(timeIntervalSince1970: resetsAtEpochSeconds)
        )
    }
}

enum ProviderUsageProvider: Int, CaseIterable, Comparable, Sendable {
    case claude
    case codex
    case antigravity

    static func < (lhs: ProviderUsageProvider, rhs: ProviderUsageProvider) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct ProviderUsageWindow: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let usedPercent: Int
    /// `nil` when the provider reports no pending reset, such as a window nothing has used yet.
    let resetsAt: Date?
    /// Length of the window, when the provider reports it. Usage warnings need it.
    var durationMinutes: Int?
}

struct ProviderUsageCredits: Equatable, Sendable {
    let balance: String?
    let isUnlimited: Bool

    /// The balance with grouping and at most two decimals ("7,599.80"). A balance that is
    /// not a finite number is returned as the provider sent it.
    func displayBalance(locale: Locale = .current) -> String? {
        guard let balance else { return nil }
        guard Double(balance)?.isFinite == true,
              let value = Decimal(string: balance, locale: Locale(identifier: "en_US_POSIX")) else { return balance }
        var unrounded = value
        var rounded = Decimal()
        NSDecimalRound(&rounded, &unrounded, 2, .plain)
        var whole = Decimal()
        var copy = rounded
        NSDecimalRound(&whole, &copy, 0, .plain)
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.minimumFractionDigits = rounded == whole ? 0 : 2
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSDecimalNumber(decimal: rounded)) ?? balance
    }
}

struct ProviderUsageSummary: Equatable, Sendable {
    let plan: String?
    let credits: ProviderUsageCredits?
    let resetCreditsAvailable: Int?
}

enum ProviderUsageDurationLabel {
    static func format(minutes: Int) -> String {
        let value: Int
        let format: String
        if minutes.isMultiple(of: 1_440) {
            value = minutes / 1_440
            format = String(localized: "sidebar.usage.duration.days", defaultValue: "%@d")
        } else if minutes.isMultiple(of: 60) {
            value = minutes / 60
            format = String(localized: "sidebar.usage.duration.hours", defaultValue: "%@h")
        } else {
            value = minutes
            format = String(localized: "sidebar.usage.duration.minutes", defaultValue: "%@m")
        }
        return String.localizedStringWithFormat(format, String(value))
    }
}

struct ProviderUsageSnapshot: Equatable, Sendable {
    let provider: ProviderUsageProvider
    let windows: [ProviderUsageWindow]
    let summary: ProviderUsageSummary?
    let observedAt: Date?
    /// Engine needs the original range check, before the sidebar rounds or clamps a percentage.
    let percentagesInRange: Bool

    init(
        provider: ProviderUsageProvider,
        windows: [ProviderUsageWindow],
        summary: ProviderUsageSummary? = nil,
        observedAt: Date? = nil,
        percentagesInRange: Bool = true
    ) {
        self.provider = provider
        self.windows = windows
        self.summary = summary
        self.observedAt = observedAt
        self.percentagesInRange = percentagesInRange && windows.allSatisfy { (0...100).contains($0.usedPercent) }
    }
}

/// Only the currently signed-in seat can be described by the sidebar.
/// Engine owns model availability, project authorization and freshness checks.
struct EngineCapacityExport: Encodable, Sendable {
    enum SyncOutcome: Equatable, Sendable {
        case skipped
        case synced
        case failed
    }

    struct Reading: Encodable, Sendable {
        let account = "current"
        let pool: String
        let observedAt: Int64
        let remaining: Int
    }

    let capacity: [Reading]

    static func directoryURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".engine", isDirectory: true)
    }

    static func isConfigured(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        var info = stat()
        let path = directoryURL(home: home).path
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    init(snapshots: [ProviderUsageSnapshot], now: Date) {
        capacity = snapshots.flatMap { snapshot -> [Reading] in
            guard snapshot.percentagesInRange,
                  let observed = snapshot.observedAt, observed <= now,
                  let milliseconds = Int64(exactly: (observed.timeIntervalSince1970 * 1000).rounded()),
                  milliseconds >= 0 else { return [] }
            var remaining: [String: Int] = [:]
            for window in snapshot.windows {
                if let reset = window.resetsAt {
                    guard reset > now else { continue }
                } else if snapshot.provider != .antigravity || window.usedPercent != 0 {
                    continue
                }
                let pool: String
                switch (snapshot.provider, window.id, window.durationMinutes) {
                case (.claude, "claude.five_hour", _), (.claude, "claude.seven_day", _): pool = "claude"
                case (.codex, "codex.primary", _), (.codex, "codex.secondary", _): pool = "codex"
                case (.antigravity, "antigravity.gemini-5h", 300),
                     (.antigravity, "antigravity.gemini-weekly", 10_080):
                    pool = "agy-gemini"
                case (.antigravity, "antigravity.3p-5h", 300),
                     (.antigravity, "antigravity.3p-weekly", 10_080):
                    pool = "agy-claude"
                default: continue
                }
                remaining[pool] = min(remaining[pool] ?? 100, 100 - window.usedPercent)
            }
            return remaining.map { Reading(pool: $0.key, observedAt: milliseconds, remaining: $0.value) }
        }.sorted { $0.pool < $1.pool }
    }

    func saveIfConfigured(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> SyncOutcome {
        var info = stat()
        let directory = Self.directoryURL(home: home)
        if lstat(directory.path, &info) != 0 {
            return errno == ENOENT ? .skipped : .failed
        }
        do {
            try save(home: home)
            return .synced
        } catch {
            return .failed
        }
    }

    func save(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        let directory = Self.directoryURL(home: home)
        guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else {
            throw CocoaError(.fileWriteNoPermission)
        }
        // Anchor creation and publication to the same private directory.
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let temporary = ".capacity-\(UUID().uuidString)"
        let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { unlinkat(dir, temporary, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: JSONEncoder().encode(self))
        try handle.close()
        guard renameat(dir, temporary, dir, "programa-capacity.json") == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

enum ProviderUsageResult: Equatable, Sendable {
    case available(ProviderUsageSnapshot)
    case unavailable(ProviderUsageProvider)
    case failed(ProviderUsageProvider, String)

    var provider: ProviderUsageProvider {
        switch self {
        case let .available(snapshot):
            snapshot.provider
        case let .unavailable(provider), let .failed(provider, _):
            provider
        }
    }
}

protocol ProviderUsageFetching: Sendable {
    var provider: ProviderUsageProvider { get }
    func fetch() async -> ProviderUsageResult
}

extension ProviderUsageFetching {
    /// First executable `name` on PATH, then in the common user/Homebrew install locations,
    /// then in `extraCandidates`.
    static func resolveExecutable(named name: String, extraCandidates: [String] = []) -> URL? {
        let fileManager = FileManager.default
        var candidates: [String] = []
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates.append(contentsOf: path.split(separator: ":").map { "\($0)/\(name)" })
        }

        let home = fileManager.homeDirectoryForCurrentUser.path
        candidates.append(contentsOf: [
            "\(home)/.local/bin/\(name)",
            "\(home)/.bun/bin/\(name)",
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
        ])
        candidates.append(contentsOf: extraCandidates)

        var seen: Set<String> = []
        for candidate in candidates where seen.insert(candidate).inserted {
            if isBundledProgramaWrapper(candidate, executableName: name) {
                continue
            }
            if fileManager.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }

    /// Skips Programa's own bundled `Contents/Resources/bin/<name>` wrapper scripts (including
    /// symlinks pointing to them) so background usage probes execute the real CLI directly
    /// instead of re-entering hooks.
    static func isBundledProgramaWrapper(_ path: String, executableName: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        if let bundleBin = Bundle.main.resourceURL?.appendingPathComponent("bin", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path,
           resolved == "\(bundleBin)/\(executableName)" {
            return true
        }
        return resolved.contains("/Programa") && resolved.hasSuffix(".app/Contents/Resources/bin/\(executableName)")
    }
}

enum EngineCapacitySyncState: Equatable {
    case idle
    case synced(Date)
    case failed
}

@MainActor
final class ProviderUsageStore: ObservableObject {
    static let shared = ProviderUsageStore()
    @Published private(set) var results: [ProviderUsageResult] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var engineSyncState: EngineCapacitySyncState = .idle
    @Published private(set) var fleetState: FleetMonitorState = .unconfigured

    private let fetchers: [any ProviderUsageFetching]
    private let capacitySyncer: (@Sendable ([ProviderUsageSnapshot], Date) -> EngineCapacityExport.SyncOutcome)?
    private let fleetFetcher: (@Sendable () async -> FleetFetchResult)?
    private var refreshGeneration = 0
    private var refreshTask: Task<[(Int, ProviderUsageResult)], Never>?
    private var fleetTask: Task<Void, Never>?
    private var engineSyncGeneration = 0
    private var engineSyncTask: Task<Void, Never>?

    init(
        fetchers: [any ProviderUsageFetching],
        capacitySyncer: (@Sendable ([ProviderUsageSnapshot], Date) -> EngineCapacityExport.SyncOutcome)? = nil,
        fleetFetcher: (@Sendable () async -> FleetFetchResult)? = nil
    ) {
        self.fetchers = fetchers
        self.capacitySyncer = capacitySyncer
        self.fleetFetcher = fleetFetcher
    }

    convenience init() {
        self.init(
            fetchers: [
                ClaudeProviderUsageFetcher(),
                CodexProviderUsageFetcher(),
                AntigravityProviderUsageFetcher(),
            ],
            capacitySyncer: { snapshots, now in
                EngineCapacityExport(snapshots: snapshots, now: now).saveIfConfigured()
            },
            fleetFetcher: {
                await FleetStatusFetcher.shared.fetch()
            }
        )
    }

    func refresh() async {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        isRefreshing = true
        let fetchers = self.fetchers

        startFleetRefresh(generation: generation)

        refreshTask?.cancel()
        let task = Task {
            await withTaskGroup(
                of: (Int, ProviderUsageResult).self,
                returning: [(Int, ProviderUsageResult)].self
            ) { group in
                for (index, fetcher) in fetchers.enumerated() {
                    group.addTask {
                        (index, await fetcher.fetch())
                    }
                }

                var collected: [(Int, ProviderUsageResult)] = []
                for await result in group {
                    collected.append(result)
                    // A slow provider (the Antigravity CLI can take a minute) must not hold back
                    // the others, so each result shows as soon as it arrives.
                    self.publishPartial(result.1, generation: generation)
                }
                return collected
            }
        }
        refreshTask = task
        let fetchedResults = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        guard generation == refreshGeneration else { return }
        refreshTask = nil
        guard !task.isCancelled else {
            isRefreshing = false
            return
        }

        var resultByProvider: [ProviderUsageProvider: ProviderUsageResult] = [:]
        for (_, result) in fetchedResults.sorted(by: { $0.0 < $1.0 }) {
            resultByProvider[result.provider] = result
        }
        results = ProviderUsageProvider.allCases.compactMap { resultByProvider[$0] }
        isRefreshing = false
        syncEngineCapacityIfNeeded()
    }

    private func startFleetRefresh(generation: Int) {
        fleetTask?.cancel()
        guard let fleetFetcher else {
            fleetTask = nil
            fleetState = .unconfigured
            return
        }
        let previousSnapshot = fleetState.snapshot
        if fleetState.isVisible {
            fleetState = .loading(previous: previousSnapshot)
        }
        fleetTask = Task { [weak self] in
            let result = await fleetFetcher()
            guard let self, self.refreshGeneration == generation, !Task.isCancelled else { return }
            self.fleetTask = nil
            switch result {
            case .unconfigured:
                self.fleetState = .unconfigured
            case .available(let snapshot):
                self.fleetState = .loaded(snapshot)
            case .failed(let message):
                self.fleetState = .failed(message, previous: previousSnapshot)
            }
        }
    }

    private func publishPartial(_ result: ProviderUsageResult, generation: Int) {
        guard generation == refreshGeneration else { return }
        var resultByProvider = Dictionary(results.map { ($0.provider, $0) }, uniquingKeysWith: { _, new in new })
        resultByProvider[result.provider] = result
        results = ProviderUsageProvider.allCases.compactMap { resultByProvider[$0] }
        syncEngineCapacityIfNeeded()
    }

    func retryEngineCapacitySync() {
        syncEngineCapacityIfNeeded()
    }

    private func syncEngineCapacityIfNeeded() {
        guard let capacitySyncer else { return }
        let snapshots = results.compactMap { result -> ProviderUsageSnapshot? in
            guard case let .available(snapshot) = result else { return nil }
            return snapshot
        }
        guard !snapshots.isEmpty else { return }

        engineSyncGeneration &+= 1
        let generation = engineSyncGeneration
        let now = Date()
        engineSyncTask?.cancel()
        engineSyncTask = Task { [weak self] in
            let outcome = await Task.detached(priority: .utility) {
                capacitySyncer(snapshots, now)
            }.value
            guard let self, self.engineSyncGeneration == generation else { return }
            switch outcome {
            case .skipped:
                self.engineSyncState = .idle
            case .synced:
                self.engineSyncState = .synced(now)
            case .failed:
                self.engineSyncState = .failed
            }
        }
    }

    func cancelRefresh() {
        refreshGeneration &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        fleetTask?.cancel()
        fleetTask = nil
        if case .loading(let previous) = fleetState {
            fleetState = previous.map(FleetMonitorState.loaded) ?? .unconfigured
        }
        isRefreshing = false
    }
}

enum ClaudeUsageSnapshotParser {
    static func parse(
        data: Data,
        now: Date? = nil,
        summary: ProviderUsageSummary? = nil
    ) -> ProviderUsageResult {
        guard let snapshot = ClaudeQuotaSnapshotParser.parse(data: data) else {
            return .failed(
                .claude,
                String(
                    localized: "sidebar.usage.error.claudeInvalid",
                    defaultValue: "Claude usage data is invalid."
                )
            )
        }

        let keepWindow: (ClaudeQuotaWindow) -> Bool = { window in
            guard let now else { return true }
            return window.resetsAt > now
        }

        let windows: [ProviderUsageWindow] = [
            snapshot.fiveHour.flatMap { window -> ProviderUsageWindow? in
                guard keepWindow(window) else { return nil }
                return ProviderUsageWindow(
                    id: "claude.five_hour",
                    label: String(
                        localized: "sidebar.usage.window.currentSession",
                        defaultValue: "Current session"
                    ),
                    usedPercent: window.usedPercent,
                    resetsAt: window.resetsAt,
                    durationMinutes: 300
                )
            },
            snapshot.sevenDay.flatMap { window -> ProviderUsageWindow? in
                guard keepWindow(window) else { return nil }
                return ProviderUsageWindow(
                    id: "claude.seven_day",
                    label: String(
                        localized: "sidebar.usage.window.weekly",
                        defaultValue: "Weekly"
                    ),
                    usedPercent: window.usedPercent,
                    resetsAt: window.resetsAt,
                    durationMinutes: 10_080
                )
            },
        ].compactMap { $0 }

        guard !windows.isEmpty else {
            return .failed(
                .claude,
                String(
                    localized: "sidebar.usage.error.claudeNoActiveWindow",
                    defaultValue: "Signed in to Claude Code. Start a Claude turn to refresh usage."
                )
            )
        }

        return .available(
            ProviderUsageSnapshot(
                provider: .claude,
                windows: windows,
                summary: summary,
                observedAt: snapshot.updatedAt,
                percentagesInRange: [snapshot.fiveHour, snapshot.sevenDay].compactMap { $0 }.allSatisfy {
                    (0...100).contains($0.reportedPercent)
                }
            )
        )
    }
}

/// Streams pipe output through `readabilityHandler` instead of `FileHandle.bytes`.
///
/// Foundation serves every `FileHandle.bytes` sequence from one shared IO actor
/// that performs blocking reads one at a time. A single idle pipe, such as an
/// app server's silent stderr, therefore starves every other reader in the
/// process, and both provider probes time out together.
enum ProviderUsagePipeReader {
    static func chunks(from handle: FileHandle) -> AsyncStream<Data> {
        AsyncStream { continuation in
            handle.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(data)
                }
            }
            continuation.onTermination = { _ in
                handle.readabilityHandler = nil
            }
        }
    }
}

struct ClaudeProviderUsageFetcher: ProviderUsageFetching {
    let provider = ProviderUsageProvider.claude

    private static let maximumCacheBytes = 1_048_576
    private static let maximumAuthResponseBytes = 65_536
    /// A weekly rate-limit window remains active for up to 7 days after the last Claude turn.
    /// Individual windows whose `resetsAt` has already passed are filtered out in `ClaudeUsageSnapshotParser`.
    private static let maximumCacheAge: TimeInterval = 7 * 24 * 3_600

    func fetch() async -> ProviderUsageResult {
        guard let executableURL = Self.resolveExecutable(named: "claude") else {
            return .unavailable(.claude)
        }
        let cacheURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/tmp/rate-limits.json")
        return await Self.fetch(
            executableURL: executableURL,
            cacheURL: cacheURL,
            timeout: 5,
            now: Date()
        )
    }

    private static func fetch(
        executableURL: URL,
        cacheURL: URL,
        timeout: TimeInterval,
        now: Date
    ) async -> ProviderUsageResult {
        switch await authStatus(executableURL: executableURL, timeout: timeout) {
        case .loggedOut:
            return .failed(
                .claude,
                String(
                    localized: "sidebar.usage.error.claudeSignedOut",
                    defaultValue: "Claude Code is signed out. Run `claude auth login` to view usage."
                )
            )
        case .failed:
            return .failed(
                .claude,
                String(
                    localized: "sidebar.usage.error.claudeRead",
                    defaultValue: "Claude usage could not be read."
                )
            )
        case let .loggedIn(plan):
            let summary = plan.map { ProviderUsageSummary(plan: $0, credits: nil, resetCreditsAvailable: nil) }
            return await fetchCache(fileURL: cacheURL, now: now, summary: summary)
        }
    }

    private static func fetchCache(
        fileURL: URL,
        now: Date,
        summary: ProviderUsageSummary?
    ) async -> ProviderUsageResult {
        await Task.detached(priority: .utility) {
            switch readSafeCache(at: fileURL) {
            case .missing:
                return .failed(
                    .claude,
                    String(
                        localized: "sidebar.usage.error.claudeNoActiveWindow",
                        defaultValue: "Signed in to Claude Code. Start a Claude turn to refresh usage."
                    )
                )
            case .unsafe:
                // Never read through symlinks, directories, or oversized files.
                return .unavailable(.claude)
            case let .data(data):
                guard let snapshot = ClaudeQuotaSnapshotParser.parse(data: data),
                      snapshot.updatedAt <= now.addingTimeInterval(60) else {
                    return .failed(
                        .claude,
                        String(
                            localized: "sidebar.usage.error.claudeInvalid",
                            defaultValue: "Claude usage data is invalid."
                        )
                    )
                }
                guard now.timeIntervalSince(snapshot.updatedAt) <= maximumCacheAge else {
                    return .failed(
                        .claude,
                        String(
                            localized: "sidebar.usage.error.claudeNoActiveWindow",
                            defaultValue: "Signed in to Claude Code. Start a Claude turn to refresh usage."
                        )
                    )
                }
                return ClaudeUsageSnapshotParser.parse(data: data, now: now, summary: summary)
            }
        }.value
    }

    private enum AuthStatus {
        case loggedIn(plan: String?)
        case loggedOut
        case failed
    }

    private enum SafeCacheReadResult {
        case missing
        case unsafe
        case data(Data)
    }

    private actor BoundedCapture {
        private var data = Data()
        private var isFinished = false
        private var failed = false

        func append(_ chunk: Data) {
            guard !failed else { return }
            guard data.count + chunk.count <= ClaudeProviderUsageFetcher.maximumAuthResponseBytes else {
                data.removeAll(keepingCapacity: false)
                failed = true
                return
            }
            data.append(chunk)
        }

        func finish(readFailed: Bool) {
            failed = failed || readFailed
            isFinished = true
        }

        func snapshot() -> (data: Data, isFinished: Bool, failed: Bool) {
            (data, isFinished, failed)
        }
    }

    private actor ProcessExitWaiter {
        private var exited = false
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

        func markExited() {
            guard !exited else { return }
            exited = true
            let pending = Array(waiters.values)
            waiters.removeAll()
            for continuation in pending {
                continuation.resume()
            }
        }

        private func cancelWaiter(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume()
        }

        func wait() async {
            if exited || Task.isCancelled { return }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if exited || Task.isCancelled {
                        continuation.resume()
                    } else {
                        waiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }
    }

    static func awaitUntilDeadline<T: Sendable>(
        deadline: ContinuousClock.Instant,
        operation: @escaping @Sendable () async -> T
    ) async -> T? {
        let now = ContinuousClock().now
        guard now < deadline, !Task.isCancelled else { return nil }
        return await withTaskGroup(of: T?.self) { group in
            group.addTask {
                await operation()
            }
            group.addTask {
                try? await Task.sleep(until: deadline, clock: .continuous)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    static func terminateProcess(_ process: Process, waitForKill: Bool = false) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        let waitExit: (Int) -> Void = { milliseconds in
            guard process.isRunning else { return }
            let semaphore = DispatchSemaphore(value: 0)
            let source = DispatchSource.makeProcessSource(
                identifier: pid,
                eventMask: .exit,
                // A user-initiated refresh waits synchronously for this exit signal.
                queue: .global(qos: .userInitiated)
            )
            source.setEventHandler {
                semaphore.signal()
            }
            source.resume()
            defer { source.cancel() }
            if process.isRunning {
                _ = semaphore.wait(timeout: .now() + .milliseconds(milliseconds))
            }
        }

        process.terminate()
        waitExit(100)
        if process.isRunning {
            _ = Darwin.kill(pid, SIGKILL)
            if waitForKill {
                waitExit(100)
            }
        }
    }

    private static func authStatus(executableURL: URL, timeout: TimeInterval) async -> AuthStatus {
        let process = Process()
        let stdout = Pipe()
        let exitWaiter = ProcessExitWaiter()
        process.executableURL = executableURL
        process.arguments = ["auth", "status", "--json"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in
            Task { await exitWaiter.markExited() }
        }

        do {
            try process.run()
            try? stdout.fileHandleForWriting.close()
        } catch {
            return .failed
        }

        let capture = BoundedCapture()
        let reader = Task {
            for await chunk in ProviderUsagePipeReader.chunks(from: stdout.fileHandleForReading) {
                await capture.append(chunk)
            }
            await capture.finish(readFailed: Task.isCancelled)
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(Int64(max(timeout, 0) * 1_000)))
        _ = await awaitUntilDeadline(deadline: deadline) {
            await withTaskCancellationHandler {
                await reader.value
            } onCancel: {
                reader.cancel()
            }
            return true
        }
        var snapshot = await capture.snapshot()

        if snapshot.isFinished, !snapshot.failed, process.isRunning {
            _ = await awaitUntilDeadline(deadline: deadline) {
                await exitWaiter.wait()
                return true
            }
        }
        if process.isRunning {
            terminateProcess(process)
        }
        if !snapshot.isFinished {
            reader.cancel()
        }
        _ = await reader.value
        snapshot = await capture.snapshot()
        try? stdout.fileHandleForReading.close()

        guard !Task.isCancelled,
              snapshot.isFinished,
              !snapshot.failed,
              !process.isRunning else {
            return .failed
        }
        // The CLI exits non-zero when signed out while still printing
        // `{"loggedIn": false}`; a parseable answer beats the exit status.
        guard let object = try? JSONSerialization.jsonObject(with: snapshot.data) as? [String: Any],
              let loggedIn = object["loggedIn"] as? Bool else {
            return .failed
        }
        guard loggedIn else { return .loggedOut }
        let rawPlan = (object["subscriptionType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let plan = (rawPlan?.isEmpty == false) ? rawPlan : nil
        return .loggedIn(plan: plan)
    }

    private static func readSafeCache(at url: URL) -> SafeCacheReadResult {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            return errno == ENOENT ? .missing : .unsafe
        }
        defer { Darwin.close(descriptor) }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size >= 0,
              metadata.st_size <= maximumCacheBytes else {
            return .unsafe
        }

        var data = Data()
        data.reserveCapacity(Int(metadata.st_size))
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { break }
            guard count > 0, data.count + count <= maximumCacheBytes else { return .unsafe }
            data.append(buffer, count: count)
        }
        return .data(data)
    }

    #if DEBUG
    static func fetchForTesting(
        executableURL: URL,
        cacheURL: URL,
        timeout: TimeInterval,
        now: Date
    ) async -> ProviderUsageResult {
        await fetch(
            executableURL: executableURL,
            cacheURL: cacheURL,
            timeout: timeout,
            now: now
        )
    }
#endif

}

enum CodexUsageSnapshotParser {
    static func parse(accountData: Data, rateLimitsData: Data) -> ProviderUsageResult {
        guard
            let accountEnvelope = jsonObject(accountData),
            accountEnvelope["error"] == nil,
            accountEnvelope.keys.contains("result"),
            let accountResult = accountEnvelope["result"] as? [String: Any],
            accountResult.keys.contains("account")
        else {
            return failure()
        }

        if accountResult["account"] is NSNull {
            return .unavailable(.codex)
        }
        guard accountResult["account"] is [String: Any] else {
            return failure()
        }

        guard
            let rateEnvelope = jsonObject(rateLimitsData),
            rateEnvelope["error"] == nil,
            rateEnvelope.keys.contains("result"),
            let rateResult = rateEnvelope["result"] as? [String: Any],
            rateResult.keys.contains("rateLimits") || rateResult.keys.contains("rateLimitsByLimitId")
        else {
            return failure()
        }

        let aggregate: [String: Any]
        if let rawAggregate = rateResult["rateLimits"], !(rawAggregate is NSNull) {
            guard let parsedAggregate = rawAggregate as? [String: Any] else { return failure() }
            aggregate = parsedAggregate
        } else {
            guard let rawByLimit = rateResult["rateLimitsByLimitId"] else {
                return .unavailable(.codex)
            }
            if rawByLimit is NSNull {
                return .unavailable(.codex)
            }
            guard let byLimit = rawByLimit as? [String: Any] else { return failure() }
            guard let rawFallback = byLimit["codex"] else { return .unavailable(.codex) }
            guard let parsedFallback = rawFallback as? [String: Any] else { return failure() }
            aggregate = parsedFallback
        }
        guard let primary = optionalWindow(aggregate["primary"]),
              let secondary = optionalWindow(aggregate["secondary"]) else {
            return failure()
        }
        var windows: [ProviderUsageWindow] = []
        var percentagesInRange = true
        for (name, rawWindow) in [("primary", primary), ("secondary", secondary)] {
            guard let rawWindow else { continue }
            guard let percent = finiteNumber(rawWindow["usedPercent"]),
                  let window = parseWindow(rawWindow, id: "codex.\(name)", usedPercentNumber: percent) else {
                return failure()
            }
            if !(0...100).contains(percent) { percentagesInRange = false }
            windows.append(window)
        }

        guard !windows.isEmpty else {
            return .unavailable(.codex)
        }
        return .available(
            ProviderUsageSnapshot(
                provider: .codex,
                windows: windows,
                summary: parseSummary(aggregate: aggregate, rateResult: rateResult),
                observedAt: Date(),
                percentagesInRange: percentagesInRange
            )
        )
    }

    private static func jsonObject(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// An outer optional distinguishes an absent/null window from a malformed value.
    private static func optionalWindow(_ raw: Any?) -> [String: Any]?? {
        guard let raw, !(raw is NSNull) else { return .some(nil) }
        guard let window = raw as? [String: Any] else { return nil }
        return .some(window)
    }

    private static func parseWindow(
        _ raw: [String: Any],
        id: String,
        usedPercentNumber: Double
    ) -> ProviderUsageWindow? {
        guard
            let durationNumber = finiteNumber(raw["windowDurationMins"]),
            let resetsAt = finiteNumber(raw["resetsAt"])
        else {
            return nil
        }

        guard durationNumber > 0,
              durationNumber < Double(Int.max),
              resetsAt >= 0,
              resetsAt <= Date.distantFuture.timeIntervalSince1970 else { return nil }
        let durationMinutes = Int(durationNumber.rounded())
        guard durationMinutes > 0 else { return nil }
        let usedPercent = Int(min(max(usedPercentNumber, 0), 100).rounded())
        return ProviderUsageWindow(
            id: id,
            label: semanticLabel(durationMinutes: durationMinutes),
            usedPercent: usedPercent,
            resetsAt: Date(timeIntervalSince1970: resetsAt),
            durationMinutes: durationMinutes
        )
    }

    private static func semanticLabel(durationMinutes: Int) -> String {
        if durationMinutes < 10_080 {
            return String(
                localized: "sidebar.usage.window.currentWindow",
                defaultValue: "Current window"
            )
        }
        if durationMinutes == 10_080 {
            return String(localized: "sidebar.usage.window.weekly", defaultValue: "Weekly")
        }
        return ProviderUsageDurationLabel.format(minutes: durationMinutes)
    }

    private static func parseSummary(
        aggregate: [String: Any],
        rateResult: [String: Any]
    ) -> ProviderUsageSummary? {
        let plan = nonEmptyString(aggregate["planType"])

        var credits: ProviderUsageCredits?
        if let rawCredits = aggregate["credits"] as? [String: Any] {
            let hasCredits = rawCredits["hasCredits"] as? Bool == true
            let isUnlimited = rawCredits["unlimited"] as? Bool == true
            if hasCredits || isUnlimited {
                credits = ProviderUsageCredits(
                    balance: nonEmptyString(rawCredits["balance"]),
                    isUnlimited: isUnlimited
                )
            }
        }

        var resetCreditsAvailable: Int?
        if let resetCredits = rateResult["rateLimitResetCredits"] as? [String: Any],
           let count = finiteNumber(resetCredits["availableCount"]),
           count > 0,
           count < Double(Int.max) {
            resetCreditsAvailable = Int(count.rounded())
        }

        guard plan != nil || credits != nil || resetCreditsAvailable != nil else { return nil }
        return ProviderUsageSummary(
            plan: plan,
            credits: credits,
            resetCreditsAvailable: resetCreditsAvailable
        )
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let value = raw as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func finiteNumber(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let value = number.doubleValue
        return value.isFinite ? value : nil
    }

    private static func failure() -> ProviderUsageResult {
        .failed(
            .codex,
            String(
                localized: "sidebar.usage.error.codexInvalid",
                defaultValue: "OpenAI returned invalid usage data."
            )
        )
    }
}

struct CodexProviderUsageFetcher: ProviderUsageFetching {
    let provider = ProviderUsageProvider.codex

    func fetch() async -> ProviderUsageResult {
        guard let executableURL = Self.resolveExecutable(
            named: "codex",
            extraCandidates: ["/Applications/Codex.app/Contents/Resources/codex"]
        ) else {
            return .unavailable(.codex)
        }

        return await Self.fetch(executableURL: executableURL, timeout: 5)
    }

    private static func fetch(executableURL: URL, timeout: TimeInterval) async -> ProviderUsageResult {
        switch await Self.runAppServer(executableURL: executableURL, timeout: timeout) {
        case let .responses(account, rateLimits):
            return CodexUsageSnapshotParser.parse(accountData: account, rateLimitsData: rateLimits)
        case .unavailable:
            return .unavailable(.codex)
        case .failed:
            return .failed(
                .codex,
                String(
                    localized: "sidebar.usage.error.codexRead",
                    defaultValue: "OpenAI usage could not be read."
                )
            )
        }
    }

    #if DEBUG
    static func fetchForTesting(executableURL: URL, timeout: TimeInterval) async -> ProviderUsageResult {
        await fetch(executableURL: executableURL, timeout: timeout)
    }
    #endif

    private enum AppServerOutcome {
        case responses(account: Data, rateLimits: Data)
        case unavailable
        case failed
    }

    private enum InitializeState: Equatable, Sendable {
        case pending
        case succeeded
        case failed
    }

    private struct CollectedResponses: Sendable {
        var initializeState = InitializeState.pending
        var account: Data?
        var rateLimits: Data?
        var exceededCaptureLimit = false
        var readFailed = false
        var finished = false
    }

    private actor AppServerResponseInbox {
        private var responses = CollectedResponses()
        private var waiters: [UUID: (predicate: (CollectedResponses) -> Bool, continuation: CheckedContinuation<CollectedResponses, Never>)] = [:]

        private func notifyWaiters() {
            let readyIDs = waiters.compactMap { id, entry in
                entry.predicate(responses) ? id : nil
            }
            for id in readyIDs {
                if let entry = waiters.removeValue(forKey: id) {
                    entry.continuation.resume(returning: responses)
                }
            }
        }

        private func cancelWaiter(_ id: UUID) {
            if let entry = waiters.removeValue(forKey: id) {
                entry.continuation.resume(returning: responses)
            }
        }

        func consume(_ line: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let responseID = CodexProviderUsageFetcher.rpcID(object["id"]) else {
                return
            }

            switch responseID {
            case 0:
                if object["error"] != nil {
                    responses.initializeState = .failed
                } else if object["result"] is [String: Any] {
                    responses.initializeState = .succeeded
                } else {
                    responses.initializeState = .failed
                }
            case 1 where responses.initializeState == .succeeded:
                responses.account = CodexProviderUsageFetcher.sanitizedAccountEnvelope(object)
            case 2 where responses.initializeState == .succeeded:
                responses.rateLimits = try? JSONSerialization.data(withJSONObject: object)
            default:
                break
            }
            notifyWaiters()
        }

        func markExceededCaptureLimit() {
            responses.exceededCaptureLimit = true
            notifyWaiters()
        }

        func finish(readFailed: Bool) {
            responses.readFailed = responses.readFailed || readFailed
            responses.finished = true
            notifyWaiters()
        }

        func waitUntil(_ predicate: @escaping @Sendable (CollectedResponses) -> Bool) async -> CollectedResponses {
            if predicate(responses) || Task.isCancelled {
                return responses
            }
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if predicate(responses) || Task.isCancelled {
                        continuation.resume(returning: responses)
                    } else {
                        waiters[id] = (predicate: predicate, continuation: continuation)
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }

        func snapshot() -> CollectedResponses {
            responses
        }
    }

    private static func runAppServer(
        executableURL: URL,
        timeout: TimeInterval
    ) async -> AppServerOutcome {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(Int64(max(timeout, 0) * 1_000)))
        guard !Task.isCancelled, clock.now < deadline else { return .failed }
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()

        process.executableURL = executableURL
        process.arguments = ["app-server"]
        process.standardInput = stdin
        process.standardOutput = stdout
        // Stderr is intentionally discarded; an attached pipe would need its own
        // reader, and an idle reader starves the stdout reader (see ProviderUsagePipeReader).
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            try? stdout.fileHandleForWriting.close()
        } catch {
            return .failed
        }

        let inbox = AppServerResponseInbox()
        let responseReader = Task {
            await collectResponses(from: stdout.fileHandleForReading, into: inbox)
        }
        var outcome = AppServerOutcome.failed

        do {
            // Process launch consumes the same budget as the handshake and usage requests.
            guard !Task.isCancelled, clock.now < deadline else { throw CancellationError() }
            try stdin.fileHandleForWriting.write(contentsOf: initializeRequestPayload())

            let initResponses = await ClaudeProviderUsageFetcher.awaitUntilDeadline(deadline: deadline) {
                await inbox.waitUntil {
                    $0.initializeState != .pending || $0.exceededCaptureLimit || $0.readFailed || $0.finished
                }
            }
            var responses = if let initResponses { initResponses } else { await inbox.snapshot() }

            if responses.initializeState == .succeeded,
               !responses.exceededCaptureLimit,
               !responses.readFailed,
               !Task.isCancelled,
               clock.now < deadline {
                try stdin.fileHandleForWriting.write(contentsOf: usageRequestPayload())

                let usageResponses = await ClaudeProviderUsageFetcher.awaitUntilDeadline(deadline: deadline) {
                    await inbox.waitUntil {
                        ($0.account != nil && $0.rateLimits != nil) || $0.exceededCaptureLimit || $0.readFailed || $0.finished
                    }
                }
                responses = if let usageResponses { usageResponses } else { await inbox.snapshot() }

                if let account = responses.account,
                   let rateLimits = responses.rateLimits,
                   !responses.exceededCaptureLimit,
                   !responses.readFailed,
                   !Task.isCancelled {
                    outcome = .responses(account: account, rateLimits: rateLimits)
                }
            }
        } catch {
            outcome = .failed
        }

        try? stdin.fileHandleForWriting.close()
        if process.isRunning {
            ClaudeProviderUsageFetcher.terminateProcess(process, waitForKill: true)
        }
        responseReader.cancel()
        _ = await responseReader.value
        try? stdout.fileHandleForReading.close()

        return Task.isCancelled ? .failed : outcome
    }

    /// Reads JSONL incrementally and retains only the two bounded response envelopes.
    /// The account envelope is reduced to an authenticated/null marker before storage,
    /// so email and other account identifiers never leave the transient input line.
    private static func collectResponses(
        from handle: FileHandle,
        into inbox: AppServerResponseInbox
    ) async {
        let maximumCapturedBytes = 1_048_576
        var line = Data()
        var receivedBytes = 0

        chunks: for await chunk in ProviderUsagePipeReader.chunks(from: handle) {
            for byte in chunk {
                receivedBytes += 1
                if receivedBytes > maximumCapturedBytes {
                    await inbox.markExceededCaptureLimit()
                    break chunks
                }

                if byte == 0x0A {
                    await inbox.consume(line)
                    line.removeAll(keepingCapacity: true)
                } else {
                    line.append(byte)
                }
            }
        }
        if !line.isEmpty, receivedBytes <= maximumCapturedBytes {
            await inbox.consume(line)
        }
        await inbox.finish(readFailed: Task.isCancelled)
    }

    private static func sanitizedAccountEnvelope(_ envelope: [String: Any]) -> Data? {
        let sanitized: [String: Any]
        if envelope["error"] != nil {
            sanitized = ["id": 1, "error": [String: Any]()]
        } else if let result = envelope["result"] as? [String: Any],
                  result.keys.contains("account") {
            let accountMarker: Any
            if result["account"] is NSNull {
                accountMarker = NSNull()
            } else if result["account"] is [String: Any] {
                accountMarker = [String: Any]()
            } else {
                accountMarker = "invalid"
            }
            sanitized = ["id": 1, "result": ["account": accountMarker]]
        } else {
            sanitized = ["id": 1]
        }
        return try? JSONSerialization.data(withJSONObject: sanitized)
    }

    private static func initializeRequestPayload() throws -> Data {
        var payload = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 0,
            "method": "initialize",
            "params": [
                "clientInfo": [
                    "name": "programa",
                    "title": "Programa",
                    "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
                ],
                "capabilities": [String: Any](),
            ],
        ])
        payload.append(0x0A)
        return payload
    }

    private static func usageRequestPayload() throws -> Data {
        let messages: [[String: Any]] = [
            [
                "jsonrpc": "2.0",
                "method": "initialized",
                "params": [String: Any](),
            ],
            [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "account/read",
                "params": ["refreshToken": false],
            ],
            [
                "jsonrpc": "2.0",
                "id": 2,
                "method": "account/rateLimits/read",
                "params": [String: Any](),
            ],
        ]

        var payload = Data()
        for message in messages {
            payload.append(try JSONSerialization.data(withJSONObject: message))
            payload.append(0x0A)
        }
        return payload
    }

    private static func rpcID(_ raw: Any?) -> Int? {
        if let number = raw as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.intValue
        }
        if let string = raw as? String {
            return Int(string)
        }
        return nil
    }
}
