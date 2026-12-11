import CoreGraphics
import Foundation

/// Categorizes notable scrollback events surfaced as minimap/navigation landmarks.
enum ScrollbackLandmarkKind: Equatable, Sendable {
    case userPrompt
    case commandFinished(exitCode: Int32?, durationSeconds: TimeInterval?)
    case agentWorking
    case agentWaitingForHuman
    case agentDone
    case agentFailed
    case newSince

    var isFailure: Bool {
        switch self {
        case .agentFailed:
            return true
        case .commandFinished(let exitCode, _):
            guard let exitCode else { return false }
            return exitCode != 0
        case .userPrompt, .agentWorking, .agentWaitingForHuman, .agentDone, .newSince:
            return false
        }
    }

    var isAttention: Bool {
        switch self {
        case .agentWaitingForHuman:
            return true
        case .userPrompt, .commandFinished, .agentWorking, .agentDone, .agentFailed, .newSince:
            return isFailure
        }
    }

    /// Shared visual and hit-testing priority (higher wins when ticks share a row).
    var displayPriority: Int {
        switch self {
        case .newSince:
            return 4
        case .agentWaitingForHuman, .agentFailed:
            return 3
        case .commandFinished:
            return isFailure ? 3 : 1
        case .agentDone:
            return 2
        case .userPrompt, .agentWorking:
            return 1
        }
    }
}

/// A single annotated point in a terminal's scrollback buffer.
struct ScrollbackLandmark: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: ScrollbackLandmarkKind
    /// Top-relative 0-indexed Ghostty scrollback row.
    let row: UInt64
    let timestamp: Date
    let title: String
    let detail: String?

    init(
        id: UUID = UUID(),
        kind: ScrollbackLandmarkKind,
        row: UInt64,
        timestamp: Date,
        title: String,
        detail: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.row = row
        self.timestamp = timestamp
        self.title = title
        self.detail = detail
    }
}

/// Explicit state machine tracking the "New since" catch-up marker lifecycle.
enum ScrollbackCatchUpState: Equatable, Sendable {
    case caughtUp
    case away(awayAt: Date, baselineRow: UInt64, unreadRows: UInt64)
    case showingMarker(since: Date, markerRow: UInt64, newRowCount: UInt64)

    var markerRow: UInt64? {
        if case .showingMarker(_, let markerRow, _) = self {
            return markerRow
        }
        return nil
    }

    var sinceDate: Date? {
        if case .showingMarker(let since, _, _) = self {
            return since
        }
        return nil
    }

    var newRowCount: UInt64 {
        if case .showingMarker(_, _, let newRowCount) = self {
            return newRowCount
        }
        return 0
    }

    var isShowingMarker: Bool {
        if case .showingMarker = self {
            return true
        }
        return false
    }
}

/// Pure-Swift, per-terminal store managing scrollback landmarks, catch-up marker state,
/// and viewport navigation math.
@MainActor
final class ScrollbackLandmarkStore {
    nonisolated static let maxLandmarks = 200
    nonisolated static let newSinceLandmarkID = UUID(uuid: (
        0x9D, 0x3E, 0x6A, 0x1C,
        0x4B, 0x2F, 0x4F, 0x8B,
        0x9C, 0x1E, 0x7A, 0x5D,
        0x2E, 0x8F, 0x0B, 0x41
    ))

    private(set) var landmarks: [ScrollbackLandmark] = []
    private(set) var catchUpState: ScrollbackCatchUpState = .caughtUp
    private(set) var totalRows: UInt64 = 0
    private(set) var viewportRows: UInt64 = 0
    private(set) var viewportOffset: UInt64 = 0
    private(set) var isViewing: Bool = true

    /// Invoked only when observable store state actually changes.
    var onChange: (() -> Void)?

    nonisolated init() {}

    var isOverflowing: Bool {
        totalRows > viewportRows && viewportRows > 0
    }

    var hasAnyDisplayLandmarks: Bool {
        !landmarks.isEmpty || catchUpState.isShowingMarker
    }

    var allDisplayLandmarks: [ScrollbackLandmark] {
        var result = landmarks
        if case .showingMarker(let since, let markerRow, let newRowCount) = catchUpState {
            let title = String(
                localized: "scrollback.landmark.newSince.title",
                defaultValue: "New since"
            )
            let detail: String
            if newRowCount == 1 {
                detail = String(
                    localized: "scrollback.landmark.newSince.detail.one",
                    defaultValue: "1 new line"
                )
            } else {
                detail = String(
                    localized: "scrollback.landmark.newSince.detail.many",
                    defaultValue: "\(newRowCount) new lines"
                )
            }
            result.append(
                ScrollbackLandmark(
                    id: Self.newSinceLandmarkID,
                    kind: .newSince,
                    row: markerRow,
                    timestamp: since,
                    title: title,
                    detail: detail
                )
            )
        }
        result.sort { lhs, rhs in
            if lhs.row != rhs.row {
                return lhs.row < rhs.row
            }
            return lhs.timestamp < rhs.timestamp
        }
        return result
    }

    func record(
        kind: ScrollbackLandmarkKind,
        row: UInt64? = nil,
        title: String,
        detail: String? = nil,
        now: Date = Date()
    ) {
        let defaultAnchorRow: UInt64 = totalRows > 0 ? totalRows - 1 : 0
        let targetRow = row ?? defaultAnchorRow

        if let last = landmarks.last,
           last.kind == kind,
           last.row == targetRow,
           abs(now.timeIntervalSince(last.timestamp)) < 1.0
        {
            let mergedTitle = Self.preferRicherString(existing: last.title, candidate: title)
            let mergedDetail = Self.preferRicherOptionalString(existing: last.detail, candidate: detail)
            guard mergedTitle != last.title || mergedDetail != last.detail else {
                return
            }
            landmarks[landmarks.count - 1] = ScrollbackLandmark(
                id: last.id,
                kind: last.kind,
                row: last.row,
                timestamp: last.timestamp,
                title: mergedTitle,
                detail: mergedDetail
            )
            onChange?()
            return
        }

        landmarks.append(
            ScrollbackLandmark(
                id: UUID(),
                kind: kind,
                row: targetRow,
                timestamp: now,
                title: title,
                detail: detail
            )
        )
        if landmarks.count > Self.maxLandmarks {
            landmarks.removeFirst(landmarks.count - Self.maxLandmarks)
        }
        // SHORTCUT: ghostty_action_scrollbar_s exposes only {total, offset, len} without a
        // monotonic eviction counter. At Ghostty's scrollback capacity, total stops growing as
        // old rows evict; recording a new landmark while away still guarantees a catch-up marker.
        // ceiling: scrollback-limit reached with pure non-landmark output.
        // upgrade: rebase row anchors when Ghostty exposes evicted/appended row counters.
        if !isViewing, case .away(let awayAt, let baselineRow, let unreadRows) = catchUpState, unreadRows == 0 {
            let clampedBaseline = totalRows > 0 ? min(baselineRow, totalRows - 1) : 0
            catchUpState = .away(awayAt: awayAt, baselineRow: clampedBaseline, unreadRows: 1)
        }
        onChange?()
    }

    func updateScrollbar(total: UInt64, offset: UInt64, len: UInt64, now: Date = Date()) {
        guard total != totalRows || offset != viewportOffset || len != viewportRows else {
            return
        }

        // Detect scrollback clear / significant shrink (total + 4 < totalRows, overflow-safe).
        let didShrinkSignificantly = totalRows > 0 && totalRows > total && (totalRows - total) > 4
        if didShrinkSignificantly {
            landmarks.removeAll { $0.row >= total }
            switch catchUpState {
            case .caughtUp:
                break
            case .away(_, let baselineRow, _):
                if baselineRow >= total {
                    // Preserve away tracking after a buffer clear while the user is still away
                    // so subsequent output before returning still produces a "New since" marker.
                    catchUpState = isViewing
                        ? .caughtUp
                        : .away(awayAt: now, baselineRow: total, unreadRows: 0)
                }
            case .showingMarker(_, let markerRow, _):
                if markerRow >= total {
                    catchUpState = isViewing
                        ? .caughtUp
                        : .away(awayAt: now, baselineRow: total, unreadRows: 0)
                }
            }
        }

        totalRows = total
        viewportOffset = offset
        viewportRows = len

        switch catchUpState {
        case .caughtUp:
            break
        case .away(let awayAt, let baselineRow, _):
            if total > baselineRow {
                catchUpState = .away(
                    awayAt: awayAt,
                    baselineRow: baselineRow,
                    unreadRows: total - baselineRow
                )
            }
        case .showingMarker(let since, let markerRow, _):
            if total > markerRow {
                catchUpState = .showingMarker(
                    since: since,
                    markerRow: markerRow,
                    newRowCount: total - markerRow
                )
            }
        }

        onChange?()
    }

    func setViewing(_ viewing: Bool, now: Date = Date()) {
        guard viewing != isViewing else { return }
        isViewing = viewing

        if !viewing {
            switch catchUpState {
            case .caughtUp:
                catchUpState = .away(awayAt: now, baselineRow: totalRows, unreadRows: 0)
            case .away, .showingMarker:
                break
            }
        } else {
            switch catchUpState {
            case .away(let awayAt, let baselineRow, let unreadRows):
                if unreadRows > 0 {
                    catchUpState = .showingMarker(
                        since: awayAt,
                        markerRow: baselineRow,
                        newRowCount: unreadRows
                    )
                } else {
                    catchUpState = .caughtUp
                }
            case .caughtUp, .showingMarker:
                break
            }
        }

        onChange?()
    }

    func dismissCatchUpMarker() {
        guard catchUpState != .caughtUp else { return }
        catchUpState = .caughtUp
        onChange?()
    }

    func noteUserInput() {
        guard case .showingMarker = catchUpState else { return }
        dismissCatchUpMarker()
    }

    func previousLandmark(before viewportTopRow: UInt64) -> ScrollbackLandmark? {
        allDisplayLandmarks.last { $0.row < viewportTopRow }
    }

    func nextLandmark(after viewportTopRow: UInt64) -> ScrollbackLandmark? {
        allDisplayLandmarks.first { $0.row > viewportTopRow }
    }

    func targetViewportTopRow(for landmarkRow: UInt64, contextLinesAbove: UInt64 = 2) -> UInt64 {
        let desiredTop = landmarkRow > contextLinesAbove ? landmarkRow - contextLinesAbove : 0
        let maxViewportTopRow = totalRows > viewportRows ? totalRows - viewportRows : 0
        return min(desiredTop, maxViewportTopRow)
    }

    func normalizedPosition(for row: UInt64) -> CGFloat {
        let span = totalRows > 1 ? totalRows - 1 : 1
        let clamped = min(row, span)
        return CGFloat(clamped) / CGFloat(span)
    }

    func nearestLandmark(
        toNormalizedY y: CGFloat,
        maxDistance: CGFloat = 0.04
    ) -> ScrollbackLandmark? {
        guard !y.isNaN, maxDistance >= 0 else { return nil }
        var best: ScrollbackLandmark?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        let tieEpsilon: CGFloat = 1e-6
        for landmark in allDisplayLandmarks {
            let distance = abs(normalizedPosition(for: landmark.row) - y)
            guard distance <= maxDistance else { continue }
            if let currentBest = best {
                if distance + tieEpsilon < bestDistance {
                    best = landmark
                    bestDistance = distance
                } else if abs(distance - bestDistance) <= tieEpsilon {
                    let candidatePriority = landmark.kind.displayPriority
                    let currentPriority = currentBest.kind.displayPriority
                    if candidatePriority > currentPriority
                        || (candidatePriority == currentPriority && landmark.timestamp >= currentBest.timestamp)
                    {
                        best = landmark
                        bestDistance = distance
                    }
                }
            } else {
                best = landmark
                bestDistance = distance
            }
        }
        return best
    }

    func reset() {
        guard !landmarks.isEmpty || catchUpState != .caughtUp else { return }
        landmarks.removeAll()
        catchUpState = .caughtUp
        onChange?()
    }

    private static func preferRicherString(existing: String, candidate: String) -> String {
        guard !candidate.isEmpty else { return existing }
        if existing.isEmpty || candidate.count > existing.count {
            return candidate
        }
        return existing
    }

    private static func preferRicherOptionalString(existing: String?, candidate: String?) -> String? {
        guard let candidate, !candidate.isEmpty else { return existing }
        guard let existing, !existing.isEmpty else { return candidate }
        return candidate.count > existing.count ? candidate : existing
    }
}
