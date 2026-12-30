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

enum ReviewDiffLayoutMode: String, CaseIterable {
    case unified
    case split
}

struct ReviewPanelSplitPair: Identifiable, Equatable {
    let id: Int
    let left: ReviewPanelAnnotatedLine?
    let right: ReviewPanelAnnotatedLine?
    let leftAttributed: AttributedString?
    let rightAttributed: AttributedString?

    /// The new-file anchor line a comment attached to this split row addresses.
    var anchorLine: Int {
        right?.anchorLine ?? left?.anchorLine ?? 0
    }
}

enum ReviewPanelSplitRowID: Hashable {
    case fileHeader(ReviewPanelFileKey)
    case notDiffable(ReviewPanelFileKey)
    case hunkHeader(ReviewPanelFileKey, Int)
    case pair(ReviewPanelFileKey, Int, Int)
    case composer(ReviewPanelFileKey, Int, Int)
    case fileSpacing(ReviewPanelFileKey)
}

enum ReviewPanelSplitRow: Identifiable, Equatable {
    case fileHeader(key: ReviewPanelFileKey, file: ReviewFileDiff)
    case notDiffable(key: ReviewPanelFileKey, reason: ReviewNotDiffableReason)
    case hunkHeader(key: ReviewPanelFileKey, hunkIndex: Int, header: String)
    case pair(
        key: ReviewPanelFileKey,
        hunkIndex: Int,
        pairIndex: Int,
        pair: ReviewPanelSplitPair,
        filePath: String
    )
    case composer(key: ReviewPanelFileKey, hunkIndex: Int, pairIndex: Int)
    case fileSpacing(key: ReviewPanelFileKey)

    var id: ReviewPanelSplitRowID {
        switch self {
        case .fileHeader(let key, _):
            return .fileHeader(key)
        case .notDiffable(let key, _):
            return .notDiffable(key)
        case .hunkHeader(let key, let hunkIndex, _):
            return .hunkHeader(key, hunkIndex)
        case .pair(let key, let hunkIndex, let pairIndex, _, _):
            return .pair(key, hunkIndex, pairIndex)
        case .composer(let key, let hunkIndex, let pairIndex):
            return .composer(key, hunkIndex, pairIndex)
        case .fileSpacing(let key):
            return .fileSpacing(key)
        }
    }
}

enum InlineEditorState: Equatable {
    struct EditingSession: Equatable {
        let path: String
        let originalContents: String
        var draftContents: String
        let token: String

        var isDirty: Bool {
            draftContents != originalContents
        }
    }

    case idle
    case loading(path: String, requestID: UUID)
    case loadFailed(path: String, error: ReviewFileEditError)
    case editing(EditingSession)
    case saving(EditingSession)
    case saveFailed(EditingSession, error: ReviewFileEditError)

    var isPresented: Bool {
        if case .idle = self { return false }
        return true
    }

    var path: String? {
        switch self {
        case .idle:
            return nil
        case .loading(let path, _), .loadFailed(let path, _):
            return path
        case .editing(let session), .saving(let session), .saveFailed(let session, _):
            return session.path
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

    private struct HighlightCacheKey: Equatable {
        let panelID: UUID
        let filesRevision: UInt64
    }

    private struct HunkCacheKey: Hashable {
        let fileKey: ReviewPanelFileKey
        let hunkIndex: Int
    }

    private struct CachedHunkContent {
        let unifiedAttributed: [AttributedString]
        let splitPairs: [ReviewPanelSplitPair]
    }

    private enum HunkHighlight {
        case pending(ReviewHunk, NativeCodeLanguage)
        case ready(CachedHunkContent)
    }

    private var key: CacheKey?
    private var cachedRows: [ReviewPanelRow] = []
    private(set) var rebuildCount = 0

    private var splitKey: CacheKey?
    private var cachedSplitRows: [ReviewPanelSplitRow] = []
    private(set) var splitRebuildCount = 0

    private var highlightCacheKey: HighlightCacheKey?
    private var cachedHunks: [HunkCacheKey: HunkHighlight] = [:]
    private(set) var highlightBuildCount = 0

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

    func splitRows(
        panelID: UUID,
        filesRevision: UInt64,
        collapsedFilePaths: Set<String>,
        composer: ReviewPanelComposerTopology?,
        files: [ReviewFileDiff]
    ) -> [ReviewPanelSplitRow] {
        let nextKey = CacheKey(
            panelID: panelID,
            filesRevision: filesRevision,
            collapsedFilePaths: collapsedFilePaths,
            composerPlacement: composer.map {
                ComposerPlacement(filePath: $0.filePath, endLine: $0.endLine)
            }
        )
        guard splitKey != nextKey else { return cachedSplitRows }

        ensureHighlightCache(panelID: panelID, filesRevision: filesRevision, files: files)

        var rows: [ReviewPanelSplitRow] = []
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
                    let cacheKey = HunkCacheKey(fileKey: fileKey, hunkIndex: hunkIndex)
                    let pairs = highlightedHunk(cacheKey)?.splitPairs ?? []
                    let composerPairIndex = targetComposerPairIndex(
                        in: pairs,
                        fileID: file.id,
                        placement: nextKey.composerPlacement
                    )
                    for (pairIndex, pair) in pairs.enumerated() {
                        rows.append(
                            .pair(
                                key: fileKey,
                                hunkIndex: hunkIndex,
                                pairIndex: pairIndex,
                                pair: pair,
                                filePath: file.id
                            )
                        )
                        if composerPairIndex == pairIndex {
                            rows.append(.composer(key: fileKey, hunkIndex: hunkIndex, pairIndex: pairIndex))
                        }
                    }
                }
            }

            rows.append(.fileSpacing(key: fileKey))
        }

        splitKey = nextKey
        cachedSplitRows = rows
        splitRebuildCount += 1
        return rows
    }

    func highlightedLine(
        panelID: UUID,
        filesRevision: UInt64,
        files: [ReviewFileDiff],
        fileKey: ReviewPanelFileKey,
        hunkIndex: Int,
        lineIndex: Int
    ) -> AttributedString? {
        ensureHighlightCache(panelID: panelID, filesRevision: filesRevision, files: files)
        guard let hunk = highlightedHunk(HunkCacheKey(fileKey: fileKey, hunkIndex: hunkIndex)),
              lineIndex >= 0,
              lineIndex < hunk.unifiedAttributed.count else {
            return nil
        }
        return hunk.unifiedAttributed[lineIndex]
    }

    private func targetComposerPairIndex(
        in pairs: [ReviewPanelSplitPair],
        fileID: String,
        placement: ComposerPlacement?
    ) -> Int? {
        guard let placement, placement.filePath == fileID else { return nil }
        if let exact = pairs.firstIndex(where: { $0.right?.line.newLineNumber == placement.endLine }) {
            return exact
        }
        return pairs.lastIndex(where: { $0.anchorLine == placement.endLine })
    }

    private func ensureHighlightCache(
        panelID: UUID,
        filesRevision: UInt64,
        files: [ReviewFileDiff]
    ) {
        let nextKey = HighlightCacheKey(panelID: panelID, filesRevision: filesRevision)
        guard highlightCacheKey != nextKey else { return }

        var nextHunks: [HunkCacheKey: HunkHighlight] = [:]
        var fileOccurrences: [String: Int] = [:]

        for file in files {
            let occurrence = fileOccurrences[file.id, default: 0]
            fileOccurrences[file.id] = occurrence + 1
            let fileKey = ReviewPanelFileKey(path: file.id, occurrence: occurrence)
            guard file.notDiffableReason == nil else { continue }
            let language = NativeCodeLanguage.detect(filePath: file.displayPath)
            for (hunkIndex, hunk) in file.hunks.enumerated() {
                nextHunks[HunkCacheKey(fileKey: fileKey, hunkIndex: hunkIndex)] = .pending(hunk, language)
            }
        }

        highlightCacheKey = nextKey
        cachedHunks = nextHunks
        highlightBuildCount += 1
    }

    // Keep paired additions and deletions together for word diffs. Both layouts share the result.
    private func highlightedHunk(_ key: HunkCacheKey) -> CachedHunkContent? {
        guard let entry = cachedHunks[key] else { return nil }
        switch entry {
        case .ready(let content):
            return content
        case .pending(let hunk, let language):
            let content = buildHunkContent(hunk: hunk, language: language)
            cachedHunks[key] = .ready(content)
            return content
        }
    }

    private func buildHunkContent(
        hunk: ReviewHunk,
        language: NativeCodeLanguage
    ) -> CachedHunkContent {
        let annotated = annotatedRows(for: hunk)
        var unifiedAttributed = Array(repeating: AttributedString(), count: annotated.count)
        var splitPairs: [ReviewPanelSplitPair] = []
        splitPairs.reserveCapacity(annotated.count)

        var index = 0
        while index < annotated.count {
            let current = annotated[index]
            switch current.line.kind {
            case .context:
                let attributed = NativeCodeHighlighter.highlight(
                    current.line.text,
                    language: language,
                    diffKind: .context
                )
                unifiedAttributed[index] = attributed
                splitPairs.append(
                    ReviewPanelSplitPair(
                        id: splitPairs.count,
                        left: current,
                        right: current,
                        leftAttributed: attributed,
                        rightAttributed: attributed
                    )
                )
                index += 1

            case .deletion:
                let delStart = index
                while index < annotated.count, annotated[index].line.kind == .deletion {
                    index += 1
                }
                let delEnd = index
                let addStart = index
                while index < annotated.count, annotated[index].line.kind == .addition {
                    index += 1
                }
                let addEnd = index

                let delCount = delEnd - delStart
                let addCount = addEnd - addStart
                let pairCount = max(delCount, addCount)

                for offset in 0..<pairCount {
                    let delIdx = offset < delCount ? delStart + offset : nil
                    let addIdx = offset < addCount ? addStart + offset : nil

                    switch (delIdx, addIdx) {
                    case let (d?, a?):
                        let delRow = annotated[d]
                        let addRow = annotated[a]
                        let wordDiff = NativeWordDiff.changedRanges(
                            old: delRow.line.text,
                            new: addRow.line.text
                        )
                        let delAttr = NativeCodeHighlighter.highlight(
                            delRow.line.text,
                            language: language,
                            wordDiffRanges: wordDiff.oldRanges,
                            diffKind: .deletion
                        )
                        let addAttr = NativeCodeHighlighter.highlight(
                            addRow.line.text,
                            language: language,
                            wordDiffRanges: wordDiff.newRanges,
                            diffKind: .addition
                        )
                        unifiedAttributed[d] = delAttr
                        unifiedAttributed[a] = addAttr
                        splitPairs.append(
                            ReviewPanelSplitPair(
                                id: splitPairs.count,
                                left: delRow,
                                right: addRow,
                                leftAttributed: delAttr,
                                rightAttributed: addAttr
                            )
                        )
                    case let (d?, nil):
                        let delRow = annotated[d]
                        let delAttr = NativeCodeHighlighter.highlight(
                            delRow.line.text,
                            language: language,
                            diffKind: .deletion
                        )
                        unifiedAttributed[d] = delAttr
                        splitPairs.append(
                            ReviewPanelSplitPair(
                                id: splitPairs.count,
                                left: delRow,
                                right: nil,
                                leftAttributed: delAttr,
                                rightAttributed: nil
                            )
                        )
                    case let (nil, a?):
                        let addRow = annotated[a]
                        let addAttr = NativeCodeHighlighter.highlight(
                            addRow.line.text,
                            language: language,
                            diffKind: .addition
                        )
                        unifiedAttributed[a] = addAttr
                        splitPairs.append(
                            ReviewPanelSplitPair(
                                id: splitPairs.count,
                                left: nil,
                                right: addRow,
                                leftAttributed: nil,
                                rightAttributed: addAttr
                            )
                        )
                    case (nil, nil):
                        break
                    }
                }

            case .addition:
                let attributed = NativeCodeHighlighter.highlight(
                    current.line.text,
                    language: language,
                    diffKind: .addition
                )
                unifiedAttributed[index] = attributed
                splitPairs.append(
                    ReviewPanelSplitPair(
                        id: splitPairs.count,
                        left: nil,
                        right: current,
                        leftAttributed: nil,
                        rightAttributed: attributed
                    )
                )
                index += 1
            }
        }

        return CachedHunkContent(unifiedAttributed: unifiedAttributed, splitPairs: splitPairs)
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
    /// Shown in place of the file's hunks in the Review panel.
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
/// `MarkdownPanelView.swift`'s structure (focus-flash overlay, read-only content).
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
    @State private var layoutMode: ReviewDiffLayoutMode = .unified
    @State private var inlineEditorState: InlineEditorState = .idle
    @State private var isConfirmingCheckpointRevert = false
    @State private var isShowingTurnTimeline = false
    @State private var pendingTimelineRevertCheckpoint: ReviewCheckpoint?
    @FocusState private var isComposerFocused: Bool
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
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let root = panel.repositoryRoot, panel.lastError == nil, !panel.isRefreshing {
                        ReviewHistoryView(panel: panel, root: root)
                            .id("\(panel.workspaceId):\(panel.sourceSurfaceId):\(panel.filesRevision):\(root)")
                        Divider()
                    }
                    if let lastError = panel.lastError {
                        errorBanner(for: lastError)
                            .padding(16)
                    } else if panel.files.isEmpty {
                        emptyStateView
                            .padding(24)
                    } else if layoutMode == .split {
                        ForEach(reviewSplitRows) { row in
                            reviewSplitRow(row)
                        }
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
        .sheet(isPresented: Binding(
            get: { inlineEditorState.isPresented },
            set: { if !$0 { inlineEditorState = .idle } }
        )) {
            ReviewInlineFileEditorSheet(
                state: $inlineEditorState,
                onReload: { path in openInlineEditor(path: path) },
                onSave: { saveInlineEditor() },
                onCancel: { inlineEditorState = .idle }
            )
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
            Picker(
                String(localized: "review.layout.label", defaultValue: "Diff layout"),
                selection: $layoutMode
            ) {
                Text(String(localized: "review.layout.unified", defaultValue: "Unified"))
                    .tag(ReviewDiffLayoutMode.unified)
                Text(String(localized: "review.layout.split", defaultValue: "Split"))
                    .tag(ReviewDiffLayoutMode.split)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .safeHelp(String(localized: "review.layout.help", defaultValue: "Switch between unified and side-by-side diff"))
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

            let inspectorScope = panel.inspectorScope
            RunInspector(scope: inspectorScope)
                .id(inspectorScope)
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
            if !readiness.hasCheckRollup {
                return ("questionmark.circle", .secondary, String(localized: "review.readiness.checks.unknown", defaultValue: "CI status unknown"))
            }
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

    private var composerTopology: ReviewPanelComposerTopology? {
        composer.map {
            ReviewPanelComposerTopology(
                filePath: $0.filePath,
                anchorLine: $0.anchorLine,
                startLine: $0.startLine,
                endLine: $0.endLine,
                text: $0.text
            )
        }
    }

    private var reviewRows: [ReviewPanelRow] {
        rowPlanner.rows(
            panelID: panel.id,
            filesRevision: panel.filesRevision,
            collapsedFilePaths: collapsedFilePaths,
            composer: composerTopology,
            files: panel.files
        )
    }

    private var reviewSplitRows: [ReviewPanelSplitRow] {
        rowPlanner.splitRows(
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
        case .line(let fileKey, let hunkIndex, let lineIndex, let row, let filePath):
            let attributed = rowPlanner.highlightedLine(
                panelID: panel.id,
                filesRevision: panel.filesRevision,
                files: panel.files,
                fileKey: fileKey,
                hunkIndex: hunkIndex,
                lineIndex: lineIndex
            )
            lineRow(row, attributed: attributed, filePath: filePath)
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

    @ViewBuilder
    private func reviewSplitRow(_ row: ReviewPanelSplitRow) -> some View {
        switch row {
        case .fileHeader(_, let file):
            fileHeader(file)
        case .notDiffable(_, let reason):
            notDiffableRow(reason)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        case .hunkHeader(_, _, let header):
            hunkHeader(header)
        case .pair(_, _, _, let pair, let filePath):
            splitPairRow(pair, filePath: filePath)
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
        HStack(spacing: 6) {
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
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if ReviewPanel.canEditInline(file, mode: panel.mode), let editablePath = file.newPath {
                Button {
                    openInlineEditor(path: editablePath)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "pencil")
                            .font(.system(size: 10, weight: .medium))
                        Text(String(localized: "review.file.edit", defaultValue: "Edit"))
                            .font(.system(size: 11))
                    }
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.primary.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)
                .safeHelp(String(localized: "review.file.edit.help", defaultValue: "Edit this file here"))
                .accessibilityLabel(String(localized: "review.file.edit.help", defaultValue: "Edit this file here"))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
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

    private func lineRow(
        _ row: ReviewPanelAnnotatedLine,
        attributed: AttributedString?,
        filePath: String
    ) -> some View {
        let isSelected = isLineSelectedForComment(filePath: filePath, anchorLine: row.anchorLine)
        return Button {
            handleLineTap(filePath: filePath, anchorLine: row.anchorLine)
        } label: {
            lineRowLabel(row, attributed: attributed, isSelected: isSelected)
        }
        .buttonStyle(.plain)
    }

    private func lineRowLabel(
        _ row: ReviewPanelAnnotatedLine,
        attributed: AttributedString?,
        isSelected: Bool
    ) -> some View {
        HStack(spacing: 0) {
            Text(row.line.oldLineNumber.map(String.init) ?? "")
                .frame(width: 36, alignment: .trailing)
                .foregroundColor(.secondary)
            Text(row.line.newLineNumber.map(String.init) ?? "")
                .frame(width: 36, alignment: .trailing)
                .foregroundColor(.secondary)
                .padding(.trailing, 4)
            diffSignMarker(for: row.line.kind)
            highlightedCodeText(text: row.line.text, attributed: attributed)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.vertical, 1)
        .padding(.horizontal, 4)
        .background(backgroundColor(for: row.line.kind))
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle()
                    .fill(programaAccentColor())
                    .frame(width: 2)
            }
        }
        .contentShape(Rectangle())
    }

    private func splitPairRow(_ pair: ReviewPanelSplitPair, filePath: String) -> some View {
        let isSelected = isLineSelectedForComment(filePath: filePath, anchorLine: pair.anchorLine)
        return HStack(spacing: 0) {
            splitSideCell(
                annotated: pair.left,
                attributed: pair.leftAttributed,
                isLeftSide: true,
                filePath: filePath,
                fallbackAnchor: pair.anchorLine,
                isSelected: isSelected
            )
            .frame(maxWidth: .infinity, alignment: .leading)

            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
                .accessibilityHidden(true)

            splitSideCell(
                annotated: pair.right,
                attributed: pair.rightAttributed,
                isLeftSide: false,
                filePath: filePath,
                fallbackAnchor: pair.anchorLine,
                isSelected: false
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func splitSideCell(
        annotated: ReviewPanelAnnotatedLine?,
        attributed: AttributedString?,
        isLeftSide: Bool,
        filePath: String,
        fallbackAnchor: Int,
        isSelected: Bool
    ) -> some View {
        let anchor = annotated?.anchorLine ?? fallbackAnchor
        return Button {
            handleLineTap(filePath: filePath, anchorLine: anchor)
        } label: {
            HStack(spacing: 0) {
                if let annotated {
                    let lineNumber = isLeftSide ? annotated.line.oldLineNumber : annotated.line.newLineNumber
                    Text(lineNumber.map(String.init) ?? "")
                        .frame(width: 36, alignment: .trailing)
                        .foregroundColor(.secondary)
                        .padding(.trailing, 4)
                    diffSignMarker(for: annotated.line.kind)
                    highlightedCodeText(text: annotated.line.text, attributed: attributed)
                } else {
                    Text("")
                        .frame(width: 36, alignment: .trailing)
                        .padding(.trailing, 4)
                    Text(" ")
                        .frame(width: 12)
                    Text(" ")
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 11, design: .monospaced))
            .padding(.vertical, 1)
            .padding(.horizontal, 4)
            .background(
                annotated.map { backgroundColor(for: $0.line.kind) }
                    ?? Color.primary.opacity(0.03)
            )
            .overlay(alignment: .leading) {
                if isSelected {
                    Rectangle()
                        .fill(programaAccentColor())
                        .frame(width: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func highlightedCodeText(text: String, attributed: AttributedString?) -> some View {
        if text.isEmpty {
            Text(" ")
                .lineLimit(1)
                .truncationMode(.tail)
        } else if let attributed {
            Text(attributed)
                .lineLimit(1)
                .truncationMode(.tail)
        } else {
            Text(verbatim: text)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func diffSignMarker(for kind: ReviewDiffLineKind) -> some View {
        let (symbol, color): (String, Color) = {
            switch kind {
            case .addition: return ("+", .green)
            case .deletion: return ("-", .red)
            case .context: return (" ", .clear)
            }
        }()
        return Text(verbatim: symbol)
            .foregroundColor(color)
            .frame(width: 12, alignment: .center)
            .accessibilityHidden(true)
    }

    private func isLineSelectedForComment(filePath: String, anchorLine: Int) -> Bool {
        guard let composer, composer.filePath == filePath else { return false }
        return composer.startLine <= anchorLine && anchorLine <= composer.endLine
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

    // MARK: - Inline file editing

    private func openInlineEditor(path: String) {
        let requestID = UUID()
        inlineEditorState = .loading(path: path, requestID: requestID)
        panel.loadEditableFile(path: path) { result in
            guard case .loading(let currentPath, let currentRequestID) = inlineEditorState,
                  currentPath == path,
                  currentRequestID == requestID else {
                return
            }
            switch result {
            case .success(let editable):
                inlineEditorState = .editing(
                    InlineEditorState.EditingSession(
                        path: path,
                        originalContents: editable.newContents,
                        draftContents: editable.newContents,
                        token: editable.token
                    )
                )
            case .failure(let error):
                inlineEditorState = .loadFailed(path: path, error: error)
            }
        }
    }

    private func saveInlineEditor() {
        let session: InlineEditorState.EditingSession
        switch inlineEditorState {
        case .editing(let active), .saveFailed(let active, _):
            session = active
        case .idle, .loading, .loadFailed, .saving:
            return
        }
        inlineEditorState = .saving(session)
        panel.saveEditedFile(path: session.path, contents: session.draftContents, token: session.token) { result in
            guard case .saving(let currentSession) = inlineEditorState,
                  currentSession == session else {
                return
            }
            switch result {
            case .success:
                inlineEditorState = .idle
            case .failure(let error):
                inlineEditorState = .saveFailed(session, error: error)
            }
        }
    }

    private func deliveryFailureMessage(_ failure: ReviewCommentDeliveryFailure) -> String {
        switch failure {
        case .worktreeChanged:
            return String(localized: "review.delivery.worktreeChanged", defaultValue: "Return the terminal to the reviewed worktree before sending. Your comments are saved here.")
        case .sourceUnavailable:
            return String(localized: "review.delivery.unavailable", defaultValue: "The source terminal is unavailable. Your comments are saved here; retry when it is ready or copy them.")
        case .awaitingApproval:
            return String(localized: "review.delivery.awaitingApproval", defaultValue: "The agent is waiting on an approval prompt. Answer it in its pane, then send again. Your comments are saved here.")
        }
    }
}

private struct ReviewInlineFileEditorSheet: View {
    @Binding var state: InlineEditorState
    let onReload: (String) -> Void
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sheetHeader
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            Divider()
            sheetContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 640, minHeight: 460)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var sheetHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text")
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            Text(verbatim: state.path ?? "")
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            if let session = activeSession, session.isDirty {
                Text(String(localized: "review.file.edit.dirty", defaultValue: "Modified"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.16)))
            }
            Spacer()
            if case .saving = state {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(String(localized: "review.file.edit.saving", defaultValue: "Saving…"))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }
            Button(String(localized: "review.file.cancel", defaultValue: "Cancel")) {
                onCancel()
            }
            .keyboardShortcut(.cancelAction)
            .safeHelp(String(localized: "review.file.cancel.help", defaultValue: "Discard your changes"))
            .disabled(isSaving)

            if let session = activeSession {
                Button(String(localized: "review.file.save", defaultValue: "Save")) {
                    onSave()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s", modifiers: .command)
                .safeHelp(String(localized: "review.file.save.help", defaultValue: "Save your changes to the file (⌘S)"))
                .disabled(isSaving || !session.isDirty)
            }
        }
    }

    @ViewBuilder
    private var sheetContent: some View {
        switch state {
        case .idle:
            EmptyView()
        case .loading:
            VStack(spacing: 10) {
                ProgressView()
                Text(String(localized: "review.file.edit.loading", defaultValue: "Loading file…"))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loadFailed(let path, let error):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 24))
                    .foregroundColor(.orange)
                    .accessibilityHidden(true)
                Text(error.message)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Button(String(localized: "review.file.edit.retry", defaultValue: "Retry")) {
                    onReload(path)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .editing(let session):
            editorArea(session: session, error: nil, isEditable: true)
        case .saving(let session):
            editorArea(session: session, error: nil, isEditable: false)
        case .saveFailed(let session, let error):
            editorArea(session: session, error: error, isEditable: true)
        }
    }

    private func editorArea(
        session: InlineEditorState.EditingSession,
        error: ReviewFileEditError?,
        isEditable: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .accessibilityHidden(true)
                    Text(error.message)
                        .font(.system(size: 11))
                        .foregroundColor(.primary)
                        .lineLimit(3)
                    Spacer()
                    if error == .changedOnDisk {
                        Button(String(localized: "review.file.edit.reload", defaultValue: "Reload")) {
                            onReload(session.path)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.12))
                Divider()
            }

            NativeCodeTextView(
                text: Binding(
                    get: { activeSession?.draftContents ?? session.draftContents },
                    set: { newValue in
                        switch state {
                        case .editing(var current):
                            current.draftContents = newValue
                            state = .editing(current)
                        case .saveFailed(var current, let currentError):
                            current.draftContents = newValue
                            state = .saveFailed(current, error: currentError)
                        case .idle, .loading, .loadFailed, .saving:
                            break
                        }
                    }
                ),
                isEditable: isEditable
            )
        }
    }

    private var activeSession: InlineEditorState.EditingSession? {
        switch state {
        case .editing(let session), .saving(let session), .saveFailed(let session, _):
            return session
        case .idle, .loading, .loadFailed:
            return nil
        }
    }

    private var isSaving: Bool {
        if case .saving = state { return true }
        return false
    }
}

private struct NativeCodeTextView: NSViewRepresentable {
    @Binding var text: String
    let isEditable: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        let textView = NSTextView()
        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = true
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = context.coordinator
        textView.string = text
        textView.isEditable = isEditable

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.isEditable != isEditable {
            textView.isEditable = isEditable
        }
        if textView.string != text {
            let selectedRanges = textView.selectedRanges
            let utf16Length = (text as NSString).length
            let clampedRanges = selectedRanges.map { value -> NSValue in
                let range = value.rangeValue
                let location = min(range.location, utf16Length)
                let length = min(range.length, utf16Length - location)
                return NSValue(range: NSRange(location: location, length: length))
            }
            context.coordinator.isUpdatingFromSwiftUI = true
            textView.string = text
            if !clampedRanges.isEmpty {
                textView.selectedRanges = clampedRanges
            }
            context.coordinator.isUpdatingFromSwiftUI = false
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var isUpdatingFromSwiftUI = false

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard !isUpdatingFromSwiftUI,
                  let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
        }
    }
}
