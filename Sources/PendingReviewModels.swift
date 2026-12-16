import CryptoKit
import Foundation

/// Git HEAD identity for a pending review item.
nonisolated enum PendingReviewHeadRevision: Hashable, Sendable {
    case commit(String)
    case unborn

    var shortLabel: String {
        switch self {
        case .commit(let sha):
            return String(sha.prefix(7))
        case .unborn:
            return String(localized: "pendingReview.revision.unborn", defaultValue: "unborn")
        }
    }

    var commitSHA: String? {
        if case .commit(let sha) = self { return sha }
        return nil
    }
}

/// Privacy/authorization boundary for deduplicating identical pending diffs.
/// Private workspaces never collapse with any other workspace.
nonisolated enum PendingReviewAuthorizationScope: Hashable, Sendable {
    case standard
    case privateWorkspace(UUID)
}

/// Canonical project identity + authorization boundary for a pending diff.
nonisolated struct PendingReviewProjectScope: Hashable, Sendable {
    /// Canonical repository identifier (shared `--git-common-dir` when available, otherwise canonical repo root).
    let repositoryIdentity: String
    let authorizationScope: PendingReviewAuthorizationScope

    static func make(
        repositoryRoot: String,
        gitCommonDir: String?,
        isPrivateWorkspace: Bool,
        workspaceId: UUID
    ) -> PendingReviewProjectScope {
        let rawIdentity = (gitCommonDir?.isEmpty == false ? gitCommonDir! : repositoryRoot)
        let canonical = URL(fileURLWithPath: rawIdentity)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        return PendingReviewProjectScope(
            repositoryIdentity: canonical,
            authorizationScope: isPrivateWorkspace ? .privateWorkspace(workspaceId) : .standard
        )
    }
}

/// Content identity for uncommitted or branch diffs.
/// Only `.verified` digests participate in collapsing identical mirrors; `.unverified`
/// stays unique per source so large/unhashed diffs never falsely collapse.
nonisolated enum PendingReviewContentDigest: Hashable, Sendable {
    case verified(String)
    case unverified(sourceId: UUID)

    static func from(fingerprint: ReviewChangeFingerprint, sourceId: UUID) -> PendingReviewContentDigest {
        guard let hashes = fingerprint.contentHashes else {
            return .unverified(sourceId: sourceId)
        }
        var hasher = SHA256()
        for path in fingerprint.paths.sorted() {
            hasher.update(data: Data(path.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: Data((hashes[path] ?? "").utf8))
            hasher.update(data: Data([0x0A]))
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return .verified(hex)
    }
}

/// The revision and content identity of a pending review.
nonisolated struct PendingReviewRevision: Hashable, Sendable {
    let head: PendingReviewHeadRevision
    let mode: ReviewDiffMode
    let baseBranch: String
    let fileCount: Int
    let contentDigest: PendingReviewContentDigest
}

/// One concrete workspace/surface source that can be reopened to inspect the exact diff.
nonisolated struct PendingReviewSource: Equatable, Hashable, Sendable, Identifiable {
    let workspaceId: UUID
    let surfaceId: UUID
    let workspaceTitle: String
    let surfaceTitle: String?
    let directory: String
    let repositoryRoot: String
    let mode: ReviewDiffMode
    let baseBranch: String
    let existingReviewPanelId: UUID?

    var id: String {
        "\(workspaceId.uuidString):\(surfaceId.uuidString):\(mode.rawValue):\(baseBranch)"
    }

    var displayLabel: String {
        let trimmedSurface = surfaceTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedSurface.isEmpty && trimmedSurface != workspaceTitle {
            return "\(workspaceTitle) · \(trimmedSurface)"
        }
        return workspaceTitle
    }
}

/// Explicit CI and review-thread evidence attached to a pending review.
/// Missing, unqueried, unavailable, or HEAD-mismatched evidence is always modeled
/// as `.unknown(...)` rather than passing or zero.
nonisolated struct PendingReviewEvidence: Equatable, Sendable {
    enum UnknownReason: Equatable, Sendable {
        case noPullRequest
        case notLoaded
        case unavailable
        case stalePullRequestHead(expected: String, actual: String)
    }

    enum CIStatus: Equatable, Sendable {
        case passing(count: Int)
        case failing(names: [String], pendingCount: Int, passingCount: Int)
        case pending(count: Int, passingCount: Int)
        case noneConfigured
        case unknown(UnknownReason)

        var priorityRank: Int {
            switch self {
            case .failing: return 4
            case .pending: return 3
            case .passing: return 2
            case .noneConfigured: return 1
            case .unknown: return 0
            }
        }
    }

    enum ThreadStatus: Equatable, Sendable {
        case known(unresolved: Int)
        case atLeast(unresolved: Int)
        case unknown(UnknownReason)

        var priorityRank: Int {
            switch self {
            case .atLeast(let count): return 2 + min(count, 1000)
            case .known(let count): return 1 + min(count, 1000)
            case .unknown: return 0
            }
        }
    }

    let pullRequestNumber: Int?
    let pullRequestURL: URL?
    let pullRequestLabel: String?
    let ci: CIStatus
    let threads: ThreadStatus
    let mergeable: ReviewMergeReadiness.Mergeable?
    let reviewDecision: ReviewMergeReadiness.ReviewDecision?

    static func resolve(
        pullRequest: SidebarPullRequestState?,
        readinessState: ReviewMergeReadinessState?,
        localHead: PendingReviewHeadRevision
    ) -> PendingReviewEvidence {
        guard let pullRequest else {
            return PendingReviewEvidence(
                pullRequestNumber: nil,
                pullRequestURL: nil,
                pullRequestLabel: nil,
                ci: .unknown(.noPullRequest),
                threads: .unknown(.noPullRequest),
                mergeable: nil,
                reviewDecision: nil
            )
        }

        if let prHead = pullRequest.headSHA,
           let localSHA = localHead.commitSHA,
           prHead.caseInsensitiveCompare(localSHA) != .orderedSame {
            let reason = UnknownReason.stalePullRequestHead(expected: localSHA, actual: prHead)
            return PendingReviewEvidence(
                pullRequestNumber: pullRequest.number,
                pullRequestURL: pullRequest.url,
                pullRequestLabel: pullRequest.label,
                ci: .unknown(reason),
                threads: .unknown(reason),
                mergeable: nil,
                reviewDecision: nil
            )
        }

        if let readinessState, readinessState.url == pullRequest.url {
            switch readinessState.result {
            case .loaded(let readiness):
                if let localSHA = localHead.commitSHA {
                    guard let fetchedHead = readiness.headRefOid else {
                        return PendingReviewEvidence(
                            pullRequestNumber: pullRequest.number,
                            pullRequestURL: pullRequest.url,
                            pullRequestLabel: pullRequest.label,
                            ci: .unknown(.unavailable),
                            threads: .unknown(.unavailable),
                            mergeable: nil,
                            reviewDecision: nil
                        )
                    }
                    if fetchedHead.caseInsensitiveCompare(localSHA) != .orderedSame {
                        let reason = UnknownReason.stalePullRequestHead(expected: localSHA, actual: fetchedHead)
                        return PendingReviewEvidence(
                            pullRequestNumber: pullRequest.number,
                            pullRequestURL: pullRequest.url,
                            pullRequestLabel: pullRequest.label,
                            ci: .unknown(reason),
                            threads: .unknown(reason),
                            mergeable: nil,
                            reviewDecision: nil
                        )
                    }
                }
                let ci: CIStatus
                if !readiness.hasCheckRollup {
                    ci = .unknown(.unavailable)
                } else if !readiness.failingCheckNames.isEmpty {
                    ci = .failing(
                        names: readiness.failingCheckNames,
                        pendingCount: readiness.pendingCheckCount,
                        passingCount: readiness.passingCheckCount
                    )
                } else if readiness.pendingCheckCount > 0 {
                    ci = .pending(count: readiness.pendingCheckCount, passingCount: readiness.passingCheckCount)
                } else if readiness.passingCheckCount > 0 {
                    ci = .passing(count: readiness.passingCheckCount)
                } else {
                    ci = .noneConfigured
                }

                let threads: ThreadStatus
                if let unresolved = readiness.unresolvedThreadCount {
                    threads = readiness.hasMoreReviewThreads
                        ? .atLeast(unresolved: unresolved)
                        : .known(unresolved: unresolved)
                } else {
                    threads = .unknown(.unavailable)
                }

                return PendingReviewEvidence(
                    pullRequestNumber: pullRequest.number,
                    pullRequestURL: pullRequest.url,
                    pullRequestLabel: pullRequest.label,
                    ci: ci,
                    threads: threads,
                    mergeable: readiness.mergeable,
                    reviewDecision: readiness.reviewDecision
                )
            case .unavailable:
                return PendingReviewEvidence(
                    pullRequestNumber: pullRequest.number,
                    pullRequestURL: pullRequest.url,
                    pullRequestLabel: pullRequest.label,
                    ci: fallbackCI(from: pullRequest.checks, unknownReason: .unavailable),
                    threads: .unknown(.unavailable),
                    mergeable: nil,
                    reviewDecision: nil
                )
            case nil:
                return PendingReviewEvidence(
                    pullRequestNumber: pullRequest.number,
                    pullRequestURL: pullRequest.url,
                    pullRequestLabel: pullRequest.label,
                    ci: fallbackCI(from: pullRequest.checks, unknownReason: .notLoaded),
                    threads: .unknown(.notLoaded),
                    mergeable: nil,
                    reviewDecision: nil
                )
            }
        }

        return PendingReviewEvidence(
            pullRequestNumber: pullRequest.number,
            pullRequestURL: pullRequest.url,
            pullRequestLabel: pullRequest.label,
            ci: fallbackCI(from: pullRequest.checks, unknownReason: .notLoaded),
            threads: .unknown(.notLoaded),
            mergeable: nil,
            reviewDecision: nil
        )
    }

    private static func fallbackCI(
        from checks: SidebarPullRequestChecksStatus?,
        unknownReason: UnknownReason
    ) -> CIStatus {
        switch checks {
        case .pass:
            return .passing(count: 1)
        case .fail:
            return .failing(names: [], pendingCount: 0, passingCount: 0)
        case .pending:
            return .pending(count: 1, passingCount: 0)
        case nil:
            return .unknown(unknownReason)
        }
    }

    /// Combines evidence from collapsed identical mirrors ONLY when they refer to the same PR
    /// identity (or when one side has no PR). Distinct PRs are never mixed so PR B's CI/threads
    /// are never attributed to PR A.
    static func merged(_ lhs: PendingReviewEvidence, _ rhs: PendingReviewEvidence) -> PendingReviewEvidence {
        if let lhsURL = lhs.pullRequestURL, let rhsURL = rhs.pullRequestURL, lhsURL != rhsURL {
            return PendingReviewEvidence(
                pullRequestNumber: nil,
                pullRequestURL: nil,
                pullRequestLabel: nil,
                ci: .unknown(.unavailable),
                threads: .unknown(.unavailable),
                mergeable: nil,
                reviewDecision: nil
            )
        }
        if lhs.pullRequestURL == nil, rhs.pullRequestURL != nil {
            return rhs
        }
        if lhs.pullRequestURL != nil, rhs.pullRequestURL == nil {
            return lhs
        }
        let preferredCI = rhs.ci.priorityRank > lhs.ci.priorityRank ? rhs.ci : lhs.ci
        let preferredThreads = rhs.threads.priorityRank > lhs.threads.priorityRank ? rhs.threads : lhs.threads
        return PendingReviewEvidence(
            pullRequestNumber: lhs.pullRequestNumber ?? rhs.pullRequestNumber,
            pullRequestURL: lhs.pullRequestURL ?? rhs.pullRequestURL,
            pullRequestLabel: lhs.pullRequestLabel ?? rhs.pullRequestLabel,
            ci: preferredCI,
            threads: preferredThreads,
            mergeable: lhs.mergeable ?? rhs.mergeable,
            reviewDecision: lhs.reviewDecision ?? rhs.reviewDecision
        )
    }
}

/// One uncollapsed pending review observed from a workspace surface.
nonisolated struct PendingReviewCandidate: Equatable, Sendable {
    let source: PendingReviewSource
    let projectScope: PendingReviewProjectScope
    let revision: PendingReviewRevision
    let evidence: PendingReviewEvidence
    let updatedAt: Date
}

/// Key controlling when identical mirrors collapse into a single pending review item.
nonisolated struct PendingReviewCollapseKey: Hashable, Sendable {
    let projectScope: PendingReviewProjectScope
    let head: PendingReviewHeadRevision
    let mode: ReviewDiffMode
    let baseBranch: String
    let contentDigest: PendingReviewContentDigest

    var stableIdentifier: String {
        let scopePart: String
        switch projectScope.authorizationScope {
        case .standard:
            scopePart = "std"
        case .privateWorkspace(let id):
            scopePart = "priv:\(id.uuidString)"
        }
        let headPart: String
        switch head {
        case .commit(let sha):
            headPart = sha
        case .unborn:
            headPart = "unborn"
        }
        let digestPart: String
        switch contentDigest {
        case .verified(let hex):
            digestPart = "v:\(hex)"
        case .unverified(let sourceId):
            digestPart = "u:\(sourceId.uuidString)"
        }
        var hasher = SHA256()
        let raw = "\(scopePart)|\(projectScope.repositoryIdentity)|\(headPart)|\(mode.rawValue)|\(baseBranch)|\(digestPart)"
        hasher.update(data: Data(raw.utf8))
        return hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// Projected pending review shown in the local attention list and sidebar.
/// Preserves every source choice when identical mirrors collapse.
nonisolated struct PendingReviewItem: Equatable, Sendable, Identifiable {
    let id: String
    let projectScope: PendingReviewProjectScope
    let revision: PendingReviewRevision
    let sources: [PendingReviewSource]
    let evidence: PendingReviewEvidence
    let evidenceBySourceId: [String: PendingReviewEvidence]
    let updatedAt: Date

    init(
        id: String,
        projectScope: PendingReviewProjectScope,
        revision: PendingReviewRevision,
        sources: [PendingReviewSource],
        evidence: PendingReviewEvidence,
        evidenceBySourceId: [String: PendingReviewEvidence] = [:],
        updatedAt: Date
    ) {
        self.id = id
        self.projectScope = projectScope
        self.revision = revision
        self.sources = sources
        self.evidence = evidence
        self.evidenceBySourceId = evidenceBySourceId
        self.updatedAt = updatedAt
    }

    func evidence(for source: PendingReviewSource) -> PendingReviewEvidence {
        evidenceBySourceId[source.id] ?? evidence
    }

    var primarySource: PendingReviewSource {
        sources[0]
    }

    var isCollapsedMirror: Bool {
        sources.count > 1
    }
}

/// Pure projection from per-surface candidates to deduplicated pending review items.
nonisolated enum PendingReviewProjector {
    static func project(candidates: [PendingReviewCandidate]) -> [PendingReviewItem] {
        var grouped: [PendingReviewCollapseKey: [PendingReviewCandidate]] = [:]
        for candidate in candidates {
            let key = PendingReviewCollapseKey(
                projectScope: candidate.projectScope,
                head: candidate.revision.head,
                mode: candidate.revision.mode,
                baseBranch: candidate.revision.baseBranch,
                contentDigest: candidate.revision.contentDigest
            )
            grouped[key, default: []].append(candidate)
        }

        return grouped.map { key, group in
            let sortedSources = group
                .map(\.source)
                .sorted { lhs, rhs in
                    if lhs.workspaceTitle != rhs.workspaceTitle {
                        return lhs.workspaceTitle.localizedStandardCompare(rhs.workspaceTitle) == .orderedAscending
                    }
                    if lhs.workspaceId != rhs.workspaceId {
                        return lhs.workspaceId.uuidString < rhs.workspaceId.uuidString
                    }
                    let lhsSurface = lhs.surfaceTitle ?? ""
                    let rhsSurface = rhs.surfaceTitle ?? ""
                    if lhsSurface != rhsSurface {
                        return lhsSurface.localizedStandardCompare(rhsSurface) == .orderedAscending
                    }
                    return lhs.surfaceId.uuidString < rhs.surfaceId.uuidString
                }
            var uniqueSources: [PendingReviewSource] = []
            var seenSourceIds = Set<String>()
            for source in sortedSources where seenSourceIds.insert(source.id).inserted {
                uniqueSources.append(source)
            }

            let evidenceBySourceId = Dictionary(
                group.map { ($0.source.id, $0.evidence) },
                uniquingKeysWith: { first, _ in first }
            )
            let distinctPRURLs = Set(group.compactMap(\.evidence.pullRequestURL))
            let mergedEvidence: PendingReviewEvidence
            if distinctPRURLs.count > 1 {
                mergedEvidence = PendingReviewEvidence(
                    pullRequestNumber: nil,
                    pullRequestURL: nil,
                    pullRequestLabel: nil,
                    ci: .unknown(.unavailable),
                    threads: .unknown(.unavailable),
                    mergeable: nil,
                    reviewDecision: nil
                )
            } else {
                mergedEvidence = group.dropFirst().reduce(group[0].evidence) { partial, next in
                    PendingReviewEvidence.merged(partial, next.evidence)
                }
            }
            let latestUpdate = group.map(\.updatedAt).max() ?? group[0].updatedAt
            return PendingReviewItem(
                id: key.stableIdentifier,
                projectScope: key.projectScope,
                revision: group[0].revision,
                sources: uniqueSources,
                evidence: mergedEvidence,
                evidenceBySourceId: evidenceBySourceId,
                updatedAt: latestUpdate
            )
        }
        .sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            if lhs.primarySource.workspaceTitle != rhs.primarySource.workspaceTitle {
                return lhs.primarySource.workspaceTitle.localizedStandardCompare(rhs.primarySource.workspaceTitle) == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }
}

/// Snapshot captured at agent turn end for one surface.
nonisolated struct ReviewNudgeSnapshot: Equatable, Sendable {
    let panelId: UUID
    let fileCount: Int
    let directory: String
    let repositoryRoot: String
    let gitCommonDir: String?
    let headRevision: PendingReviewHeadRevision
    let contentDigest: PendingReviewContentDigest
    let updatedAt: Date
}

/// Outcome of rechecking a chosen pending review source before opening.
nonisolated enum PendingReviewReopenOutcome: Equatable, Sendable {
    case opened(workspaceId: UUID, surfaceId: UUID, reviewPanelId: UUID)
    case focusedExisting(workspaceId: UUID, surfaceId: UUID, reviewPanelId: UUID)
    case retiredSourceClosed
    case retiredNoChanges
    case retiredDirectoryChanged(expected: String, actual: String)
    case retiredRevisionChanged(expected: PendingReviewHeadRevision, actual: PendingReviewHeadRevision)
    case retiredContentChanged
    case disabledBySetting
    case failed(String)

    var didOpenOrFocus: Bool {
        switch self {
        case .opened, .focusedExisting:
            return true
        case .retiredSourceClosed, .retiredNoChanges, .retiredDirectoryChanged, .retiredRevisionChanged, .retiredContentChanged, .disabledBySetting, .failed:
            return false
        }
    }
}

/// Localized status notice shown in the attention list when a pre-open recheck retires a stale item.
nonisolated struct PendingReviewNotice: Equatable, Sendable, Identifiable {
    let id: UUID
    let message: String

    init(id: UUID = UUID(), message: String) {
        self.id = id
        self.message = message
    }
}

/// Deterministic localized labels and VoiceOver descriptions for pending reviews.
nonisolated enum PendingReviewAccessibilityFormatter {
    static func fileCountLabel(_ count: Int) -> String {
        count == 1
            ? String(localized: "sidebar.reviewNudge.oneFileChanged", defaultValue: "1 file changed")
            : String(localized: "sidebar.reviewNudge.filesChanged", defaultValue: "\(count) files changed")
    }

    static func ciSummary(_ status: PendingReviewEvidence.CIStatus) -> String {
        switch status {
        case .passing(let count):
            return count == 1
                ? String(localized: "pendingReview.ci.onePassing", defaultValue: "CI passing (1 check)")
                : String(localized: "pendingReview.ci.passing", defaultValue: "CI passing (\(count) checks)")
        case .failing(let names, let pendingCount, _):
            let base: String
            if names.isEmpty {
                base = String(localized: "pendingReview.ci.failingGeneric", defaultValue: "CI failing")
            } else if names.count == 1 {
                base = String(localized: "pendingReview.ci.oneFailing", defaultValue: "CI failing: \(names[0])")
            } else {
                let joined = names.prefix(2).joined(separator: ", ")
                base = String(localized: "pendingReview.ci.failing", defaultValue: "CI failing (\(names.count)): \(joined)")
            }
            if pendingCount > 0 {
                let pendingText = String(localized: "pendingReview.ci.pendingSuffix", defaultValue: "\(pendingCount) pending")
                return "\(base) · \(pendingText)"
            }
            return base
        case .pending(let count, _):
            return count == 1
                ? String(localized: "pendingReview.ci.onePending", defaultValue: "CI pending (1 check)")
                : String(localized: "pendingReview.ci.pending", defaultValue: "CI pending (\(count) checks)")
        case .noneConfigured:
            return String(localized: "pendingReview.ci.none", defaultValue: "No CI checks")
        case .unknown(let reason):
            switch reason {
            case .noPullRequest:
                return String(localized: "pendingReview.ci.unknownNoPR", defaultValue: "CI unknown (no PR)")
            case .notLoaded:
                return String(localized: "pendingReview.ci.unknownLoading", defaultValue: "CI status unknown")
            case .unavailable:
                return String(localized: "pendingReview.ci.unknownUnavailable", defaultValue: "CI status unavailable")
            case .stalePullRequestHead:
                return String(localized: "pendingReview.ci.unknownStaleHead", defaultValue: "CI unknown (PR HEAD differs)")
            }
        }
    }

    static func threadsSummary(_ status: PendingReviewEvidence.ThreadStatus) -> String {
        switch status {
        case .known(let count):
            if count == 0 {
                return String(localized: "pendingReview.threads.resolved", defaultValue: "0 unresolved threads")
            }
            return count == 1
                ? String(localized: "pendingReview.threads.oneUnresolved", defaultValue: "1 unresolved thread")
                : String(localized: "pendingReview.threads.unresolved", defaultValue: "\(count) unresolved threads")
        case .atLeast(let count):
            return String(localized: "pendingReview.threads.atLeast", defaultValue: "\(count)+ unresolved threads")
        case .unknown(let reason):
            switch reason {
            case .noPullRequest:
                return String(localized: "pendingReview.threads.unknownNoPR", defaultValue: "Threads unknown (no PR)")
            case .notLoaded:
                return String(localized: "pendingReview.threads.unknownLoading", defaultValue: "Review threads unknown")
            case .unavailable:
                return String(localized: "pendingReview.threads.unknownUnavailable", defaultValue: "Review threads unavailable")
            case .stalePullRequestHead:
                return String(localized: "pendingReview.threads.unknownStaleHead", defaultValue: "Threads unknown (PR HEAD differs)")
            }
        }
    }

    static func mirrorCountLabel(_ count: Int) -> String {
        String(localized: "pendingReview.sources.mirrorCount", defaultValue: "\(count) identical sources")
    }

    static func rowLabel(for item: PendingReviewItem, source: PendingReviewSource? = nil) -> String {
        let target = source ?? item.primarySource
        let targetEvidence = source.map { item.evidence(for: $0) } ?? item.evidence
        var parts = [
            target.displayLabel,
            fileCountLabel(item.revision.fileCount),
            String(localized: "pendingReview.revision.label", defaultValue: "HEAD \(item.revision.head.shortLabel)"),
            ciSummary(targetEvidence.ci),
            threadsSummary(targetEvidence.threads),
        ]
        if item.isCollapsedMirror, source == nil {
            parts.append(mirrorCountLabel(item.sources.count))
        }
        return parts.joined(separator: ", ")
    }

    static func reopenHint() -> String {
        String(
            localized: "pendingReview.reopen.hint",
            defaultValue: "Rechecks the source and opens the diff for review without sending, approving, or merging."
        )
    }
}
