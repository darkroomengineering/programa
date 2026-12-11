import AppKit
import SwiftUI

struct ReviewPanelComposerTopology: Equatable {
    let filePath: String
    let anchorLine: Int
    let startLine: Int
    let endLine: Int
    let text: String
}

struct ReviewPanelFileKey: Hashable {
    let path: String
    let occurrence: Int
}

struct ReviewPanelAnnotatedLine: Equatable {
    let line: ReviewDiffLine
    /// The new-file line number a comment attached at this row would address: the line's
    /// own `newLineNumber` when present, otherwise the nearest preceding new-file line.
    let anchorLine: Int
}

enum ReviewPanelRowID: Hashable {
    case fileHeader(ReviewPanelFileKey)
    case notDiffable(ReviewPanelFileKey)
    case hunkHeader(ReviewPanelFileKey, Int)
    case line(ReviewPanelFileKey, Int, Int)
    case composer(ReviewPanelFileKey, Int, Int)
    case fileSpacing(ReviewPanelFileKey)
}

enum ReviewPanelRow: Identifiable, Equatable {
    case fileHeader(key: ReviewPanelFileKey, file: ReviewFileDiff)
    case notDiffable(key: ReviewPanelFileKey, reason: ReviewNotDiffableReason)
    case hunkHeader(key: ReviewPanelFileKey, hunkIndex: Int, header: String)
    case line(
        key: ReviewPanelFileKey,
        hunkIndex: Int,
        lineIndex: Int,
        row: ReviewPanelAnnotatedLine,
        filePath: String
    )
    case composer(key: ReviewPanelFileKey, hunkIndex: Int, lineIndex: Int)
    case fileSpacing(key: ReviewPanelFileKey)

    var id: ReviewPanelRowID {
        switch self {
        case .fileHeader(let key, _):
            return .fileHeader(key)
        case .notDiffable(let key, _):
            return .notDiffable(key)
        case .hunkHeader(let key, let hunkIndex, _):
            return .hunkHeader(key, hunkIndex)
        case .line(let key, let hunkIndex, let lineIndex, _, _):
            return .line(key, hunkIndex, lineIndex)
        case .composer(let key, let hunkIndex, let lineIndex):
            return .composer(key, hunkIndex, lineIndex)
        case .fileSpacing(let key):
            return .fileSpacing(key)
        }
    }
}

/// Computes the stable row topology consumed by the lazy review list. The revision is supplied
/// by `ReviewPanel.apply(snapshot:)`; composer fields that do not move the composer are excluded
/// from the cache key so editing text or extending a range upward does not rebuild every row.
final class ReviewPanelRowPlanner {
    private struct ComposerPlacement: Equatable {
        let filePath: String
        let endLine: Int
    }

    private struct CacheKey: Equatable {
        let panelID: UUID
        let filesRevision: UInt64
        let collapsedFilePaths: Set<String>
        let composerPlacement: ComposerPlacement?
    }

    private var key: CacheKey?
    private var cachedRows: [ReviewPanelRow] = []
    private(set) var rebuildCount = 0

    func rows(
        panelID: UUID,
        filesRevision: UInt64,
        collapsedFilePaths: Set<String>,
        composer: ReviewPanelComposerTopology?,
        files: [ReviewFileDiff]
    ) -> [ReviewPanelRow] {
        let nextKey = CacheKey(
            panelID: panelID,
            filesRevision: filesRevision,
            collapsedFilePaths: collapsedFilePaths,
            composerPlacement: composer.map {
                ComposerPlacement(filePath: $0.filePath, endLine: $0.endLine)
            }
        )
        guard key != nextKey else { return cachedRows }

        var rows: [ReviewPanelRow] = []
        var fileOccurrences: [String: Int] = [:]

        for file in files {
            let occurrence = fileOccurrences[file.id, default: 0]
            fileOccurrences[file.id] = occurrence + 1
            let fileKey = ReviewPanelFileKey(path: file.id, occurrence: occurrence)
            rows.append(.fileHeader(key: fileKey, file: file))

            if let reason = file.notDiffableReason {
                rows.append(.notDiffable(key: fileKey, reason: reason))
            } else if !collapsedFilePaths.contains(file.id) {
                for (hunkIndex, hunk) in file.hunks.enumerated() {
                    rows.append(.hunkHeader(key: fileKey, hunkIndex: hunkIndex, header: hunk.header))
                    for (lineIndex, row) in annotatedRows(for: hunk).enumerated() {
                        rows.append(
                            .line(
                                key: fileKey,
                                hunkIndex: hunkIndex,
                                lineIndex: lineIndex,
                                row: row,
                                filePath: file.id
                            )
                        )
                        if nextKey.composerPlacement?.filePath == file.id,
                           nextKey.composerPlacement?.endLine == row.anchorLine {
                            rows.append(.composer(key: fileKey, hunkIndex: hunkIndex, lineIndex: lineIndex))
                        }
                    }
                }
            }

            rows.append(.fileSpacing(key: fileKey))
        }

        key = nextKey
        cachedRows = rows
        rebuildCount += 1
        return rows
    }

    private func annotatedRows(for hunk: ReviewHunk) -> [ReviewPanelAnnotatedLine] {
        var anchor = hunk.lines.first(where: { $0.newLineNumber != nil })?.newLineNumber ?? 0
        return hunk.lines.map { line in
            if let newLineNumber = line.newLineNumber {
                anchor = newLineNumber
            }
            return ReviewPanelAnnotatedLine(line: line, anchorLine: anchor)
        }
    }
}

extension ReviewNotDiffableReason {
    /// Shown in place of the file's hunks, in the native list and in the Pierre viewer.
    var label: String {
        switch self {
        case .binary:
            return String(localized: "review.notDiffable.binary", defaultValue: "Binary file -- not diffable")
        case .tooLarge(let sizeBytes):
            let kilobytes = sizeBytes / 1024
            return String(localized: "review.notDiffable.tooLarge", defaultValue: "Too large to diff (\(kilobytes) KB)")
        case .newUntrackedFile:
            return String(localized: "review.notDiffable.newUntrackedFile", defaultValue: "New file")
        }
    }
}

/// SwiftUI view for a `ReviewPanel`: per-file collapsible diff sections, click-a-line (or
/// shift-click a range) to attach a comment, and a "Send to agent" action. Modeled on
/// `MarkdownPanelView.swift`'s structure (focus-flash overlay, read-only content). The diff body
/// is drawn by `ReviewDiffWebView` unless `app.reviewDiffRenderer` is `native`; the native list
/// renders colored +/- rows in a monospace font, without syntax highlighting.
/// See docs/plans/diff-review-panel.md §1/§3.
struct ReviewPanelView: View {
    @ObservedObject var panel: ReviewPanel
    let isFocused: Bool
    let isVisibleInUI: Bool
    let portalPriority: Int
    let onRequestPanelFocus: () -> Void

    @State private var collapsedFilePaths: Set<String> = []
    @State private var composer: InlineComposerState?
    @State private var commentAdmissionError: String?
    @State private var rowPlanner = ReviewPanelRowPlanner()
    @State private var isConfirmingCheckpointRevert = false
    @State private var isShowingTurnTimeline = false
    @State private var pendingTimelineRevertCheckpoint: ReviewCheckpoint?
    @FocusState private var isComposerFocused: Bool
    @AppStorage(ReviewDiffRendererSettings.rendererKey) private var diffRenderer = ReviewDiffRendererSettings.defaultRenderer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct InlineComposerState {
        let filePath: String
        let anchorLine: Int
        var startLine: Int
        var endLine: Int
        var text: String = ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            if let readiness = panel.mergeReadiness {
                Divider()
                mergeReadinessSection(readiness)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
            if isShowingTurnTimeline {
                Divider()
                turnTimelineSection
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
            Divider()
            if diffRenderer == .pierre, let bundleDirectory = ReviewDiffWebView.bundleDirectory {
                pierreDiffContent(bundleDirectory: bundleDirectory)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let lastError = panel.lastError {
                            errorBanner(for: lastError)
                                .padding(16)
                        } else if panel.files.isEmpty {
                            emptyStateView
                                .padding(24)
                        } else {
                            ForEach(reviewRows) { row in
                                reviewRow(row)
                            }
                        }

                        if !panel.comments.isEmpty {
                            pendingCommentsSection
                                .padding(16)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if panel.mergeReadiness == nil {
                panel.refreshMergeReadiness()
            }
        }
        .alert(String(localized: "review.comment.addFailed", defaultValue: "Could not add comment"), isPresented: Binding(
            get: { commentAdmissionError != nil },
            set: { if !$0 { commentAdmissionError = nil } }
        )) {
            Button(String(localized: "common.ok", defaultValue: "OK"), role: .cancel) { commentAdmissionError = nil }
        } message: {
            Text(commentAdmissionError ?? "")
        }
        .alert(String(localized: "review.checkpoint.revertFailed", defaultValue: "Could not revert files"), isPresented: Binding(
            get: { panel.checkpointRestoreFailure != nil },
            set: { if !$0 { panel.dismissCheckpointRestoreFailure() } }
        ), presenting: panel.checkpointRestoreFailure) { failure in
            if let conflictPaths = failure.conflictPaths {
                Button(String(localized: "review.checkpoint.confirm.overwrite", defaultValue: "Revert anyway"), role: .destructive) {
                    panel.revertCheckpoint(failure.checkpoint, confirmedConflictPaths: conflictPaths)
                }
                Button(String(localized: "review.checkpoint.confirm.cancel", defaultValue: "Cancel"), role: .cancel) {}
            } else {
                Button(String(localized: "common.ok", defaultValue: "OK"), role: .cancel) {}
            }
        } message: { failure in
            Text(failure.message)
        }
        .alert(
            String(localized: "review.timeline.confirm.title", defaultValue: "Revert to Selected Checkpoint?"),
            isPresented: Binding(
                get: { pendingTimelineRevertCheckpoint != nil },
                set: { if !$0 { pendingTimelineRevertCheckpoint = nil } }
            ),
            presenting: pendingTimelineRevertCheckpoint
        ) { checkpoint in
            Button(String(localized: "review.checkpoint.confirm.revert", defaultValue: "Revert"), role: .destructive) {
                panel.restoreCheckpoint(checkpoint)
                pendingTimelineRevertCheckpoint = nil
            }
            Button(String(localized: "review.checkpoint.confirm.cancel", defaultValue: "Cancel"), role: .cancel) {
                pendingTimelineRevertCheckpoint = nil
            }
        } message: { _ in
            Text(String(
                localized: "review.timeline.confirm.message",
                defaultValue: "Reverses the file changes from this checkpoint. Your current files are saved first so you can undo the revert."
            ))
        }
        .background(Color(nsColor: .textBackgroundColor))
        .background {
            if isVisibleInUI {
                // Low-priority tap target so clicking empty panel chrome requests focus
                // without stealing taps from line rows / buttons rendered above it.
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { onRequestPanelFocus() }
            }
        }
        .overlay {
            let flash = FocusFlashPattern.timeline(reduceMotion: reduceMotion)
            PhaseAnimator(flash.values.indices, trigger: panel.focusFlashToken) { phaseIndex in
                RoundedRectangle(cornerRadius: FocusFlashPattern.ringCornerRadius)
                    .stroke(programaAccentColor().opacity(flash.opacity(atPhase: phaseIndex)), lineWidth: 3)
                    .shadow(color: programaAccentColor().opacity(flash.opacity(atPhase: phaseIndex) * 0.35), radius: 10)
                    .padding(FocusFlashPattern.ringInset)
                    .allowsHitTesting(false)
            } animation: { phaseIndex in
                flash.phaseAnimation(at: phaseIndex)
            }
        }
    }

    // MARK: - Pierre diff viewer

    /// Same states as the native list, but the diff rows come from `ReviewDiffWebView`, which
    /// scrolls itself. The composer and pending comments stay native below it.
    private func pierreDiffContent(bundleDirectory: URL) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let lastError = panel.lastError {
                errorBanner(for: lastError)
                    .padding(16)
                Spacer(minLength: 0)
            } else if panel.files.isEmpty {
                emptyStateView
                    .padding(24)
                Spacer(minLength: 0)
            } else {
                // Mounted while the tab is hidden too (Bonsplit keeps every tab's view), so
                // switching tabs keeps the page and its scroll position instead of reloading.
                ReviewDiffWebView(
                    patch: panel.viewerPatch,
                    files: panel.files,
                    editablePaths: panel.inlineEditablePaths,
                    revision: panel.filesRevision,
                    style: .split,
                    isVisibleInUI: isVisibleInUI,
                    bundleDirectory: bundleDirectory,
                    onLoadFile: { [weak panel] path, completion in
                        guard let panel else { return completion(.failure(.notEditable)) }
                        panel.loadEditableFile(path: path, completion: completion)
                    },
                    onSaveFile: { [weak panel] path, contents, token, completion in
                        guard let panel else { return completion(.failure(.notEditable)) }
                        panel.saveEditedFile(path: path, contents: contents, token: token, completion: completion)
                    }
                ) { selection in
                    composer = InlineComposerState(
                        filePath: selection.filePath,
                        anchorLine: selection.startLine,
                        startLine: selection.startLine,
                        endLine: selection.endLine
                    )
                    isComposerFocused = true
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let composer {
                Divider()
                Text(verbatim: "\(composer.filePath):\(composer.startLine == composer.endLine ? "\(composer.startLine)" : "\(composer.startLine)-\(composer.endLine)")")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                inlineComposer(composer)
                    .padding(.bottom, 4)
            }

            if !panel.comments.isEmpty {
                ScrollView {
                    pendingCommentsSection
                        .padding(16)
                }
                .frame(maxHeight: 240)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "checklist")
                .foregroundColor(.secondary)
            Text(panel.displayTitle)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Spacer()
            if panel.isRefreshing || panel.isRestoringCheckpoint {
                ProgressView()
                    .controlSize(.small)
            }
            if let checkpoint = panel.latestCheckpoint {
                checkpointRevertButton(for: checkpoint)
            }
            turnTimelineToggleButton
            Button {
                panel.refresh()
                panel.refreshMergeReadiness()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .safeHelp(String(localized: "review.refresh.help", defaultValue: "Refresh diff"))
            .accessibilityLabel(String(localized: "review.refresh.help", defaultValue: "Refresh diff"))
        }
    }

    /// After a revert the newest checkpoint is the pre-revert save, so the same button offers the undo.
    private func checkpointRevertButton(for checkpoint: ReviewCheckpoint) -> some View {
        let isUndo = checkpoint.kind == .beforeRevert
        let title = isUndo
            ? String(localized: "review.checkpoint.undo.button", defaultValue: "Undo File Revert")
            : String(localized: "review.checkpoint.revert.button", defaultValue: "Revert Files to Before Last Turn")
        return Button(title) {
            isConfirmingCheckpointRevert = true
        }
        .buttonStyle(.borderless)
        .font(.system(size: 11))
        .lineLimit(1)
        .disabled(panel.isRestoringCheckpoint)
        .alert(title, isPresented: $isConfirmingCheckpointRevert) {
            Button(String(localized: "review.checkpoint.confirm.revert", defaultValue: "Revert"), role: .destructive) {
                panel.revertCheckpoint(checkpoint)
            }
            Button(String(localized: "review.checkpoint.confirm.cancel", defaultValue: "Cancel"), role: .cancel) {}
        } message: {
            Text(isUndo
                ? String(
                    localized: "review.checkpoint.undo.message",
                    defaultValue: "Restores the files affected by the last revert. Your current files are saved first."
                )
                : String(
                    localized: "review.checkpoint.revert.message",
                    defaultValue: "Reverses the file changes from the agent’s last turn. Your current files are saved first so you can undo the revert."
                ))
        }
    }

    // MARK: - Turn Timeline

    private struct TimelineEntry: Identifiable {
        let id: String
        let timestamp: Date?
        let checkpoint: ReviewCheckpoint?
        let trace: UltronTurnTrace?
    }

    private var timelineEntries: [TimelineEntry] {
        var traceByRef: [String: UltronTurnTrace] = [:]
        for trace in panel.turnTraces {
            if let ref = trace.checkpointRef, traceByRef[ref] == nil {
                traceByRef[ref] = trace
            }
        }
        var consumedTraceIDs: Set<UUID> = []
        var entries: [TimelineEntry] = []
        for checkpoint in panel.checkpoints {
            let matched = traceByRef[checkpoint.ref]
            if let matched { consumedTraceIDs.insert(matched.id) }
            entries.append(TimelineEntry(
                id: "cp:\(checkpoint.ref)",
                timestamp: checkpoint.createdAt ?? matched?.endedAt,
                checkpoint: checkpoint,
                trace: matched
            ))
        }
        for trace in panel.turnTraces where !consumedTraceIDs.contains(trace.id) {
            entries.append(TimelineEntry(
                id: "tr:\(trace.id.uuidString)",
                timestamp: trace.endedAt,
                checkpoint: nil,
                trace: trace
            ))
        }
        return entries.sorted { lhs, rhs in
            (lhs.timestamp ?? .distantPast) > (rhs.timestamp ?? .distantPast)
        }
    }

    private var turnTimelineToggleButton: some View {
        let count = timelineEntries.count
        return Button {
            isShowingTurnTimeline.toggle()
            if isShowingTurnTimeline {
                panel.reloadTimeline()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "clock.arrow.circlepath")
                Text(String(localized: "review.timeline.button", defaultValue: "Timeline"))
                if count > 0 {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(isShowingTurnTimeline ? programaAccentColor().opacity(0.22) : Color.secondary.opacity(0.16))
                        )
                }
            }
            .font(.system(size: 11, weight: isShowingTurnTimeline ? .semibold : .regular))
            .foregroundColor(isShowingTurnTimeline ? programaAccentColor() : .secondary)
        }
        .buttonStyle(.borderless)
        .safeHelp(String(localized: "review.timeline.button.help", defaultValue: "Toggle turn checkpoint timeline"))
        .accessibilityLabel(String(localized: "review.timeline.button.help", defaultValue: "Toggle turn checkpoint timeline"))
    }

    private var turnTimelineSection: some View {
        let entries = timelineEntries
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
                Text(String(localized: "review.timeline.title", defaultValue: "Turn Timeline"))
                    .font(.system(size: 11, weight: .semibold))
                if !entries.isEmpty {
                    Text(verbatim: "(\(entries.count))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    isShowingTurnTimeline = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .safeHelp(String(localized: "review.timeline.close.help", defaultValue: "Hide turn timeline"))
                .accessibilityLabel(String(localized: "review.timeline.close.help", defaultValue: "Hide turn timeline"))
            }

            if entries.isEmpty {
                Text(String(
                    localized: "review.timeline.empty",
                    defaultValue: "No turn checkpoints or traces recorded for this surface yet."
                ))
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(entries) { entry in
                            turnTimelineRow(entry)
                        }
                    }
                }
                .frame(maxHeight: 200)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func turnTimelineRow(_ entry: TimelineEntry) -> some View {
        let files = entry.checkpoint?.changedFiles ?? entry.trace?.changedFiles
        let insertions = entry.checkpoint?.insertions ?? entry.trace?.insertions
        let deletions = entry.checkpoint?.deletions ?? entry.trace?.deletions

        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    timelineBadge(for: entry)
                    if let trace = entry.trace {
                        proofVerdictPill(for: trace.effectiveProofVerdict)
                    }
                    if let trace = entry.trace, !trace.model.isEmpty {
                        Text(verbatim: trace.model)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    if let timestamp = entry.timestamp {
                        Text(timestamp, style: .relative)
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    if let files, let insertions, let deletions {
                        HStack(spacing: 4) {
                            Text(files == 1
                                ? String(localized: "review.timeline.oneFile", defaultValue: "1 file")
                                : String(localized: "review.timeline.filesCount", defaultValue: "\(files) files"))
                                .foregroundColor(.secondary)
                            Text(verbatim: "+\(insertions)")
                                .foregroundColor(.green)
                            Text(verbatim: "-\(deletions)")
                                .foregroundColor(.red)
                        }
                        .font(.system(size: 10, design: .monospaced))
                    }
                    if let trace = entry.trace {
                        Text(verbatim: Self.formatTraceUsage(tokens: trace.totalTokens, durationMs: trace.durationMs))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }
                if let summary = entry.trace?.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                if let receipts = entry.trace?.proofReceipts, !receipts.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(receipts) { receipt in
                            proofReceiptRow(receipt)
                        }
                    }
                    .padding(.top, 2)
                }
            }

            Spacer(minLength: 8)

            if let checkpoint = entry.checkpoint, checkpoint.expectedCommit != nil {
                Button(String(localized: "review.timeline.revertToHere", defaultValue: "Revert to here")) {
                    pendingTimelineRevertCheckpoint = checkpoint
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(panel.isRestoringCheckpoint)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        )
    }

    @ViewBuilder
    private func proofVerdictPill(for verdict: UltronProofVerdict) -> some View {
        let (label, icon, tint): (String, String, Color) = {
            switch verdict {
            case .pass:
                return (
                    String(localized: "review.timeline.proof.verified", defaultValue: "Verified"),
                    "checkmark.circle.fill",
                    .green
                )
            case .fail:
                return (
                    String(localized: "review.timeline.proof.failed", defaultValue: "Failed"),
                    "xmark.circle.fill",
                    .red
                )
            case .cannotTell:
                return (
                    String(localized: "review.timeline.proof.unverified", defaultValue: "Unverified"),
                    "questionmark.circle",
                    .orange
                )
            }
        }()
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .semibold))
                .accessibilityHidden(true)
            Text(label)
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundColor(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.14)))
    }

    @ViewBuilder
    private func proofReceiptRow(_ receipt: UltronProofReceipt) -> some View {
        let tint: Color = {
            switch receipt.verdict {
            case .pass: return .green
            case .fail: return .red
            case .cannotTell: return .orange
            }
        }()
        HStack(spacing: 5) {
            Circle()
                .fill(tint)
                .frame(width: 5, height: 5)
                .accessibilityHidden(true)
            Text(verbatim: receipt.kind.rawValue)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(tint)
            Text(receipt.summary)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .lineLimit(1)
            if let exitCode = receipt.exitCode {
                Text(String(
                    localized: "review.timeline.proof.exitCode",
                    defaultValue: "exit \(exitCode)"
                ))
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(exitCode == 0 ? .secondary : .red)
            }
        }
    }

    @ViewBuilder
    private func timelineBadge(for entry: TimelineEntry) -> some View {
        let label: String = {
            if let trace = entry.trace, !trace.provider.isEmpty {
                return trace.provider
            }
            if let checkpoint = entry.checkpoint {
                switch checkpoint.kind {
                case .turnStart:
                    return String(localized: "review.timeline.kind.turnStart", defaultValue: "Turn")
                case .beforeRevert:
                    return String(localized: "review.timeline.kind.beforeRevert", defaultValue: "Pre-Revert")
                }
            }
            return String(localized: "review.timeline.kind.turnStart", defaultValue: "Turn")
        }()
        let tint: Color = {
            if let status = entry.trace?.status {
                switch status {
                case "failed": return .red
                case "blocked": return .orange
                case "reverted": return .purple
                default: break
                }
            }
            if entry.checkpoint?.kind == .beforeRevert {
                return .orange
            }
            return programaAccentColor()
        }()
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.14)))
    }

    private static func formatTraceUsage(tokens: Int, durationMs: Int) -> String {
        let tokText: String
        if tokens >= 1_000_000 {
            tokText = String(format: "%.1fM tok", Double(tokens) / 1_000_000.0)
        } else if tokens >= 1_000 {
            tokText = String(format: "%.1fk tok", Double(tokens) / 1_000.0)
        } else {
            tokText = "\(tokens) tok"
        }
        let sec = Double(durationMs) / 1000.0
        let durText = sec >= 60
            ? String(format: "%.1fm", sec / 60.0)
            : String(format: "%.1fs", sec)
        return "\(tokText) · \(durText)"
    }

    // MARK: - Merge readiness

    private func mergeReadinessSection(_ readiness: ReviewMergeReadinessState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.pull")
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
                Button {
                    ExternalOpenPolicy.open(readiness.url)
                } label: {
                    Text(String(localized: "review.readiness.pullRequest", defaultValue: "PR #\(readiness.number)"))
                        .underline()
                }
                .buttonStyle(.plain)
                .safeHelp(String(localized: "review.readiness.open.help", defaultValue: "Open PR #\(readiness.number) in the browser"))
                if case .loaded(let loaded) = readiness.result {
                    Text(mergeReadinessStateLabel(loaded.state))
                        .foregroundColor(.secondary)
                    if loaded.isReadyToMerge {
                        Text(String(localized: "review.readiness.ready", defaultValue: "Ready to merge"))
                            .foregroundColor(.green)
                            .safeHelp(String(
                                localized: "review.readiness.ready.help",
                                defaultValue: "Checks pass, there are no merge conflicts, the review requirement is met, and no conversations are unresolved."
                            ))
                    }
                }
                Spacer()
                if panel.isRefreshingMergeReadiness {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button {
                        panel.refreshMergeReadiness()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .safeHelp(String(localized: "review.readiness.refresh.help", defaultValue: "Refresh merge status"))
                    .accessibilityLabel(String(localized: "review.readiness.refresh.help", defaultValue: "Refresh merge status"))
                }
            }
            .font(.system(size: 11, weight: .medium))

            switch readiness.result {
            case .loaded(let loaded) where loaded.state == .open || loaded.state == .draft:
                mergeReadinessChecksRow(loaded)
                mergeReadinessThreadsRow(loaded, number: readiness.number, url: readiness.url)
                if loaded.state == .open, let blocker = loaded.mergeBlocker {
                    mergeReadinessBlockerRow(blocker)
                }
            case .unavailable:
                Text(String(
                    localized: "review.readiness.unavailable",
                    defaultValue: "Couldn't load merge status. It needs the GitHub CLI (gh), signed in."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            case .loaded, nil:
                EmptyView()
            }
        }
    }

    private func mergeReadinessStateLabel(_ state: ReviewMergeReadiness.PullRequestState) -> String {
        switch state {
        case .open:
            return String(localized: "review.readiness.state.open", defaultValue: "Open")
        case .draft:
            return String(localized: "review.readiness.state.draft", defaultValue: "Draft")
        case .merged:
            return String(localized: "review.readiness.state.merged", defaultValue: "Merged")
        case .closed:
            return String(localized: "review.readiness.state.closed", defaultValue: "Closed")
        }
    }

    private func mergeReadinessChecksRow(_ readiness: ReviewMergeReadiness) -> some View {
        let failingCount = readiness.failingCheckNames.count
        let pendingCount = readiness.pendingCheckCount
        let pendingLabel = pendingCount == 1
            ? String(localized: "review.readiness.checks.onePending", defaultValue: "1 check pending")
            : String(localized: "review.readiness.checks.pending", defaultValue: "\(pendingCount) checks pending")
        let (icon, color, label): (String, Color, String) = {
            if failingCount > 0 {
                let names = ListFormatter.localizedString(byJoining: readiness.failingCheckNames)
                let failing = failingCount == 1
                    ? String(localized: "review.readiness.checks.oneFailing", defaultValue: "1 check failing: \(names)")
                    : String(localized: "review.readiness.checks.failing", defaultValue: "\(failingCount) checks failing: \(names)")
                return ("xmark.circle.fill", .red, pendingCount > 0 ? "\(failing) · \(pendingLabel)" : failing)
            }
            if pendingCount > 0 {
                return ("clock", .orange, pendingLabel)
            }
            if readiness.passingCheckCount > 0 {
                return ("checkmark.circle.fill", .green, String(localized: "review.readiness.checks.passing", defaultValue: "Checks passing"))
            }
            return ("minus.circle", .secondary, String(localized: "review.readiness.checks.none", defaultValue: "No checks"))
        }()
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .foregroundColor(color)
                .accessibilityHidden(true)
            Text(label)
                .lineLimit(2)
                .truncationMode(.tail)
        }
        .font(.system(size: 11))
    }

    @ViewBuilder
    private func mergeReadinessThreadsRow(_ readiness: ReviewMergeReadiness, number: Int, url: URL) -> some View {
        if let unresolved = readiness.unresolvedThreadCount {
            Button {
                ExternalOpenPolicy.open(url)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: unresolved == 0 ? "bubble.left" : "exclamationmark.bubble")
                        .foregroundColor(unresolved == 0 ? .secondary : .orange)
                        .accessibilityHidden(true)
                    Text(mergeReadinessThreadsLabel(unresolved))
                        .underline()
                }
                .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .safeHelp(String(localized: "review.readiness.open.help", defaultValue: "Open PR #\(number) in the browser"))
        } else {
            Text(String(localized: "review.readiness.threads.unavailable", defaultValue: "Couldn't load review conversations."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func mergeReadinessBlockerRow(_ blocker: ReviewMergeReadiness.MergeBlocker) -> some View {
        let label: String
        switch blocker {
        case .conflicts:
            label = String(localized: "review.readiness.blocker.conflicts", defaultValue: "Merge conflicts")
        case .changesRequested:
            label = String(localized: "review.readiness.blocker.changesRequested", defaultValue: "Changes requested")
        case .reviewRequired:
            label = String(localized: "review.readiness.blocker.reviewRequired", defaultValue: "Review required")
        }
        return HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundColor(.orange)
                .accessibilityHidden(true)
            Text(label)
        }
        .font(.system(size: 11))
    }

    private func mergeReadinessThreadsLabel(_ count: Int) -> String {
        switch count {
        case 0:
            return String(localized: "review.readiness.threads.none", defaultValue: "No unresolved conversations")
        case 1:
            return String(localized: "review.readiness.threads.one", defaultValue: "1 unresolved conversation")
        default:
            return String(localized: "review.readiness.threads.many", defaultValue: "\(count) unresolved conversations")
        }
    }

    // MARK: - Empty / error states

    private var emptyStateView: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 28))
                .foregroundColor(.secondary)
            Text(String(localized: "review.empty.title", defaultValue: "No changes to review"))
                .font(.headline)
            Text(String(localized: "review.empty.message", defaultValue: "The reviewed surface's worktree has no diffable changes right now."))
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    private func errorBanner(for error: ReviewDiffError) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 24))
                .foregroundColor(.orange)
            Text(errorTitle(for: error))
                .font(.headline)
            if let detail = errorDetail(for: error) {
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func errorTitle(for error: ReviewDiffError) -> String {
        switch error {
        case .notGitRepository:
            return String(localized: "review.error.notGitRepository.title", defaultValue: "Not a git repository")
        case .unknownBaseBranch:
            return String(localized: "review.error.unknownBaseBranch.title", defaultValue: "Unknown base branch")
        case .commandFailed:
            return String(localized: "review.error.commandFailed.title", defaultValue: "Couldn't read the diff")
        }
    }

    private func errorDetail(for error: ReviewDiffError) -> String? {
        switch error {
        case .notGitRepository:
            return String(localized: "review.error.notGitRepository.message", defaultValue: "This surface's working directory isn't inside a git worktree.")
        case .unknownBaseBranch(let branch):
            return String(localized: "review.error.unknownBaseBranch.message", defaultValue: "Couldn't resolve '\(branch)', 'main', or 'master'.")
        case .commandFailed(let detail):
            return String(localized: "review.error.commandFailed.message", defaultValue: "A git command failed: \(detail)")
        }
    }

    // MARK: - Flattened review rows

    private var reviewRows: [ReviewPanelRow] {
        let composerTopology = composer.map {
            ReviewPanelComposerTopology(
                filePath: $0.filePath,
                anchorLine: $0.anchorLine,
                startLine: $0.startLine,
                endLine: $0.endLine,
                text: $0.text
            )
        }
        return rowPlanner.rows(
            panelID: panel.id,
            filesRevision: panel.filesRevision,
            collapsedFilePaths: collapsedFilePaths,
            composer: composerTopology,
            files: panel.files
        )
    }

    @ViewBuilder
    private func reviewRow(_ row: ReviewPanelRow) -> some View {
        switch row {
        case .fileHeader(_, let file):
            fileHeader(file)
        case .notDiffable(_, let reason):
            notDiffableRow(reason)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        case .hunkHeader(_, _, let header):
            hunkHeader(header)
        case .line(_, _, _, let row, let filePath):
            lineRow(row, filePath: filePath)
        case .composer:
            if let composer {
                inlineComposer(composer)
            }
        case .fileSpacing(_):
            Color.clear
                .frame(height: 4)
                .accessibilityHidden(true)
        }
    }

    private func fileHeader(_ file: ReviewFileDiff) -> some View {
        Button {
            if collapsedFilePaths.contains(file.id) {
                collapsedFilePaths.remove(file.id)
            } else {
                collapsedFilePaths.insert(file.id)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: collapsedFilePaths.contains(file.id) ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.secondary)
                statusBadge(file.status)
                Text(file.displayPath)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Color.primary.opacity(0.04))
    }

    private func statusBadge(_ status: ReviewFileDiffStatus) -> some View {
        let (label, color): (String, Color) = {
            switch status {
            case .added:
                return (String(localized: "review.status.added", defaultValue: "A"), .green)
            case .modified:
                return (String(localized: "review.status.modified", defaultValue: "M"), .yellow)
            case .deleted:
                return (String(localized: "review.status.deleted", defaultValue: "D"), .red)
            case .renamed:
                return (String(localized: "review.status.renamed", defaultValue: "R"), .blue)
            }
        }()
        return Text(label)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundColor(color)
            .frame(width: 14)
    }

    private func notDiffableRow(_ reason: ReviewNotDiffableReason) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.questionmark")
                .foregroundColor(.secondary)
            Text(reason.label)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Hunks / lines

    private func hunkHeader(_ header: String) -> some View {
        Text(header)
            .font(.system(size: 10, design: .monospaced))
            .foregroundColor(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.02))
    }

    private func lineRow(_ row: ReviewPanelAnnotatedLine, filePath: String) -> some View {
        Button {
            handleLineTap(filePath: filePath, anchorLine: row.anchorLine)
        } label: {
            lineRowLabel(row)
        }
        .buttonStyle(.plain)
    }

    private func lineRowLabel(_ row: ReviewPanelAnnotatedLine) -> some View {
        HStack(spacing: 0) {
            Text(row.line.oldLineNumber.map(String.init) ?? "")
                .frame(width: 36, alignment: .trailing)
                .foregroundColor(.secondary)
            Text(row.line.newLineNumber.map(String.init) ?? "")
                .frame(width: 36, alignment: .trailing)
                .foregroundColor(.secondary)
                .padding(.trailing, 8)
            Text(row.line.text.isEmpty ? " " : row.line.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.vertical, 1)
        .padding(.horizontal, 4)
        .background(backgroundColor(for: row.line.kind))
        .contentShape(Rectangle())
    }

    private func backgroundColor(for kind: ReviewDiffLineKind) -> Color {
        switch kind {
        case .addition:
            return Color.green.opacity(0.14)
        case .deletion:
            return Color.red.opacity(0.14)
        case .context:
            return Color.clear
        }
    }

    private func handleLineTap(filePath: String, anchorLine: Int) {
        let isShiftHeld = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
        if isShiftHeld,
           var existing = composer,
           existing.filePath == filePath {
            existing.startLine = min(existing.anchorLine, anchorLine)
            existing.endLine = max(existing.anchorLine, anchorLine)
            composer = existing
        } else {
            composer = InlineComposerState(filePath: filePath, anchorLine: anchorLine, startLine: anchorLine, endLine: anchorLine)
        }
    }

    private func inlineComposer(_ state: InlineComposerState) -> some View {
        HStack(spacing: 6) {
            TextField(
                String(localized: "review.composer.placeholder", defaultValue: "Add a comment…"),
                text: Binding(
                    get: { composer?.text ?? state.text },
                    set: { newValue in
                        var updated = composer ?? state
                        updated.text = newValue
                        composer = updated
                    }
                )
            )
            .textFieldStyle(.plain)
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(Color.primary.opacity(0.06))
            .cornerRadius(4)
            .focused($isComposerFocused)
            .onChange(of: isComposerFocused) { _, focused in
                // The workspace's terminal-focus safety nets reclaim keystrokes for the
                // focused terminal, so the panel has to own focus while the composer does.
                if focused, !isFocused { onRequestPanelFocus() }
            }
            .onSubmit { commitComposer() }

            Button(String(localized: "review.composer.add", defaultValue: "Add")) {
                commitComposer()
            }
            .disabled(state.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            Button(String(localized: "review.composer.cancel", defaultValue: "Cancel")) {
                composer = nil
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
    }

    private func commitComposer() {
        guard let state = composer else { return }
        let trimmedText = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return }
        do {
            try panel.addComment(filePath: state.filePath, startLine: state.startLine, endLine: state.endLine, text: trimmedText)
            composer = nil
        } catch {
            commentAdmissionError = error.localizedDescription
        }
    }

    // MARK: - Pending comments

    private var pendingCommentsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(String(localized: "review.pendingComments.title", defaultValue: "Pending comments (\(panel.comments.count))"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)

            ForEach(panel.comments) { comment in
                pendingCommentRow(comment)
            }

            Button {
                sendComments()
            } label: {
                Text(String(localized: "review.sendToAgent.button", defaultValue: "Send to agent"))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            if let failure = panel.commentDeliveryFailure {
                Text(deliveryFailureMessage(failure))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(panel.serializedPendingComments(), forType: .string)
            } label: {
                Text(String(localized: "review.comments.copy", defaultValue: "Copy comments"))
                    .frame(minWidth: 44, minHeight: 44)
            }
        }
    }

    private func pendingCommentRow(_ comment: ReviewComment) -> some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("\(comment.filePath):\(comment.startLine == comment.endLine ? "\(comment.startLine)" : "\(comment.startLine)-\(comment.endLine)")")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                    if comment.isStale {
                        Text(String(localized: "review.comment.stale", defaultValue: "line numbers may have shifted"))
                            .font(.system(size: 9))
                            .foregroundColor(.orange)
                    }
                }
                Text(comment.text)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
            Button {
                panel.removeComment(id: comment.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: ChromeScale.closeIconSize, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: ChromeScale.minimumHitTarget, height: ChromeScale.minimumHitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .safeHelp(String(localized: "review.comment.remove.help", defaultValue: "Remove comment"))
            .accessibilityLabel(String(localized: "review.comment.remove.help", defaultValue: "Remove comment"))
        }
        .padding(6)
        .background(Color.primary.opacity(0.04))
        .cornerRadius(4)
    }

    private func sendComments() {
        panel.sendPendingComments()
    }

    private func deliveryFailureMessage(_ failure: ReviewCommentDeliveryFailure) -> String {
        switch failure {
        case .sourceUnavailable:
            return String(localized: "review.delivery.unavailable", defaultValue: "The source terminal is unavailable. Your comments are saved here; retry when it is ready or copy them.")
        case .awaitingApproval:
            return String(localized: "review.delivery.awaitingApproval", defaultValue: "The agent is waiting on an approval prompt. Answer it in its pane, then send again. Your comments are saved here.")
        }
    }
}
