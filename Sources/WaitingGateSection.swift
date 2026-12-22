import SwiftUI

/// "Waiting for You": the approval gates that need a decision, at the top of `NotificationsPage`
/// and the notifications popover.
struct WaitingGateSection: View {
    @ObservedObject var gates: WaitingGates
    let compact: Bool
    /// The list's own row focus when it has one, so a settled row hands focus to the next.
    var focusedItemId: FocusState<AttentionFocusID?>.Binding?
    var onOpen: () -> Void = {}

    @FocusState private var localFocus: AttentionFocusID?

    var body: some View {
        if !gates.rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(String(localized: "waitingGate.section.title", defaultValue: "Waiting for You"))
                        .font(compact ? .subheadline.weight(.semibold) : .headline)
                        .foregroundColor(.primary)
                        .accessibilityAddTraits(.isHeader)
                    Text("\(gates.rows.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                        .accessibilityHidden(true)
                }
                ForEach(gates.rows) { row in
                    WaitingGateRow(
                        row: row,
                        gates: gates,
                        compact: compact,
                        focus: focusedItemId ?? $localFocus,
                        onOpen: onOpen
                    )
                }
            }
            .onChange(of: gates.rows.map(\.id)) { _, ids in
                // Moves on only from a row that left, whichever of its controls had focus; a new gate
                // never takes it. The next row gets it, not a button, so no key decides another gate.
                guard focusedItemId == nil, let id = localFocus?.gateID, !ids.contains(id) else { return }
                localFocus = ids.first.map { .approvalGate($0) }
            }
        }
    }
}

private struct WaitingGateRow: View {
    let row: WaitingGate
    let gates: WaitingGates
    let compact: Bool
    let focus: FocusState<AttentionFocusID?>.Binding
    let onOpen: () -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovering = false
    /// Kept per drawn row: the popover and the page draw the same gate at different widths.
    @State private var height: CGFloat?
    @State private var titleIsCut = false
    @State private var summaryIsCut = false
    /// Set by this row's own button, so a draft left open elsewhere never takes focus.
    @State private var startedFeedback = false

    private var focusID: AttentionFocusID { .approvalGate(row.id) }
    private var isFocused: Bool { focus.wrappedValue == focusID }
    private var isEnded: Bool { if case .ended = row.phase { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            openButton
            summary
            switch row.phase {
            case .waiting: decisions
            case .settling: decisions.disabled(true)
            case .composing(let draft): composer(draft)
            case .ended(let ending, let feedback): outcome(ending, feedback)
            }
        }
        .padding(compact ? 10 : 12)
        .background(
            // Not `controlBackgroundColor`: in light mode that is the popover's own white.
            RoundedRectangle(cornerRadius: compact ? 8 : 10)
                .fill(Color.secondary.opacity(0.1))
                .overlay(
                    RoundedRectangle(cornerRadius: compact ? 8 : 10)
                        .strokeBorder(border.color, lineWidth: border.width)
                )
        )
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { drawn in
            if let height { gates.rowChangedHeight(row.id, by: drawn - height) }
            height = drawn
        }
        .onChange(of: isEnded) {
            // Settled elsewhere while a control here had focus, and the outcome replaced that control.
            if isEnded, focus.wrappedValue?.gateID == row.id { keepFocusInRow() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("WaitingGate.\(row.id.uuidString)")
    }

    /// `.secondary` has less than 4.5:1 contrast on the card in light mode, but the most of the two
    /// with Increase Contrast on.
    private var quietText: Color { contrast == .increased ? .secondary : .primary.opacity(0.7) }

    private var border: (color: Color, width: CGFloat) {
        if isFocused { return (programaAccentColor(), 2) }
        if isHovering { return (programaAccentColor(), 1.5) }
        return contrast == .increased ? (.secondary, 1) : (.clear, 0)
    }

    // MARK: - Gate

    /// The row's focus target, so Return on a focused row goes to the workspace and never decides.
    private var openButton: some View {
        Button {
            // Return held down since the feedback was sent reaches the row that took over focus.
            if NSApp.currentEvent?.isKeyRepeat != true { open() }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    AgentText(text: row.title, showsAll: row.showsWholeSummary, isCut: $titleIsCut)
                        .font(compact ? .subheadline.weight(.semibold) : .headline)
                        .foregroundColor(.primary)
                        .multilineTextAlignment(.leading)
                    Text(openTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(programaAccentColor())
                }
                HStack(spacing: 10) {
                    Text(verbatim: row.workspaceTitle)
                        .foregroundColor(quietText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 4) {
                        Image(systemName: verdictIcon)
                            .foregroundColor(verdictColor)
                        Text(WaitingGates.verdict(row.gate.proofVerdict))
                            .foregroundColor(.primary)
                    }
                    .fixedSize()
                    if let prLabel = row.prLabel {
                        Text(verbatim: prLabel)
                            .foregroundColor(quietText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .font(.caption)
            }
            .frame(maxWidth: .infinity, minHeight: compact ? 36 : 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .singleKeyboardStop(onActivate: open)
        .focused(focus, equals: focusID)
        // The card's border is the focus mark.
        .focusEffectDisabled()
        .keyboardShortcut(isFocused ? .defaultAction : nil)
        .onHover { isHovering = $0 }
        .accessibilityIdentifier("WaitingGateOpen.\(row.id.uuidString)")
        .accessibilityLabel(
            [row.title, row.workspaceTitle, WaitingGates.verdict(row.gate.proofVerdict), row.prLabel]
                .compactMap { $0 }.joined(separator: ", ")
        )
        .accessibilityHint(openTitle)
        .accessibilityAction { open() }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            AgentText(text: row.summary, showsAll: row.showsWholeSummary, isCut: $summaryIsCut)
                .font(.subheadline)
                .foregroundColor(quietText)
                .textSelection(.enabled)
                // The whole text, also while the row shows only its start.
                .accessibilityLabel(row.summary)
            if titleIsCut || summaryIsCut {
                action(
                    row.showsWholeSummary
                        ? String(localized: "notifications.showLess", defaultValue: "Show less")
                        : String(localized: "notifications.showMore", defaultValue: "Show full message"),
                    id: "More",
                    decides: false
                ) { _ in gates.toggleWholeSummary(row.id) }
                    .buttonStyle(.link)
            }
        }
    }

    // MARK: - Decisions

    private var decisions: some View {
        HStack(spacing: 8) {
            action(String(localized: "waitingGate.action.approve", defaultValue: "Approve"), id: "Approve") { press in
                keepFocusInRow()
                gates.approve(row.id, by: press)
            }
            action(String(localized: "waitingGate.action.requestChanges", defaultValue: "Request Changes…"), id: "RequestChanges") { press in
                startedFeedback = true
                keepFocusInRow()
                gates.beginFeedback(row.id, by: press)
            }
            action(String(localized: "waitingGate.action.hold", defaultValue: "Hold"), id: "Hold") { press in
                keepFocusInRow()
                gates.hold(row.id, by: press)
            }
        }
        .buttonStyle(.bordered)
    }

    private func composer(_ draft: String) -> some View {
        let label = String(localized: "waitingGate.feedback.label", defaultValue: "What should change?")
        let problem = WaitingGate.problem(with: draft)
        return VStack(alignment: .leading, spacing: 6) {
            TextField(
                label,
                text: Binding(get: { draft }, set: { gates.editFeedback(row.id, $0) }),
                axis: .vertical
            )
            .lineLimit(2...6)
            .textFieldStyle(.roundedBorder)
            .focused(focus, equals: .approvalGateControl(row.id, "Feedback"))
            .onSubmit { send(.focused) }
            .accessibilityLabel(label)
            .accessibilityIdentifier("WaitingGateFeedback.\(row.id.uuidString)")
            .onAppear {
                guard startedFeedback else { return }
                startedFeedback = false
                // Not in the update that adds the field: macOS 26 then leaves focus on the row.
                DispatchQueue.main.async { focus.wrappedValue = .approvalGateControl(row.id, "Feedback") }
            }
            if problem == .tooLong {
                Text(String(localized: "waitingGate.feedback.tooLong", defaultValue: "Too long to send whole. Shorten it."))
                    .font(.caption)
                    .foregroundColor(.primary)
            }
            HStack(spacing: 8) {
                action(String(localized: "waitingGate.feedback.send", defaultValue: "Send Feedback"), id: "Send", perform: send)
                    .disabled(problem != nil)
                action(String(localized: "waitingGate.feedback.cancel", defaultValue: "Cancel"), id: "Cancel") { press in
                    keepFocusInRow()
                    gates.cancelFeedback(row.id, by: press)
                }
            }
            .buttonStyle(.bordered)
        }
    }

    private func outcome(_ ending: WaitingGate.Ending, _ feedback: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(WaitingGates.message(for: ending), systemImage: "info.circle")
                .font(.caption.weight(.medium))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("WaitingGateOutcome.\(row.id.uuidString)")
            if let feedback {
                Text(verbatim: feedback)
                    .font(.caption)
                    .foregroundColor(quietText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            action(String(localized: "waitingGate.action.dismiss", defaultValue: "Dismiss"), id: "Dismiss") { press in
                keepFocusInRow()
                // Not in the update that moves focus here: macOS 26 then has no row to pass it on from,
                // and the popover ignores Tab until it is opened again.
                DispatchQueue.main.async { gates.dismiss(row.id, by: press) }
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Actions

    private func action(
        _ title: String, id: String, decides: Bool = true, perform: @escaping (WaitingGates.Press) -> Void
    ) -> some View {
        Button(title) { perform(.pointer) }
            .controlSize(compact ? .small : .large)
            // Inside the keyboard stop, so a row that moves does not take focus off its button.
            .disabled(decides && !row.takesPointer)
            .singleKeyboardStop { perform(.focused) }
            .focused(focus, equals: .approvalGateControl(row.id, id))
            .accessibilityIdentifier("WaitingGate\(id).\(row.id.uuidString)")
            .accessibilityAction { perform(.focused) }
    }

    private func open() {
        AppDelegate.shared?.openNotification(
            tabId: row.place.workspaceID, surfaceId: row.place.surfaceID, notificationId: nil
        )
        onOpen()
    }

    private func send(_ press: WaitingGates.Press) {
        guard case .composing(let draft) = row.phase, WaitingGate.problem(with: draft) == nil else { return }
        keepFocusInRow()
        gates.sendFeedback(row.id, by: press)
    }

    /// The pressed control is about to go. If it still had focus then, SwiftUI would pick the next
    /// focus itself: nothing, or another gate, where the next keys would decide the wrong request. So
    /// the row holds it until the list or the feedback field takes over.
    private func keepFocusInRow() {
        focus.wrappedValue = focusID
    }

    private var openTitle: String {
        String(localized: "waitingGate.action.open", defaultValue: "Go to Workspace")
    }

    private var verdictIcon: String {
        switch row.gate.proofVerdict {
        case .pass: "checkmark.circle.fill"
        case .fail: "xmark.circle.fill"
        case .cannotTell: "questionmark.circle"
        }
    }

    private var verdictColor: Color {
        switch row.gate.proofVerdict {
        case .pass: .green
        case .fail: .red
        case .cannotTell: .secondary
        }
    }
}

/// The agent's words in at most three lines, or all of them. `isCut` says whether three lines leave
/// anything out at the width the text really gets, which only drawing it can tell.
private struct AgentText: View {
    let text: String
    let showsAll: Bool
    @Binding var isCut: Bool

    @State private var cutHeight: CGFloat = 0
    @State private var wholeHeight: CGFloat = 0

    var body: some View {
        lines(showsAll ? nil : 3)
            // All of the width on offer, so the copies measured below wrap exactly like this one.
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .topLeading) {
                lines(3).textSelection(.disabled).hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cutHeight = $0 }
            }
            .background(alignment: .topLeading) {
                lines(nil).textSelection(.disabled).hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { wholeHeight = $0 }
            }
            .onChange(of: wholeHeight > cutHeight + 1, initial: true) { _, cut in isCut = cut }
    }

    private func lines(_ limit: Int?) -> some View {
        Text(verbatim: text)
            .lineLimit(limit)
            .fixedSize(horizontal: false, vertical: true)
    }
}
