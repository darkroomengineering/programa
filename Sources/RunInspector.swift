import AppKit
import SwiftUI

struct RunInspector: View {
    let scope: String
    private enum Display {
        case empty
        case unavailable
        case pending(RunSnapshot)
        case showing(RunSnapshot, Int)
    }

    @State private var display = Display.empty
    @State private var copyFeedback: String?
    @AppStorage private var selection: String

    @State private var expanded: Bool

    init(scope: String, store: UserDefaults? = nil, expanded: Bool = false) {
        self.scope = scope
        _expanded = State(initialValue: expanded)
        _selection = AppStorage(wrappedValue: "", "review.lastRunSelection", store: store)
    }

    func remember(_ snapshot: RunSnapshot, index: Int) {
        guard snapshot.attempts.indices.contains(index) else { return }
        selection = "\(snapshot.selectionKey):\(snapshot.attempts[index].order)"
    }

    func confirmedIndex(_ snapshot: RunSnapshot) -> Int {
        snapshot.attempts.firstIndex { selection == "\(snapshot.selectionKey):\($0.order)" }
            ?? snapshot.attempts.count - 1
    }
    private var missing: String { String(localized: "review.inspector.Missing", defaultValue: "Unavailable") }

    var body: some View {
        DisclosureGroup(String(localized: "review.inspector.Title", defaultValue: "Run Inspector"), isExpanded: $expanded) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "review.inspector.Intro", defaultValue: "Paste this project’s Engine attempt summary. This offline view cannot verify the source or show live activity."))
                        .foregroundStyle(.secondary)
                    let pasteLabel = String(localized: "review.inspector.Paste", defaultValue: "Paste snapshot")
                    Button(pasteLabel) { paste() }
                        .accessibilityIdentifier("review.inspector.paste")
                        .accessibilityLabel(Text(pasteLabel))
                    switch display {
                    case .empty: EmptyView()
                    case .unavailable:
                        Text(String(localized: "review.inspector.Invalid", defaultValue: "Snapshot unavailable. Paste a valid Engine export with at least one attempt."))
                    case let .pending(snapshot):
                        Text(snapshot.updated.formatted(date: .abbreviated, time: .standard))
                        let confirmLabel = String(localized: "review.inspector.Confirm", defaultValue: "I confirm this snapshot is from this project")
                        Button(confirmLabel) {
                            confirm(snapshot)
                        }
                        .accessibilityIdentifier("review.inspector.confirm")
                        .accessibilityLabel(Text(confirmLabel))
                    case let .showing(snapshot, index):
                        report(snapshot, index: index)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 270)
        }
        .font(.callout)
    }

    private func paste() {
        copyFeedback = nil
        guard let text = NSPasteboard.general.string(forType: .string),
              let snapshot = RunSnapshot(text, scope: scope) else {
            display = .unavailable
            return
        }
        display = .pending(snapshot)
    }

    private func confirm(_ snapshot: RunSnapshot) {
        guard case let .pending(current) = display, current.selectionKey == snapshot.selectionKey else { return }
        display = .showing(snapshot, confirmedIndex(snapshot))
    }

    @ViewBuilder
    private func report(_ snapshot: RunSnapshot, index: Int) -> some View {
        let rows = snapshot.attempts
        let item = rows[index]
        let previous = index > 0 ? rows[index - 1] : nil
        let latest = rows[rows.count - 1]
        let verified = rows.last { $0.evidence == "pass" }
        TimelineView(.periodic(from: .now, by: 30)) { clock in
            VStack(alignment: .leading, spacing: 4) {
                if snapshot.isStale(at: clock.date) {
                    Text(String(localized: "review.inspector.Stale", defaultValue: "Outdated or clock mismatch. Get a fresh snapshot.")).bold()
                }
                let minutes = clock.date.timeIntervalSince(snapshot.updated) / 60
                LabeledContent(String(localized: "review.inspector.Age", defaultValue: "Snapshot age (min)"), value: minutes < 0 ? missing : String(Int(minutes)))
                LabeledContent(String(localized: "review.inspector.Verified", defaultValue: "Last attempt with passing evidence"), value: verified.map { "#\($0.order)" } ?? missing)
                Text(String(localized: "review.inspector.Latest", defaultValue: "Latest report") + " · " + status(latest))
            }
        }
        if snapshot.truncated > 0 {
            LabeledContent(String(localized: "review.inspector.Earlier", defaultValue: "Earlier attempts omitted"), value: String(snapshot.truncated))
        }
        let attemptLabel = String(localized: "review.inspector.Attempt", defaultValue: "Attempt")
        Picker(attemptLabel, selection: Binding(get: { index }, set: { next in
            guard case let .showing(current, _) = display, current.selectionKey == snapshot.selectionKey,
                  rows.indices.contains(next) else { return }
            remember(snapshot, index: next)
            display = .showing(snapshot, next)
            copyFeedback = nil
        })) {
            ForEach(rows.indices, id: \.self) { offset in
                Text(verbatim: "#\(rows[offset].order) · \(rows[offset].harness)").tag(offset)
            }
        }
        .accessibilityIdentifier("review.inspector.attempt")
        .accessibilityLabel(Text(attemptLabel))
        if index != rows.count - 1 { Text(status(item)) }
        if let previous {
            Text(String(localized: "review.inspector.Compare", defaultValue: "Previous → selected") + " · #\(previous.order) → #\(item.order)").bold()
        }
        let values = metrics(item)
        let before = previous.map(metrics)
        ForEach(values.indices, id: \.self) { offset in
            LabeledContent(values[offset].0, value: (before.map { $0[offset].1 + " → " } ?? "") + values[offset].1)
                .monospacedDigit()
                .accessibilityElement(children: .combine)
        }
        Text(String(localized: "review.inspector.Reported", defaultValue: "Reported values only. Input includes cache reads and writes. Output includes reasoning. Tool categories, context size and routing reasons are unavailable.")).foregroundStyle(.secondary)
        let copyLabel = String(localized: "review.inspector.Copy", defaultValue: "Copy diagnostics")
        Button(copyLabel) {
            guard case let .showing(current, selected) = display, current.selectionKey == snapshot.selectionKey,
                  selected == index else { return }
            copyFeedback = copyDiagnostics(snapshot, index: index, to: .general)
                ? String(localized: "review.inspector.Copied", defaultValue: "Diagnostics copied")
                : String(localized: "review.inspector.CopyFailed", defaultValue: "Couldn’t copy diagnostics")
        }
        .accessibilityIdentifier("review.inspector.copy")
        .accessibilityLabel(Text(copyLabel))
        if let copyFeedback { Text(copyFeedback) }
    }

    func copyDiagnostics(_ snapshot: RunSnapshot, index: Int, to board: NSPasteboard) -> Bool {
        board.clearContents()
        return board.setString(snapshot.diagnostics(index: index, at: .now), forType: .string)
    }

    func status(_ row: RunSnapshot.Attempt) -> String {
        switch row.status {
        case "completed": String(localized: "review.inspector.Completed", defaultValue: "Finished. Review the result.")
        case "running": String(localized: "review.inspector.Running", defaultValue: "Running at capture. Check the workspace.")
        case "cancelled": String(localized: "review.inspector.Cancelled", defaultValue: "Canceled. Check any partial work.")
        case "approval": String(localized: "review.inspector.Approval", defaultValue: "Waiting for approval. Review the request in its workspace.")
        case "policy": String(localized: "review.inspector.Policy", defaultValue: "Blocked by policy. Check project permissions.")
        case "quota": String(localized: "review.inspector.Quota", defaultValue: "Usage limit reached. Check available capacity.")
        case "timeout": String(localized: "review.inspector.Timeout", defaultValue: "Timed out. Check what finished before retrying.")
        case "error": String(localized: "review.inspector.Error", defaultValue: "Failed. Inspect the error before retrying.")
        case "interrupted": String(localized: "review.inspector.Interrupted", defaultValue: "Interrupted. Check for partial results.")
        case "retrying": String(localized: "review.inspector.Retrying", defaultValue: "Retrying at capture. Check the workspace.")
        default: String(localized: "review.inspector.Unknown", defaultValue: "Status unknown. Check the workspace.")
        }
    }

    private func metrics(_ row: RunSnapshot.Attempt) -> [(String, String)] {
        let evidence = switch row.evidence {
        case "pass": String(localized: "review.inspector.Pass", defaultValue: "Passed")
        case "fail": String(localized: "review.inspector.Fail", defaultValue: "Failed")
        case "cannot_tell": String(localized: "review.inspector.CannotTell", defaultValue: "Inconclusive")
        default: missing
        }
        var values = [
            (String(localized: "review.inspector.Model", defaultValue: "Model"), row.model ?? missing),
            (String(localized: "review.inspector.Evidence", defaultValue: "Evidence"), evidence),
            (String(localized: "review.inspector.Retries", defaultValue: "Retries"), String(row.retry)),
        ]
        let labels = [
            String(localized: "review.inspector.Duration", defaultValue: "Time (ms)"),
            String(localized: "review.inspector.Input", defaultValue: "Input tokens"),
            String(localized: "review.inspector.Output", defaultValue: "Output tokens"),
            String(localized: "review.inspector.Read", defaultValue: "Cache read"),
            String(localized: "review.inspector.Write", defaultValue: "Cache write"),
            String(localized: "review.inspector.Reasoning", defaultValue: "Reasoning"),
            String(localized: "review.inspector.Total", defaultValue: "Total tokens"),
        ]
        values += zip(labels, row.metrics).map { ($0, $1.map(String.init) ?? missing) }
        return values
    }
}
