import AppKit
import SwiftUI

/// SwiftUI view for a `RacePanel`: displays the active `RaceSession` prompt, base ref,
/// session selector, and structured side-by-side comparison cards for every competing attempt.
struct RacePanelView: View {
    @ObservedObject var panel: RacePanel
    let isFocused: Bool
    let isVisibleInUI: Bool
    let portalPriority: Int
    let onRequestPanelFocus: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let columns = [
        GridItem(.adaptive(minimum: 270, maximum: 420), spacing: 12, alignment: .top)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            Divider()

            if let session = panel.session {
                promptSummaryBar(session)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                Divider()

                ScrollView {
                    if panel.attemptMetrics.isEmpty {
                        emptyAttemptsView
                            .padding(24)
                    } else {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                            ForEach(panel.attemptMetrics) { metrics in
                                attemptCard(metrics, winnerBranch: session.winnerBranch)
                            }
                        }
                        .padding(16)
                    }
                }
            } else {
                emptyStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if panel.session == nil && !panel.isRefreshing {
                panel.refresh()
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .background {
            if isVisibleInUI {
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
            Image(systemName: "flag.checkered")
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            Text(panel.displayTitle)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)

            if let session = panel.session {
                Text(String(localized: "race.panel.baseRef", defaultValue: "base: \(session.baseRef)"))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
            }

            if panel.sessions.count > 1 {
                Menu {
                    ForEach(panel.sessions) { candidate in
                        Button {
                            panel.selectSession(candidate.id)
                        } label: {
                            let label = candidate.prompt.count > 48
                                ? String(candidate.prompt.prefix(48)) + "…"
                                : candidate.prompt
                            Text(verbatim: "\(candidate.prefix) — \(label)")
                        }
                    }
                } label: {
                    Text(String(localized: "race.panel.switchSession", defaultValue: "Sessions"))
                        .font(.system(size: 11))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            Spacer()

            if panel.isRefreshing {
                ProgressView()
                    .controlSize(.small)
            }
            Button {
                panel.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .safeHelp(String(localized: "race.panel.refresh.help", defaultValue: "Refresh race comparison"))
            .accessibilityLabel(String(localized: "race.panel.refresh.help", defaultValue: "Refresh race comparison"))
        }
    }

    // MARK: - Prompt Summary

    private func promptSummaryBar(_ session: RaceSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(String(localized: "race.panel.prompt.label", defaultValue: "Prompt"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)
                Text(session.createdAt, style: .relative)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                if let winner = session.winnerBranch {
                    HStack(spacing: 4) {
                        Image(systemName: "trophy.fill")
                            .font(.system(size: 10))
                        Text(String(localized: "race.panel.winnerBadge", defaultValue: "Winner: \(winner)"))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    }
                    .foregroundColor(.yellow)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.yellow.opacity(0.16)))
                }
                Spacer()
            }
            Text(session.prompt)
                .font(.system(size: 12))
                .lineLimit(3)
                .textSelection(.enabled)
        }
    }

    // MARK: - Attempt Card

    private func attemptCard(_ metrics: RaceAttemptMetrics, winnerBranch: String?) -> some View {
        let attempt = metrics.attempt
        let isWinner = winnerBranch == attempt.branch

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 6) {
                Text(verbatim: "#\(attempt.index)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.secondary)
                Text(verbatim: attempt.branch)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if isWinner {
                    Image(systemName: "trophy.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.yellow)
                        .accessibilityLabel(String(localized: "race.panel.winner.accessibility", defaultValue: "Selected winner"))
                }
            }

            HStack(spacing: 6) {
                Text(verbatim: attempt.agent)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(programaAccentColor())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(programaAccentColor().opacity(0.15)))

                statusPill(metrics.status)
                Spacer()
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                metricRow(
                    label: String(localized: "race.panel.metric.commits", defaultValue: "Commits"),
                    value: "\(metrics.commitCount)"
                )
                HStack {
                    Text(String(localized: "race.panel.metric.diff", defaultValue: "Diff"))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer()
                    HStack(spacing: 6) {
                        Text(metrics.changedFiles == 1
                            ? String(localized: "race.panel.metric.oneFile", defaultValue: "1 file")
                            : String(localized: "race.panel.metric.files", defaultValue: "\(metrics.changedFiles) files"))
                            .foregroundColor(.secondary)
                        Text(verbatim: "+\(metrics.insertions)")
                            .foregroundColor(.green)
                        Text(verbatim: "-\(metrics.deletions)")
                            .foregroundColor(.red)
                    }
                    .font(.system(size: 11, design: .monospaced))
                }
                metricRow(
                    label: String(localized: "race.panel.metric.turns", defaultValue: "Turns"),
                    value: "\(metrics.turns)"
                )
                metricRow(
                    label: String(localized: "race.panel.metric.usage", defaultValue: "Tokens / Time"),
                    value: Self.formatUsage(tokens: metrics.totalTokens, durationMs: metrics.durationMs)
                )
            }

            Divider()

            HStack(spacing: 6) {
                Button(String(localized: "race.panel.action.focusWorkspace", defaultValue: "Focus Workspace")) {
                    panel.focusAttemptWorkspace(attempt)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(attempt.workspaceID == nil)

                Button(String(localized: "race.panel.action.openReview", defaultValue: "Open Review")) {
                    panel.openAttemptReview(attempt)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(attempt.workspaceID == nil)

                Spacer(minLength: 0)

                Button(isWinner
                    ? String(localized: "race.panel.action.winnerSelected", defaultValue: "Winner")
                    : String(localized: "race.panel.action.pickWinner", defaultValue: "Pick Winner")
                ) {
                    panel.pickWinner(attempt)
                }
                .buttonStyle(.borderedProminent)
                .tint(isWinner ? .yellow : programaAccentColor())
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    isWinner ? Color.yellow.opacity(0.65) : Color.secondary.opacity(0.2),
                    lineWidth: isWinner ? 1.5 : 1
                )
        )
    }

    private func metricRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            Spacer()
            Text(verbatim: value)
                .font(.system(size: 11, design: .monospaced))
        }
    }

    private func statusPill(_ status: String) -> some View {
        let (label, color): (String, Color) = {
            switch status {
            case "committed":
                return (String(localized: "race.panel.status.committed", defaultValue: "Committed"), .green)
            case "in_progress":
                return (String(localized: "race.panel.status.inProgress", defaultValue: "In Progress"), .orange)
            case "missing":
                return (String(localized: "race.panel.status.missing", defaultValue: "Worktree Missing"), .red)
            default:
                return (String(localized: "race.panel.status.clean", defaultValue: "Clean"), .secondary)
            }
        }()
        return Text(label)
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
    }

    // MARK: - Empty States

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Image(systemName: "flag.checkered")
                .font(.system(size: 28))
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            Text(String(localized: "race.panel.empty.title", defaultValue: "No Race Sessions Yet"))
                .font(.system(size: 13, weight: .semibold))
            Text(String(
                localized: "race.panel.empty.subtitle",
                defaultValue: "Start a parallel race from the CLI with `programa race \"<prompt>\" --n 3`, then refresh to compare attempts side by side."
            ))
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 380)
        }
    }

    private var emptyAttemptsView: some View {
        Text(String(localized: "race.panel.empty.attempts", defaultValue: "This race session has no recorded attempts."))
            .font(.system(size: 12))
            .foregroundColor(.secondary)
    }

    private static func formatUsage(tokens: Int, durationMs: Int) -> String {
        let tokText: String
        if tokens >= 1_000_000 {
            tokText = String(format: "%.1fM", Double(tokens) / 1_000_000.0)
        } else if tokens >= 1_000 {
            tokText = String(format: "%.1fk", Double(tokens) / 1_000.0)
        } else {
            tokText = "\(tokens)"
        }
        let seconds = Double(durationMs) / 1000.0
        let durText = seconds >= 60
            ? String(format: "%.1fm", seconds / 60.0)
            : String(format: "%.1fs", seconds)
        return "\(tokText) · \(durText)"
    }
}
