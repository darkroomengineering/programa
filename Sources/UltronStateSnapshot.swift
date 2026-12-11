import Foundation

/// Compact per-workspace status entry written into `ultron-state.json` so sidebar pills,
/// mobile live cards, and Ultron turns can read current state without scraping transcripts.
nonisolated struct UltronWorkspaceStateSummary: Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let state: String
    let planSummary: String?
    let activeSeat: String?
    var proofVerdict: UltronProofVerdict? = nil
    var proofReceipts: [UltronProofReceipt]? = nil
}

/// Single compact JSON snapshot of what Ultron and all workspaces are doing right now.
nonisolated struct UltronStateSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let version: Int
    let updatedAt: String
    let digest: GlobalChatDigest
    let workspaces: [UltronWorkspaceStateSummary]
}

nonisolated enum UltronStateSnapshotBuilder {
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Computes a structured live digest (`{headline, needsYou, inProgress, done}`) rolled up
    /// across all open workspaces and optional recent turn traces.
    static func digest(
        from workspaces: [GlobalChatWorkspace],
        turnTraces: [UltronTurnTrace] = []
    ) -> GlobalChatDigest {
        let latestTraceByWorkspace = latestTracesByWorkspace(from: turnTraces)
        let latestTraceBySurface = latestTracesBySurface(from: turnTraces)

        var needsYouItems: [String] = []
        var inProgressItems: [String] = []
        var doneCount = 0
        var unverifiedDoneCount = 0
        var failedProofsCount = 0
        var needsYouEntries: [GlobalChatDigestEntry] = []
        var inProgressEntries: [GlobalChatDigestEntry] = []
        var doneEntries: [GlobalChatDigestEntry] = []

        for workspace in workspaces {
            let waitingSurface = workspace.surfaces.first { $0.prompt != nil || $0.activity == .blocked }
            let workingSurface = workspace.surfaces.first { $0.activity == .working }
            let latestTrace = latestTraceByWorkspace[workspace.id]

            if let waitingSurface {
                needsYouItems.append(workspace.title)
                if needsYouEntries.count < 8 {
                    let promptDetail = waitingSurface.prompt.flatMap { singleLineDetail($0.text) }
                    let fallbackDetail = singleLineDetail(waitingSurface.title)
                    needsYouEntries.append(GlobalChatDigestEntry(
                        id: "needs-you:\(workspace.id.uuidString):\(waitingSurface.id.uuidString)",
                        workspaceID: workspace.id,
                        surfaceID: waitingSurface.id,
                        title: workspace.title,
                        detail: promptDetail ?? fallbackDetail,
                        seatName: waitingSurface.seatName
                    ))
                }
            } else if let workingSurface {
                inProgressItems.append(workspace.title)
                if inProgressEntries.count < 8 {
                    inProgressEntries.append(GlobalChatDigestEntry(
                        id: "in-progress:\(workspace.id.uuidString):\(workingSurface.id.uuidString)",
                        workspaceID: workspace.id,
                        surfaceID: workingSurface.id,
                        title: workspace.title,
                        detail: singleLineDetail(workingSurface.title),
                        seatName: workingSurface.seatName
                    ))
                }
            } else if let pr = workspace.readyPullRequest {
                let prTrace = pullRequestTrace(
                    for: workspace,
                    pr: pr,
                    latestTraceByWorkspace: latestTraceByWorkspace,
                    latestTraceBySurface: latestTraceBySurface
                )
                let combined = combinedPullRequestReceipts(
                    workspaceID: workspace.id,
                    pr: pr,
                    latestTrace: prTrace
                )
                let verdict = UltronProofReceipt.rollup(combined)
                let surface = pr.surfaceID.flatMap { surfaceID in
                    workspace.surfaces.first { $0.id == surfaceID }
                }

                switch verdict {
                case .fail:
                    needsYouItems.append(workspace.title)
                    failedProofsCount += 1
                    if needsYouEntries.count < 8 {
                        let failDetail = combined.last(where: { $0.verdict == .fail })
                            .flatMap { singleLineDetail($0.summary) }
                            ?? "\(pr.label) #\(pr.number)"
                        needsYouEntries.append(GlobalChatDigestEntry(
                            id: "failed-proof:\(workspace.id.uuidString):pr-\(pr.number)",
                            workspaceID: workspace.id,
                            surfaceID: pr.surfaceID ?? prTrace?.surfaceID,
                            title: workspace.title,
                            detail: failDetail,
                            seatName: surface?.seatName,
                            proofVerdict: .fail,
                            proofReceipts: combined
                        ))
                    }
                case .cannotTell:
                    unverifiedDoneCount += 1
                    if doneEntries.count < 8 {
                        doneEntries.append(GlobalChatDigestEntry(
                            id: "unverified:\(workspace.id.uuidString):pr-\(pr.number)",
                            workspaceID: workspace.id,
                            surfaceID: pr.surfaceID ?? prTrace?.surfaceID,
                            title: workspace.title,
                            detail: "\(pr.label) #\(pr.number) — unverified",
                            seatName: surface?.seatName,
                            proofVerdict: .cannotTell,
                            proofReceipts: combined
                        ))
                    }
                case .pass:
                    doneCount += 1
                    if doneEntries.count < 8 {
                        doneEntries.append(GlobalChatDigestEntry(
                            id: "done:\(workspace.id.uuidString):pr-\(pr.number)",
                            workspaceID: workspace.id,
                            surfaceID: pr.surfaceID ?? prTrace?.surfaceID,
                            title: workspace.title,
                            detail: "\(pr.label) #\(pr.number)",
                            seatName: surface?.seatName,
                            proofVerdict: .pass,
                            proofReceipts: combined
                        ))
                    }
                }
            } else if let trace = latestTrace, trace.status == "completed" {
                let verdict = trace.effectiveProofVerdict
                let receipts = trace.proofReceipts ?? []
                let surface = workspace.surfaces.first { $0.id == trace.surfaceID }

                switch verdict {
                case .pass:
                    doneCount += 1
                    if doneEntries.count < 8 {
                        let detail = receipts.last(where: { $0.verdict == .pass })
                            .flatMap { singleLineDetail($0.summary) }
                            ?? trace.summary.flatMap(singleLineDetail)
                        doneEntries.append(GlobalChatDigestEntry(
                            id: "done:\(workspace.id.uuidString):trace-\(trace.id.uuidString)",
                            workspaceID: workspace.id,
                            surfaceID: trace.surfaceID,
                            title: workspace.title,
                            detail: detail,
                            seatName: surface?.seatName,
                            proofVerdict: .pass,
                            proofReceipts: receipts
                        ))
                    }
                case .cannotTell:
                    unverifiedDoneCount += 1
                    if doneEntries.count < 8 {
                        let baseSummary = trace.summary.flatMap(singleLineDetail)
                        let detail = baseSummary.map { "\($0) — unverified" } ?? "Unverified (cannot_tell)"
                        doneEntries.append(GlobalChatDigestEntry(
                            id: "unverified:\(workspace.id.uuidString):trace-\(trace.id.uuidString)",
                            workspaceID: workspace.id,
                            surfaceID: trace.surfaceID,
                            title: workspace.title,
                            detail: detail,
                            seatName: surface?.seatName,
                            proofVerdict: .cannotTell,
                            proofReceipts: receipts
                        ))
                    }
                case .fail:
                    needsYouItems.append(workspace.title)
                    failedProofsCount += 1
                    if needsYouEntries.count < 8 {
                        let failDetail = receipts.last(where: { $0.verdict == .fail })
                            .flatMap { singleLineDetail($0.summary) }
                            ?? trace.summary.flatMap(singleLineDetail)
                            ?? "Proof failed"
                        needsYouEntries.append(GlobalChatDigestEntry(
                            id: "failed-proof:\(workspace.id.uuidString):trace-\(trace.id.uuidString)",
                            workspaceID: workspace.id,
                            surfaceID: trace.surfaceID,
                            title: workspace.title,
                            detail: failDetail,
                            seatName: surface?.seatName,
                            proofVerdict: .fail,
                            proofReceipts: receipts
                        ))
                    }
                }
            }
        }

        let headline = Self.headline(
            needsYou: needsYouItems.count,
            inProgress: inProgressItems.count,
            done: doneCount,
            unverifiedDone: unverifiedDoneCount,
            failedProofs: failedProofsCount,
            totalWorkspaces: workspaces.count
        )

        return GlobalChatDigest(
            headline: headline,
            needsYou: needsYouItems.count,
            inProgress: inProgressItems.count,
            done: doneCount,
            needsYouItems: Array(needsYouItems.prefix(6)),
            inProgressItems: Array(inProgressItems.prefix(6)),
            needsYouEntries: needsYouEntries,
            inProgressEntries: inProgressEntries,
            doneEntries: doneEntries,
            unverifiedDone: unverifiedDoneCount,
            failedProofs: failedProofsCount
        )
    }

    /// Renders a concise human-readable digest reply for fast-path `/digest` and `/status` queries.
    static func formattedSummary(from digest: GlobalChatDigest) -> String {
        var sections: [String] = [digest.headline]

        if let entries = digest.needsYouEntries, !entries.isEmpty {
            let header = String(localized: "global.digest.section.needsYou", defaultValue: "Needs you:")
            let lines = entries.map(formatEntry)
            sections.append(([header] + lines).joined(separator: "\n"))
        } else if !digest.needsYouItems.isEmpty {
            let header = String(localized: "global.digest.section.needsYou", defaultValue: "Needs you:")
            let lines = digest.needsYouItems.map { "- \($0)" }
            sections.append(([header] + lines).joined(separator: "\n"))
        }

        if let entries = digest.inProgressEntries, !entries.isEmpty {
            let header = String(localized: "global.digest.section.inProgress", defaultValue: "In progress:")
            let lines = entries.map(formatEntry)
            sections.append(([header] + lines).joined(separator: "\n"))
        } else if !digest.inProgressItems.isEmpty {
            let header = String(localized: "global.digest.section.inProgress", defaultValue: "In progress:")
            let lines = digest.inProgressItems.map { "- \($0)" }
            sections.append(([header] + lines).joined(separator: "\n"))
        }

        if let entries = digest.doneEntries, !entries.isEmpty {
            let verifiedEntries = entries.filter { $0.proofVerdict != .cannotTell && $0.proofVerdict != .fail }
            let unverifiedEntries = entries.filter { $0.proofVerdict == .cannotTell }
            if !verifiedEntries.isEmpty {
                let header = String(localized: "global.digest.section.readyPass", defaultValue: "Ready (pass):")
                let lines = verifiedEntries.map(formatEntry)
                sections.append(([header] + lines).joined(separator: "\n"))
            }
            if !unverifiedEntries.isEmpty {
                let header = String(localized: "global.digest.section.unverified", defaultValue: "Unverified (cannot_tell):")
                let lines = unverifiedEntries.map(formatEntry)
                sections.append(([header] + lines).joined(separator: "\n"))
            }
        }

        return sections.joined(separator: "\n\n")
    }

    private static func formatEntry(_ entry: GlobalChatDigestEntry) -> String {
        var label = entry.title
        if let seat = entry.seatName?.trimmingCharacters(in: .whitespacesAndNewlines), !seat.isEmpty {
            label += " (\(seat))"
        }
        let verdictSuffix = entry.proofVerdict == .fail ? " [proof: fail]" : ""
        if let detail = entry.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
            return "- \(label): \(detail)\(verdictSuffix)"
        }
        return "- \(label)\(verdictSuffix)"
    }

    private static func singleLineDetail(_ raw: String) -> String? {
        let collapsed = raw
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= 160 { return collapsed }
        return String(collapsed.prefix(159)) + "…"
    }

    static func build(
        from workspaces: [GlobalChatWorkspace],
        turnTraces: [UltronTurnTrace] = [],
        now: Date = Date()
    ) -> UltronStateSnapshot {
        let latestTraceByWorkspace = latestTracesByWorkspace(from: turnTraces)
        let latestTraceBySurface = latestTracesBySurface(from: turnTraces)

        let summaries = workspaces.map { workspace -> UltronWorkspaceStateSummary in
            let waitingSurface = workspace.surfaces.first { $0.prompt != nil || $0.activity == .blocked }
            let workingSurface = workspace.surfaces.first { $0.activity == .working }
            let latestTrace = latestTraceByWorkspace[workspace.id]

            let state: String
            let activeSeat: String?
            let planSummary: String?
            let proofVerdict: UltronProofVerdict?
            let proofReceipts: [UltronProofReceipt]?

            if let waitingSurface {
                state = "waiting_for_human"
                activeSeat = waitingSurface.seatName ?? waitingSurface.provider?.rawValue ?? waitingSurface.title
                planSummary = waitingSurface.prompt?.text
                proofVerdict = latestTrace?.effectiveProofVerdict
                proofReceipts = latestTrace?.proofReceipts
            } else if let workingSurface {
                state = "working"
                activeSeat = workingSurface.provider?.rawValue ?? workingSurface.title
                planSummary = workingSurface.title
                proofVerdict = latestTrace?.effectiveProofVerdict
                proofReceipts = latestTrace?.proofReceipts
            } else if let pr = workspace.readyPullRequest {
                let prTrace = pullRequestTrace(
                    for: workspace,
                    pr: pr,
                    latestTraceByWorkspace: latestTraceByWorkspace,
                    latestTraceBySurface: latestTraceBySurface
                )
                let combined = combinedPullRequestReceipts(
                    workspaceID: workspace.id,
                    pr: pr,
                    latestTrace: prTrace
                )
                state = "done"
                activeSeat = nil
                planSummary = "\(pr.label) #\(pr.number)"
                proofVerdict = UltronProofReceipt.rollup(combined)
                proofReceipts = combined
            } else if let trace = latestTrace, trace.status == "completed" {
                let verdict = trace.effectiveProofVerdict
                let receipts = trace.proofReceipts ?? []
                let surface = workspace.surfaces.first { $0.id == trace.surfaceID }
                activeSeat = surface?.seatName ?? surface?.provider?.rawValue ?? trace.provider
                proofVerdict = verdict
                proofReceipts = receipts
                switch verdict {
                case .pass:
                    state = "done"
                    planSummary = receipts.last(where: { $0.verdict == .pass })?.summary ?? trace.summary
                case .cannotTell:
                    state = "unverified"
                    planSummary = trace.summary ?? "Unverified (cannot_tell)"
                case .fail:
                    state = "failed_proof"
                    planSummary = receipts.last(where: { $0.verdict == .fail })?.summary ?? trace.summary
                }
            } else {
                state = "idle"
                activeSeat = workspace.surfaces.first?.provider?.rawValue
                planSummary = nil
                proofVerdict = latestTrace?.effectiveProofVerdict
                proofReceipts = latestTrace?.proofReceipts
            }

            return UltronWorkspaceStateSummary(
                id: workspace.id,
                title: workspace.title,
                state: state,
                planSummary: planSummary,
                activeSeat: activeSeat,
                proofVerdict: proofVerdict,
                proofReceipts: proofReceipts
            )
        }

        return UltronStateSnapshot(
            version: UltronStateSnapshot.currentVersion,
            updatedAt: timestampFormatter.string(from: now),
            digest: digest(from: workspaces, turnTraces: turnTraces),
            workspaces: summaries
        )
    }

    private struct SurfaceTraceKey: Hashable {
        let workspaceID: UUID
        let surfaceID: UUID
    }

    private static func latestTracesByWorkspace(from turnTraces: [UltronTurnTrace]) -> [UUID: UltronTurnTrace] {
        var latestByWorkspace: [UUID: UltronTurnTrace] = [:]
        for trace in turnTraces {
            if let existing = latestByWorkspace[trace.workspaceID] {
                if trace.endedAt > existing.endedAt {
                    latestByWorkspace[trace.workspaceID] = trace
                }
            } else {
                latestByWorkspace[trace.workspaceID] = trace
            }
        }
        return latestByWorkspace
    }

    private static func latestTracesBySurface(from turnTraces: [UltronTurnTrace]) -> [SurfaceTraceKey: UltronTurnTrace] {
        var latestBySurface: [SurfaceTraceKey: UltronTurnTrace] = [:]
        for trace in turnTraces {
            let key = SurfaceTraceKey(workspaceID: trace.workspaceID, surfaceID: trace.surfaceID)
            if let existing = latestBySurface[key] {
                if trace.endedAt > existing.endedAt {
                    latestBySurface[key] = trace
                }
            } else {
                latestBySurface[key] = trace
            }
        }
        return latestBySurface
    }

    private static func pullRequestTrace(
        for workspace: GlobalChatWorkspace,
        pr: GlobalChatPullRequest,
        latestTraceByWorkspace: [UUID: UltronTurnTrace],
        latestTraceBySurface: [SurfaceTraceKey: UltronTurnTrace]
    ) -> UltronTurnTrace? {
        if let surfaceID = pr.surfaceID {
            return latestTraceBySurface[SurfaceTraceKey(workspaceID: workspace.id, surfaceID: surfaceID)]
        }
        guard workspace.surfaces.count <= 1 else { return nil }
        return latestTraceByWorkspace[workspace.id]
    }

    private static func combinedPullRequestReceipts(
        workspaceID: UUID,
        pr: GlobalChatPullRequest,
        latestTrace: UltronTurnTrace?
    ) -> [UltronProofReceipt] {
        let ciReceipt = UltronProofReceipt(
            id: "ci:\(workspaceID.uuidString):pr-\(pr.number)",
            kind: .ci,
            verdict: .pass,
            summary: "\(pr.label) #\(pr.number) checks passed",
            recordedAt: latestTrace?.endedAt ?? Date(timeIntervalSince1970: 0)
        )
        return [ciReceipt] + (latestTrace?.proofReceipts ?? [])
    }

    private static func headline(
        needsYou: Int,
        inProgress: Int,
        done: Int,
        unverifiedDone: Int = 0,
        failedProofs: Int = 0,
        totalWorkspaces: Int
    ) -> String {
        var parts: [String] = []
        if needsYou > 0 { parts.append("\(needsYou) need you") }
        if inProgress > 0 { parts.append("\(inProgress) working") }
        if done > 0 { parts.append("\(done) ready") }
        if unverifiedDone > 0 { parts.append("\(unverifiedDone) unverified") }
        if failedProofs > 0 {
            parts.append(failedProofs == 1 ? "1 failed proof" : "\(failedProofs) failed proofs")
        }
        if !parts.isEmpty {
            return parts.joined(separator: " · ")
        }
        return totalWorkspaces == 0 ? "No workspaces open" : "All \(totalWorkspaces) workspaces idle"
    }
}

/// Atomically persists the latest `UltronStateSnapshot` on change without churning disk on idle polls.
final class UltronStateSnapshotStore: @unchecked Sendable {
    static let shared = UltronStateSnapshotStore()

    private let lock = NSLock()
    private let fileURL: URL
    private var lastPersistedDigest: GlobalChatDigest?
    private var lastPersistedWorkspaces: [UltronWorkspaceStateSummary]?

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            let bundleDir = Self.bundleScopedDirectoryName()
            self.fileURL = appSupport
                .appendingPathComponent(bundleDir, isDirectory: true)
                .appendingPathComponent("ultron-state.json")
        }
    }

    private static func bundleScopedDirectoryName() -> String {
        guard let bundleID = Bundle.main.bundleIdentifier,
              !bundleID.isEmpty,
              bundleID != "com.darkroom.programa" else {
            return "programa"
        }
        return "programa-\(bundleID)"
    }

    @discardableResult
    func persistIfChanged(_ snapshot: UltronStateSnapshot) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if lastPersistedDigest == snapshot.digest && lastPersistedWorkspaces == snapshot.workspaces {
            return false
        }

        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
            lastPersistedDigest = snapshot.digest
            lastPersistedWorkspaces = snapshot.workspaces
            return true
        } catch {
            return false
        }
    }

    func readSnapshot() -> UltronStateSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(UltronStateSnapshot.self, from: data)
    }
}
