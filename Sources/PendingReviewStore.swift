import AppKit
import Combine
import Foundation

nonisolated struct PendingReviewRecheckResult: Equatable, Sendable {
    let probe: ReviewPendingProbeResult?
    let snapshot: ReviewDiffSnapshot
    let driftedDuringSnapshot: Bool

    init(
        probe: ReviewPendingProbeResult?,
        snapshot: ReviewDiffSnapshot,
        driftedDuringSnapshot: Bool = false
    ) {
        self.probe = probe
        self.snapshot = snapshot
        self.driftedDuringSnapshot = driftedDuringSnapshot
    }
}

nonisolated enum PendingReviewActivationResult: Equatable, Sendable {
    case opened(UUID)
    case focusedExisting(UUID)
    case sourceClosed
    case directoryChanged(actual: String)
    case failed(String)
}

/// Projects every pending code review across open workspaces without mutating
/// `TerminalNotificationStore`, enriches them with explicit CI/thread evidence,
/// and rechecks the exact chosen source before reopening its diff.
@MainActor
final class PendingReviewStore: ObservableObject {
    static let loadedReadinessTTL: TimeInterval = 60
    static let unavailableReadinessTTL: TimeInterval = 15

    private struct ReadinessCacheKey: Hashable {
        let url: URL
        let head: PendingReviewHeadRevision
    }

    private struct CachedReadiness {
        let state: ReviewMergeReadinessState
        let fetchedAt: Date
    }

    struct Environment {
        var allowsUserOpen: @MainActor () -> Bool
        var collectCandidates: @MainActor (_ readinessLookup: (URL, PendingReviewHeadRevision) -> ReviewMergeReadinessState?) -> [PendingReviewCandidate]
        /// Returns the live pane's current working directory if the exact source still exists, or nil if closed.
        var resolveSourceDirectory: @MainActor (PendingReviewSource) -> String?
        var recheckSource: @Sendable (PendingReviewSource) -> PendingReviewRecheckResult
        var retireSource: @MainActor (PendingReviewSource, ReviewNudgeSnapshot?) -> Void
        var activateAndOpen: @MainActor (PendingReviewSource, ReviewDiffSnapshot) -> PendingReviewActivationResult
        var fetchReadiness: @Sendable (URL, String) -> ReviewMergeReadinessResult
        var offMain: (@escaping @Sendable () -> Void) -> Void
        var onMain: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void
        var now: @MainActor () -> Date = Date.init
    }

    static let shared = PendingReviewStore(environment: .live())

    @Published private(set) var items: [PendingReviewItem] = []
    @Published private(set) var lastNotice: PendingReviewNotice?
    @Published private(set) var reopeningSourceIds: Set<String> = []

    private let environment: Environment
    private var readinessCache: [ReadinessCacheKey: CachedReadiness] = [:]
    private var inFlightReadinessKeys: Set<ReadinessCacheKey> = []

    init(environment: Environment) {
        self.environment = environment
    }

    func dismissNotice() {
        lastNotice = nil
    }

    /// Recomputes the deduplicated pending review projection from live workspaces.
    /// When `fetchMissingReadiness` is true (e.g. attention list opened), schedules
    /// off-main readiness probes for pull requests without fresh head-matched evidence.
    func refreshProjection(fetchMissingReadiness: Bool = false) {
        guard environment.allowsUserOpen() else {
            if !items.isEmpty { items = [] }
            return
        }
        let now = environment.now()
        let candidates = environment.collectCandidates { [weak self] url, head in
            self?.freshCachedReadiness(url: url, head: head, now: now)
        }
        let projected = PendingReviewProjector.project(candidates: candidates)
        if items != projected {
            items = projected
        }
        if fetchMissingReadiness {
            scheduleMissingReadinessFetches(for: projected, now: now)
        }
    }

    func panelClosed(workspaceId: UUID, panelId: UUID) {
        _ = (workspaceId, panelId)
        refreshProjection(fetchMissingReadiness: false)
    }

    func workspaceClosed(_ workspaceId: UUID) {
        _ = workspaceId
        refreshProjection(fetchMissingReadiness: false)
    }

    func applyCachedReadiness(_ state: ReviewMergeReadinessState, for head: PendingReviewHeadRevision) {
        let key = ReadinessCacheKey(url: state.url, head: head)
        readinessCache[key] = CachedReadiness(state: state, fetchedAt: environment.now())
        refreshProjection(fetchMissingReadiness: false)
    }

    /// Rechecks the exact chosen source off-main and opens or focuses its review diff.
    /// Revalidates live directory, repository root, HEAD revision, and content digest before opening.
    /// Retires stale, empty, drifted, or closed sources; preserves items on transient probe failures.
    /// Never sends comments/text, approves, or merges.
    func reopen(
        item: PendingReviewItem,
        source: PendingReviewSource,
        onComplete: (@MainActor (PendingReviewReopenOutcome) -> Void)? = nil
    ) {
        guard environment.allowsUserOpen() else {
            lastNotice = PendingReviewNotice(
                message: String(
                    localized: "pendingReview.notice.disabled",
                    defaultValue: "Review panels are disabled in settings."
                )
            )
            onComplete?(.disabledBySetting)
            return
        }

        guard let liveDirectory = environment.resolveSourceDirectory(source) else {
            environment.retireSource(source, nil)
            refreshProjection(fetchMissingReadiness: false)
            lastNotice = PendingReviewNotice(
                message: String(
                    localized: "pendingReview.notice.sourceClosed",
                    defaultValue: "The review source was closed and removed from pending reviews."
                )
            )
            onComplete?(.retiredSourceClosed)
            return
        }

        if Self.canonicalPath(liveDirectory) != Self.canonicalPath(source.directory) {
            environment.retireSource(source, nil)
            refreshProjection(fetchMissingReadiness: false)
            lastNotice = PendingReviewNotice(
                message: String(
                    localized: "pendingReview.notice.directoryChanged",
                    defaultValue: "The source directory changed before opening; pending reviews were refreshed."
                )
            )
            onComplete?(.retiredDirectoryChanged(expected: source.directory, actual: liveDirectory))
            return
        }

        guard reopeningSourceIds.insert(source.id).inserted else { return }
        let recheck = environment.recheckSource
        let onMain = environment.onMain
        let expectedRevision = item.revision

        environment.offMain {
            let result = recheck(source)
            onMain {
                self.reopeningSourceIds.remove(source.id)
                let outcome = self.finishReopen(
                    source: source,
                    expectedRevision: expectedRevision,
                    recheck: result
                )
                onComplete?(outcome)
            }
        }
    }

    private func finishReopen(
        source: PendingReviewSource,
        expectedRevision: PendingReviewRevision,
        recheck: PendingReviewRecheckResult
    ) -> PendingReviewReopenOutcome {
        // Re-verify on main after the off-main recheck: the pane or workspace may have closed or cd'd mid-navigation.
        guard let liveDirectory = environment.resolveSourceDirectory(source) else {
            environment.retireSource(source, nil)
            refreshProjection(fetchMissingReadiness: false)
            lastNotice = PendingReviewNotice(
                message: String(
                    localized: "pendingReview.notice.sourceClosedDuringNavigation",
                    defaultValue: "The review source closed during navigation and was retired."
                )
            )
            return .retiredSourceClosed
        }

        if Self.canonicalPath(liveDirectory) != Self.canonicalPath(source.directory) {
            environment.retireSource(source, nil)
            refreshProjection(fetchMissingReadiness: false)
            lastNotice = PendingReviewNotice(
                message: String(
                    localized: "pendingReview.notice.directoryChanged",
                    defaultValue: "The source directory changed before opening; pending reviews were refreshed."
                )
            )
            return .retiredDirectoryChanged(expected: source.directory, actual: liveDirectory)
        }

        // Inspect snapshot errors BEFORE retiring on a missing probe so a transient git timeout
        // never wipes a valid pending review as "no changes".
        if let error = recheck.snapshot.error {
            let message = Self.errorMessage(for: error)
            if case .notGitRepository = error {
                environment.retireSource(source, nil)
                refreshProjection(fetchMissingReadiness: false)
                lastNotice = PendingReviewNotice(message: message)
                return .retiredNoChanges
            }
            lastNotice = PendingReviewNotice(message: message)
            return .failed(message)
        }

        guard let probe = recheck.probe else {
            let message = Self.errorMessage(for: .commandFailed("probe unavailable"))
            lastNotice = PendingReviewNotice(message: message)
            return .failed(message)
        }

        if Self.canonicalPath(probe.repositoryRoot) != Self.canonicalPath(source.repositoryRoot) {
            let replacement = Self.replacementSnapshot(for: source, probe: probe, now: environment.now())
            environment.retireSource(source, replacement)
            refreshProjection(fetchMissingReadiness: false)
            lastNotice = PendingReviewNotice(
                message: String(
                    localized: "pendingReview.notice.directoryChanged",
                    defaultValue: "The source directory changed before opening; pending reviews were refreshed."
                )
            )
            return .retiredDirectoryChanged(expected: source.repositoryRoot, actual: probe.repositoryRoot)
        }

        if probe.headRevision != expectedRevision.head {
            let replacement = Self.replacementSnapshot(for: source, probe: probe, now: environment.now())
            environment.retireSource(source, replacement)
            refreshProjection(fetchMissingReadiness: false)
            let expectedLabel = expectedRevision.head.shortLabel
            let actualLabel = probe.headRevision.shortLabel
            lastNotice = PendingReviewNotice(
                message: String(
                    localized: "pendingReview.notice.headChanged",
                    defaultValue: "HEAD changed (\(expectedLabel) → \(actualLabel)); pending reviews were refreshed."
                )
            )
            return .retiredRevisionChanged(expected: expectedRevision.head, actual: probe.headRevision)
        }

        let hasPendingChanges: Bool
        switch source.mode {
        case .uncommitted:
            hasPendingChanges = !probe.fingerprint.paths.isEmpty || !recheck.snapshot.files.isEmpty
        case .branch:
            hasPendingChanges = !recheck.snapshot.files.isEmpty
        }

        guard hasPendingChanges else {
            environment.retireSource(source, nil)
            refreshProjection(fetchMissingReadiness: false)
            lastNotice = PendingReviewNotice(
                message: String(
                    localized: "pendingReview.notice.noChanges",
                    defaultValue: "This diff has no remaining changes and was retired."
                )
            )
            return .retiredNoChanges
        }

        let actualDigest = PendingReviewContentDigest.from(
            fingerprint: probe.fingerprint,
            sourceId: source.surfaceId
        )
        let digestDrifted: Bool
        if case .verified = expectedRevision.contentDigest {
            digestDrifted = actualDigest != expectedRevision.contentDigest
        } else {
            digestDrifted = false
        }
        if recheck.driftedDuringSnapshot || digestDrifted {
            let replacement = Self.replacementSnapshot(for: source, probe: probe, now: environment.now())
            environment.retireSource(source, replacement)
            refreshProjection(fetchMissingReadiness: false)
            lastNotice = PendingReviewNotice(
                message: String(
                    localized: "pendingReview.notice.contentChanged",
                    defaultValue: "The diff changed before opening; pending reviews were refreshed."
                )
            )
            return .retiredContentChanged
        }

        switch environment.activateAndOpen(source, recheck.snapshot) {
        case .opened(let reviewPanelId):
            lastNotice = nil
            refreshProjection(fetchMissingReadiness: false)
            return .opened(
                workspaceId: source.workspaceId,
                surfaceId: source.surfaceId,
                reviewPanelId: reviewPanelId
            )
        case .focusedExisting(let reviewPanelId):
            lastNotice = nil
            refreshProjection(fetchMissingReadiness: false)
            return .focusedExisting(
                workspaceId: source.workspaceId,
                surfaceId: source.surfaceId,
                reviewPanelId: reviewPanelId
            )
        case .sourceClosed:
            environment.retireSource(source, nil)
            refreshProjection(fetchMissingReadiness: false)
            lastNotice = PendingReviewNotice(
                message: String(
                    localized: "pendingReview.notice.sourceClosedDuringNavigation",
                    defaultValue: "The review source closed during navigation and was retired."
                )
            )
            return .retiredSourceClosed
        case .directoryChanged(let actual):
            environment.retireSource(source, nil)
            refreshProjection(fetchMissingReadiness: false)
            lastNotice = PendingReviewNotice(
                message: String(
                    localized: "pendingReview.notice.directoryChanged",
                    defaultValue: "The source directory changed before opening; pending reviews were refreshed."
                )
            )
            return .retiredDirectoryChanged(expected: source.directory, actual: actual)
        case .failed(let message):
            lastNotice = PendingReviewNotice(message: message)
            return .failed(message)
        }
    }

    private func freshCachedReadiness(
        url: URL,
        head: PendingReviewHeadRevision,
        now: Date
    ) -> ReviewMergeReadinessState? {
        let key = ReadinessCacheKey(url: url, head: head)
        guard let cached = readinessCache[key] else { return nil }
        let ttl: TimeInterval
        switch cached.state.result {
        case .loaded:
            ttl = Self.loadedReadinessTTL
        case .unavailable, nil:
            ttl = Self.unavailableReadinessTTL
        }
        guard now.timeIntervalSince(cached.fetchedAt) < ttl else {
            return nil
        }
        return cached.state
    }

    private func scheduleMissingReadinessFetches(for items: [PendingReviewItem], now: Date) {
        for item in items {
            guard let url = item.evidence.pullRequestURL,
                  let number = item.evidence.pullRequestNumber else {
                continue
            }
            if case .unknown(.stalePullRequestHead) = item.evidence.ci { continue }
            let head = item.revision.head
            let key = ReadinessCacheKey(url: url, head: head)
            if freshCachedReadiness(url: url, head: head, now: now) != nil { continue }
            guard inFlightReadinessKeys.insert(key).inserted else { continue }
            let directory = item.primarySource.directory
            let fetch = environment.fetchReadiness
            let onMain = environment.onMain
            environment.offMain {
                let result = fetch(url, directory)
                onMain {
                    self.inFlightReadinessKeys.remove(key)
                    self.readinessCache[key] = CachedReadiness(
                        state: ReviewMergeReadinessState(
                            number: number,
                            url: url,
                            result: result
                        ),
                        fetchedAt: self.environment.now()
                    )
                    self.refreshProjection(fetchMissingReadiness: false)
                }
            }
        }
    }

    private static func replacementSnapshot(
        for source: PendingReviewSource,
        probe: ReviewPendingProbeResult,
        now: Date
    ) -> ReviewNudgeSnapshot? {
        guard !probe.fingerprint.paths.isEmpty else { return nil }
        return ReviewNudgeSnapshot(
            panelId: source.surfaceId,
            fileCount: probe.fingerprint.paths.count,
            directory: source.directory,
            repositoryRoot: probe.repositoryRoot,
            gitCommonDir: probe.gitCommonDir,
            headRevision: probe.headRevision,
            contentDigest: PendingReviewContentDigest.from(
                fingerprint: probe.fingerprint,
                sourceId: source.surfaceId
            ),
            updatedAt: now
        )
    }

    nonisolated static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func errorMessage(for error: ReviewDiffError) -> String {
        switch error {
        case .notGitRepository:
            return String(
                localized: "pendingReview.error.notGitRepo",
                defaultValue: "The source directory is no longer a Git repository."
            )
        case .unknownBaseBranch(let branch):
            return String(
                localized: "pendingReview.error.unknownBaseBranch",
                defaultValue: "Base branch '\(branch)' could not be resolved."
            )
        case .commandFailed:
            return String(
                localized: "pendingReview.error.commandFailed",
                defaultValue: "Could not recheck the Git diff for this source."
            )
        }
    }
}

extension PendingReviewStore.Environment {
    @MainActor
    static func live() -> PendingReviewStore.Environment {
        let queue = DispatchQueue(label: "com.darkroom.programa.pending-review-store", qos: .userInitiated, attributes: .concurrent)
        return PendingReviewStore.Environment(
            allowsUserOpen: { ReviewPanelSettings.current().allowsUserOpen },
            collectCandidates: { readinessLookup in
                collectLiveCandidates(readinessLookup: readinessLookup)
            },
            resolveSourceDirectory: { source in
                guard let located = AppDelegate.shared?.workspaceContainingPanel(
                    panelId: source.surfaceId,
                    preferredWorkspaceId: source.workspaceId
                ) else {
                    return nil
                }
                return located.workspace.sidebarResolvedDirectory(for: source.surfaceId)
            },
            recheckSource: { source in
                let probeBefore = ReviewDiffProber.pendingReviewProbe(directory: source.directory)
                let snapshot = ReviewDiffProber.diffSnapshot(
                    directory: source.directory,
                    mode: source.mode,
                    baseBranch: source.baseBranch
                )
                let probeAfter = ReviewDiffProber.pendingReviewProbe(directory: source.directory)
                let drifted = probeBefore != probeAfter
                return PendingReviewRecheckResult(
                    probe: probeAfter,
                    snapshot: snapshot,
                    driftedDuringSnapshot: drifted
                )
            },
            retireSource: { source, replacement in
                guard let located = AppDelegate.shared?.workspaceContainingPanel(
                    panelId: source.surfaceId,
                    preferredWorkspaceId: source.workspaceId
                ) else {
                    if let workspace = AppDelegate.shared?.workspaceFor(tabId: source.workspaceId) {
                        workspace.clearReviewNudge(panelId: source.surfaceId)
                    }
                    return
                }
                if let replacement {
                    located.workspace.replacePendingReviewNudge(panelId: source.surfaceId, snapshot: replacement)
                } else {
                    located.workspace.clearReviewNudge(panelId: source.surfaceId)
                }
            },
            activateAndOpen: { source, snapshot in
                activateLiveSource(source, snapshot: snapshot)
            },
            fetchReadiness: { url, directory in
                ReviewMergeReadinessProber.fetch(pullRequestURL: url, directory: directory)
            },
            offMain: { work in queue.async(execute: work) },
            onMain: { body in
                DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
            },
            now: Date.init
        )
    }

    @MainActor
    private static func allLiveWorkspaces() -> [Workspace] {
        guard let delegate = AppDelegate.shared else { return [] }
        var seen = Set<UUID>()
        var result: [Workspace] = []
        for context in delegate.mainWindowContexts.values {
            for workspace in context.tabManager.tabs where seen.insert(workspace.id).inserted {
                result.append(workspace)
            }
        }
        if let fallbackManager = delegate.tabManager {
            for workspace in fallbackManager.tabs where seen.insert(workspace.id).inserted {
                result.append(workspace)
            }
        }
        return result
    }

    @MainActor
    private static func collectLiveCandidates(
        readinessLookup: (URL, PendingReviewHeadRevision) -> ReviewMergeReadinessState?
    ) -> [PendingReviewCandidate] {
        var candidates: [PendingReviewCandidate] = []
        for workspace in allLiveWorkspaces() {
            let isPrivate = GlobalWorkspaceAccess.shared.isPrivate(workspaceID: workspace.id)
            for (panelId, nudge) in workspace.panelPendingReviews where workspace.panels[panelId] != nil {
                let matchingReviewPanel = workspace.panels.values.compactMap { $0 as? ReviewPanel }.first {
                    $0.sourceSurfaceId == panelId && $0.mode == .uncommitted
                }
                let pullRequest = workspace.panelPullRequests[panelId]
                    ?? (workspace.panels.count == 1 ? workspace.pullRequest : nil)
                let readinessState = matchingReviewPanel?.mergeReadiness
                    ?? pullRequest.flatMap { readinessLookup($0.url, nudge.headRevision) }
                let source = PendingReviewSource(
                    workspaceId: workspace.id,
                    surfaceId: panelId,
                    workspaceTitle: workspace.title,
                    surfaceTitle: workspace.panelTitles[panelId],
                    directory: nudge.directory,
                    repositoryRoot: nudge.repositoryRoot,
                    mode: .uncommitted,
                    baseBranch: "origin/main",
                    existingReviewPanelId: matchingReviewPanel?.id
                )
                let scope = PendingReviewProjectScope.make(
                    repositoryRoot: nudge.repositoryRoot,
                    gitCommonDir: nudge.gitCommonDir,
                    isPrivateWorkspace: isPrivate,
                    workspaceId: workspace.id
                )
                let revision = PendingReviewRevision(
                    head: nudge.headRevision,
                    mode: .uncommitted,
                    baseBranch: "origin/main",
                    fileCount: nudge.fileCount,
                    contentDigest: nudge.contentDigest
                )
                let evidence = PendingReviewEvidence.resolve(
                    pullRequest: pullRequest,
                    readinessState: readinessState,
                    localHead: nudge.headRevision
                )
                candidates.append(PendingReviewCandidate(
                    source: source,
                    projectScope: scope,
                    revision: revision,
                    evidence: evidence,
                    updatedAt: nudge.updatedAt
                ))
            }
        }
        return candidates
    }

    @MainActor
    private static func activateLiveSource(
        _ source: PendingReviewSource,
        snapshot: ReviewDiffSnapshot
    ) -> PendingReviewActivationResult {
        guard let delegate = AppDelegate.shared,
              let located = delegate.workspaceContainingPanel(
                  panelId: source.surfaceId,
                  preferredWorkspaceId: source.workspaceId
              ) else {
            return .sourceClosed
        }
        let workspace = located.workspace
        let tabManager = located.tabManager

        guard let liveDirectory = workspace.sidebarResolvedDirectory(for: source.surfaceId) else {
            return .sourceClosed
        }
        if PendingReviewStore.canonicalPath(liveDirectory) != PendingReviewStore.canonicalPath(source.directory) {
            return .directoryChanged(actual: liveDirectory)
        }

        if let context = delegate.mainWindowContexts.values.first(where: { $0.tabManager === tabManager }) {
            context.sidebarSelectionState.selection = .tabs
            let expectedIdentifier = "programa.main.\(context.windowId.uuidString)"
            if let window = context.window ?? NSApp.windows.first(where: { $0.identifier?.rawValue == expectedIdentifier }) {
                delegate.bringToFront(window)
            }
        }
        tabManager.selectWorkspace(workspace)

        if let existing = workspace.panels.values.compactMap({ $0 as? ReviewPanel }).first(where: {
            $0.sourceSurfaceId == source.surfaceId
                && $0.mode == source.mode
                && $0.baseBranch == source.baseBranch
                && PendingReviewStore.canonicalPath($0.directory) == PendingReviewStore.canonicalPath(source.directory)
        }) {
            workspace.focusPanel(existing.id)
            existing.apply(snapshot: snapshot)
            existing.refreshMergeReadiness()
            workspace.clearReviewNudge(panelId: source.surfaceId)
            return .focusedExisting(existing.id)
        }

        guard let reviewPanel = workspace.newReviewSplit(
            from: source.surfaceId,
            orientation: .horizontal,
            mode: source.mode,
            baseBranch: source.baseBranch,
            focus: true
        ) else {
            return .failed(
                String(
                    localized: "pendingReview.error.splitFailed",
                    defaultValue: "Could not open a review split for this source."
                )
            )
        }
        reviewPanel.apply(snapshot: snapshot)
        return .opened(reviewPanel.id)
    }
}
