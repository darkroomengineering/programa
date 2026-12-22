import SwiftUI

/// Reusable pending-review section shared by `NotificationsPage` and `NotificationsPopoverView`.
/// Observes `PendingReviewStore` directly without modifying `TerminalNotificationStore`.
struct PendingReviewSection: View {
    @ObservedObject var store: PendingReviewStore
    let compact: Bool
    var focusedItemId: FocusState<AttentionFocusID?>.Binding?
    let onReopen: (PendingReviewItem, PendingReviewSource) -> Void

    var body: some View {
        if !store.items.isEmpty || store.lastNotice != nil {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(String(localized: "pendingReview.section.title", defaultValue: "Pending Reviews"))
                        .font(compact ? .subheadline.weight(.semibold) : .headline)
                        .foregroundColor(.primary)
                        .accessibilityAddTraits(.isHeader)
                    if !store.items.isEmpty {
                        Text("\(store.items.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: 0)
                }

                if let notice = store.lastNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle")
                            .foregroundColor(.secondary)
                            .accessibilityHidden(true)
                        Text(notice.message)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button {
                            store.dismissNotice()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.secondary)
                                .frame(minWidth: compact ? 24 : 44, minHeight: compact ? 24 : 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "pendingReview.notice.dismiss", defaultValue: "Dismiss status notice"))
                        .accessibilityAction { store.dismissNotice() }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .accessibilityIdentifier("PendingReviewNotice")
                }

                ForEach(store.items) { item in
                    PendingReviewRow(
                        item: item,
                        compact: compact,
                        isReopening: item.sources.contains { store.reopeningSourceIds.contains($0.id) },
                        focusedItemId: focusedItemId,
                        onReopen: { source in onReopen(item, source) }
                    )
                }
            }
        }
    }
}

struct PendingReviewRow: View {
    let item: PendingReviewItem
    let compact: Bool
    let isReopening: Bool
    var focusedItemId: FocusState<AttentionFocusID?>.Binding?
    let onReopen: (PendingReviewSource) -> Void

    @State private var isHovering = false
    @FocusState private var isLocallyFocused: Bool

    private var isPrimaryFocused: Bool {
        if let focusedItemId {
            return focusedItemId.wrappedValue == .pendingReview(item.id)
        }
        return isLocallyFocused
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            primaryButton

            if item.isCollapsedMirror {
                VStack(alignment: .leading, spacing: 4) {
                    Text(PendingReviewAccessibilityFormatter.mirrorCountLabel(item.sources.count))
                        .font(.caption.weight(.medium))
                        .foregroundColor(.secondary)

                    ForEach(item.sources) { source in
                        Button {
                            onReopen(source)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.up.right.square")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .accessibilityHidden(true)
                                Text(source.displayLabel)
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 0)
                                Text(String(localized: "pendingReview.action.openSource", defaultValue: "Open"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(programaAccentColor())
                            }
                            .padding(.horizontal, 8)
                            .frame(minHeight: compact ? 28 : 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .singleKeyboardStop { onReopen(source) }
                        .disabled(isReopening)
                        .accessibilityIdentifier("PendingReviewSource.\(source.id)")
                        .accessibilityLabel(PendingReviewAccessibilityFormatter.rowLabel(for: item, source: source))
                        .accessibilityHint(PendingReviewAccessibilityFormatter.reopenHint())
                        .accessibilityAction { onReopen(source) }
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.6))
                        )
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(compact ? 10 : 12)
        .background(
            RoundedRectangle(cornerRadius: compact ? 8 : 10)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: compact ? 8 : 10)
                        .strokeBorder(programaAccentColor(), lineWidth: (isHovering || isPrimaryFocused) ? 1.5 : 0)
                )
        )
    }

    @ViewBuilder
    private var primaryButton: some View {
        let base = Button {
            onReopen(item.primarySource)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "plus.forwardslash.minus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(programaAccentColor())
                        .accessibilityHidden(true)

                    Text(item.primarySource.displayLabel)
                        .font(compact ? .subheadline.weight(.semibold) : .headline)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 0)

                    Text(PendingReviewAccessibilityFormatter.fileCountLabel(item.revision.fileCount))
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }

                HStack(spacing: 8) {
                    Text(String(localized: "pendingReview.revision.label", defaultValue: "HEAD \(item.revision.head.shortLabel)"))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)

                    if let number = item.evidence.pullRequestNumber {
                        let prLabel = item.evidence.pullRequestLabel ?? "PR"
                        Text(verbatim: "\(prLabel) #\(number)")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)
                    }

                    Spacer(minLength: 0)

                    Text(isReopening
                         ? String(localized: "pendingReview.action.rechecking", defaultValue: "Rechecking…")
                         : String(localized: "pendingReview.action.review", defaultValue: "Review"))
                        .font(.caption.weight(.semibold))
                        .foregroundColor(programaAccentColor())
                }

                evidenceRow
            }
            .frame(maxWidth: .infinity, minHeight: compact ? 36 : 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .singleKeyboardStop { onReopen(item.primarySource) }
        .disabled(isReopening)
        .onHover { hovering in isHovering = hovering }
        .accessibilityIdentifier("PendingReviewRow.\(item.id)")
        .accessibilityLabel(PendingReviewAccessibilityFormatter.rowLabel(for: item))
        .accessibilityHint(PendingReviewAccessibilityFormatter.reopenHint())
        .accessibilityAction { onReopen(item.primarySource) }

        if let focusedItemId {
            base
                .focused(focusedItemId, equals: .pendingReview(item.id))
                .modifier(PendingReviewDefaultActionModifier(isActive: focusedItemId.wrappedValue == .pendingReview(item.id)))
        } else {
            base
                .focused($isLocallyFocused)
        }
    }

    private var evidenceRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Image(systemName: ciIcon)
                    .foregroundColor(ciColor)
                    .accessibilityHidden(true)
                Text(PendingReviewAccessibilityFormatter.ciSummary(item.evidence.ci))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .font(.caption)
            .foregroundColor(ciTextColor)

            HStack(spacing: 4) {
                Image(systemName: threadsIcon)
                    .foregroundColor(threadsColor)
                    .accessibilityHidden(true)
                Text(PendingReviewAccessibilityFormatter.threadsSummary(item.evidence.threads))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .font(.caption)
            .foregroundColor(threadsTextColor)

            Spacer(minLength: 0)
        }
    }

    private var ciIcon: String {
        switch item.evidence.ci {
        case .passing: return "checkmark.circle.fill"
        case .failing: return "xmark.circle.fill"
        case .pending: return "clock"
        case .noneConfigured: return "minus.circle"
        case .unknown: return "questionmark.circle"
        }
    }

    private var ciColor: Color {
        switch item.evidence.ci {
        case .passing: return .green
        case .failing: return .red
        case .pending: return .orange
        case .noneConfigured, .unknown: return .secondary
        }
    }

    private var ciTextColor: Color {
        switch item.evidence.ci {
        case .failing: return .red
        case .pending: return .orange
        case .passing, .noneConfigured, .unknown: return .secondary
        }
    }

    private var threadsIcon: String {
        switch item.evidence.threads {
        case .known(let count): return count == 0 ? "bubble.left" : "exclamationmark.bubble"
        case .atLeast: return "exclamationmark.bubble"
        case .unknown: return "questionmark.bubble"
        }
    }

    private var threadsColor: Color {
        switch item.evidence.threads {
        case .known(let count): return count == 0 ? .secondary : .orange
        case .atLeast: return .orange
        case .unknown: return .secondary
        }
    }

    private var threadsTextColor: Color {
        switch item.evidence.threads {
        case .known(let count): return count == 0 ? .secondary : .orange
        case .atLeast: return .orange
        case .unknown: return .secondary
        }
    }
}

extension View {
    /// Makes a plain Button exactly one Tab stop, with or without Full Keyboard Access, that
    /// activates on Space. `.focusable()` alone puts a stop around the Button that takes focus but
    /// ignores Space, and Full Keyboard Access adds the Button inside it as a second stop.
    func singleKeyboardStop(onActivate: @escaping () -> Void) -> some View {
        focusable(false)
            .focusable()
            .onKeyPress(.space, phases: .down) { _ in
                onActivate()
                return .handled
            }
    }
}

private struct PendingReviewDefaultActionModifier: ViewModifier {
    let isActive: Bool

    func body(content: Content) -> some View {
        if isActive {
            content.keyboardShortcut(.defaultAction)
        } else {
            content
        }
    }
}
