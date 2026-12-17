import SwiftUI

struct ReviewHistoryView: View {
    @ObservedObject var panel: ReviewPanel
    let root: String

    private enum Content {
        case idle
        case reading(UUID)
        case unavailable(String)
        case ready(ReviewHistoryReader, ReviewHistory, Selection)
    }

    private enum Selection {
        case none
        case loading(String, UUID)
        case stale(String)
        case loaded(ReviewHistory.Detail, [Int: String])
    }

    private enum Focus: Hashable {
        case author(ReviewHistory.Family)
        case finding(String)
    }

    @FocusState private var focus: Focus?
    @State private var content = Content.idle
    @State private var expanded: Bool

    init(panel: ReviewPanel, root: String, expanded: Bool = false) {
        self.panel = panel
        self.root = root
        _expanded = State(initialValue: expanded)
    }

    private var canRead: Bool {
        guard let workspace = Workspace.workspaceOwning(surfaceId: panel.sourceSurfaceId),
              workspace.id == panel.workspaceId, root == panel.repositoryRoot,
              workspace.sidebarResolvedDirectory(for: panel.sourceSurfaceId) == panel.directory,
              !panel.isRefreshing, panel.lastError == nil else { return false }
        return !GlobalWorkspaceAccess.shared.isPrivate(workspaceID: workspace.id)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "review.history.intro", defaultValue: "Choose who wrote these changes to read this repository’s local Engine history."))
                    .foregroundStyle(.secondary)
                HStack {
                    ForEach(ReviewHistory.Family.allCases, id: \.self) { family in
                        Button(family.label) {
                            focus = .author(family)
                            read(family)
                        }
                        .focused($focus, equals: .author(family))
                        .accessibilityIdentifier("review.history.author.\(family.rawValue)")
                        .accessibilityLabel(Text(family.label))
                        .controlSize(.small)
                    }
                }
                switch content {
                case .idle: EmptyView()
                case .reading: ProgressView(String(localized: "review.history.loading", defaultValue: "Reading history…")).controlSize(.small)
                case .unavailable(let message): Text(message).foregroundStyle(.secondary)
                case .ready(let reader, let history, let selection):
                    Text([String(localized: "review.history.loaded", defaultValue: "Review snapshot"), reader.author.label, String(history.revision.prefix(10)), history.generatedAt].joined(separator: " · "))
                        .foregroundStyle(.secondary)
                    Text(String(localized: "review.history.older", defaultValue: "Saved decisions apply only to the reviewed changes."))
                    if history.findings.isEmpty { Text(String(localized: "review.history.none", defaultValue: "No findings recorded for this project.")) }
                    ForEach(history.findings) { finding in
                        let loading = if case .loading(finding.id, _) = selection { true } else { false }
                        let stale = if case .stale(finding.id) = selection { true } else { false }
                        let loaded = if case let .loaded(detail, _) = selection, detail.id == finding.id { true } else { false }
                        let stateValue: String = loading
                            ? String(localized: "review.history.loading", defaultValue: "Reading history…")
                            : stale
                                ? Self.staleMessage
                                : loaded
                                    ? String(localized: "review.history.expanded", defaultValue: "Expanded")
                                    : ""
                        Divider()
                        Button {
                            focus = .finding(finding.id)
                            inspect(reader, history, finding)
                        } label: {
                            HStack {
                                Image(systemName: finding.blocking ? "exclamationmark.circle" : "text.magnifyingglass")
                                    .accessibilityHidden(true)
                                Text(finding.label).multilineTextAlignment(.leading)
                            }
                        }
                        .buttonStyle(.link)
                        .focused($focus, equals: .finding(finding.id))
                        .accessibilityIdentifier("review.history.finding.\(finding.id)")
                        .accessibilityLabel(Text(finding.spokenLabel(stale: stale)))
                        .accessibilityValue(Text(stateValue))
                        if finding.blocking || finding.status == .claimed {
                            Text(String(localized: "review.history.verify", defaultValue: "An independent reviewer must check the fix.")).foregroundStyle(.secondary)
                        }
                        if case .loading(finding.id, _) = selection {
                            ProgressView(String(localized: "review.history.loading", defaultValue: "Reading history…")).controlSize(.small)
                        } else if stale {
                            Text(Self.staleMessage).foregroundStyle(.secondary)
                        } else if case let .loaded(detail, sources) = selection, detail.id == finding.id {
                            events(detail, sources: sources)
                        }
                    }
                    if history.truncated > 0 { Text(String(localized: "review.history.more", defaultValue: "Some older records are omitted.")) }
                }
            }
            .padding(.leading, 12)
            .padding(.vertical, 8)
        } label: {
            Label(String(localized: "review.history.title", defaultValue: "Review history"), systemImage: "clock.arrow.circlepath")
                .fontWeight(.medium)
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .onChange(of: expanded) { _, value in if !value { content = .idle } }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            if expanded && !canRead { content = .idle }
        }
        .onDisappear { content = .idle }
    }

    private func events(_ detail: ReviewHistory.Detail, sources: [Int: String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(detail.history.indices.reversed(), id: \.self) { index in
                let event = detail.history[index]
                VStack(alignment: .leading, spacing: 4) {
                    Text([event.label, event.family.label, String(event.revision.prefix(10)), event.at].joined(separator: " · "))
                        .fontWeight(.medium)
                    if event.revision != detail.revision || event.diffDigest != detail.diffDigest {
                        Text(String(localized: "review.history.historical", defaultValue: "Earlier revision")).foregroundStyle(.secondary)
                    }
                    if let reason = event.reason { Text(verbatim: reason) }
                    if let next = event.supersededBy { Text(verbatim: "→ #\(next.prefix(8))") }
                    if !event.refs.isEmpty {
                        Text(String(localized: "review.history.evidence", defaultValue: "Evidence")).foregroundStyle(.secondary)
                        Text(verbatim: event.refs.joined(separator: "\n"))
                    }
                    if let path = event.path, let line = event.line {
                        Text(verbatim: "\(path):\(line)").font(.caption.monospaced())
                        if let source = sources[index] {
                            Text(String(localized: "review.history.source", defaultValue: "Committed source")).foregroundStyle(.secondary)
                            Text(verbatim: source).font(.caption.monospaced())
                        } else {
                            Text(String(localized: "review.history.inaccessible", defaultValue: "Committed source unavailable. Local edits may differ from this revision.")).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if detail.truncated > 0 { Text(String(localized: "review.history.more", defaultValue: "Some older records are omitted.")) }
        }
        .padding(.leading, 12)
    }

    private func read(_ family: ReviewHistory.Family) {
        guard canRead else { content = .unavailable(String(localized: "review.history.unavailable", defaultValue: "History unavailable. Check that Engine is installed and the repository allows local review history.")); return }
        let reader = ReviewHistoryReader(root: root, base: panel.mode == .branch ? panel.baseBranch : nil, author: family)
        let request = UUID()
        content = .reading(request)
        Task {
            let history = await Task.detached(priority: .userInitiated) { reader.summary() }.value
            guard case .reading(request) = content else { return }
            guard canRead, let history else { content = .unavailable(String(localized: "review.history.unavailable", defaultValue: "History unavailable. Check that Engine is installed and the repository allows local review history.")); return }
            content = .ready(reader, history, .none)
        }
    }

    nonisolated static var staleMessage: String {
        String(localized: "review.history.stale", defaultValue: "This review changed or the evidence is unavailable. Reload the history.")
    }

    private func inspect(_ reader: ReviewHistoryReader, _ history: ReviewHistory, _ finding: ReviewHistory.Finding) {
        guard canRead else { content = .unavailable(Self.staleMessage); return }
        let request = UUID()
        content = .ready(reader, history, .loading(finding.id, request))
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (ReviewHistory.Detail, [Int: String])? in
                guard let detail = reader.detail(finding, in: history) else { return nil }
                var snippets: [Int: String] = [:]
                if let index = detail.history.lastIndex(where: { $0.kind == "observed" }) {
                    snippets[index] = reader.source(detail.history[index], in: detail)
                }
                return (detail, snippets)
            }.value
            guard case .ready(_, _, .loading(finding.id, request)) = content else { return }
            guard canRead else { content = .unavailable(Self.staleMessage); return }
            guard let result else {
                content = .ready(reader, history, .stale(finding.id))
                return
            }
            content = .ready(reader, history, .loaded(result.0, result.1))
        }
    }
}

extension ReviewHistory.Finding {
    nonisolated func spokenLabel(stale: Bool) -> String {
        stale ? "#\(id.prefix(8)) · \(ReviewHistoryView.staleMessage)" : label
    }
}
