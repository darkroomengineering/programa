import SwiftUI

struct WorkspaceInfoTab: View {
    let store: CompanionStore
    let workspace: RemoteWorkspace
    let onRename: () -> Void
    let onClose: () -> Void

    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var isShipping = false
    @State private var stoppingPortPIDs: Set<Int> = []
    @State private var selectedArtifact: GlobalChatArtifactSummary?
    @State private var actionFeedback: String?

    private var artifacts: [GlobalChatArtifactSummary] {
        store.artifacts(for: workspace.id)
    }

    var body: some View {
        List {
            Section(String(localized: "workspaces.info.details", defaultValue: "Details")) {
                if let directory = workspace.directory, !directory.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "workspaces.info.directory", defaultValue: "Directory"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(verbatim: directory)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }

                if let repoRoot = workspace.repoRoot, !repoRoot.isEmpty, repoRoot != workspace.directory {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "workspaces.info.repoRoot", defaultValue: "Repository"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(verbatim: repoRoot)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }

                if let branch = workspace.gitBranch, !branch.isEmpty {
                    LabeledContent {
                        HStack(spacing: 6) {
                            Image(systemName: workspace.isWorktree ? "square.split.2x2" : "arrow.triangle.branch")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(verbatim: branch)
                                .font(.system(.footnote, design: .monospaced))
                            if workspace.isWorktree {
                                Text(String(localized: "workspaces.info.worktree", defaultValue: "Worktree"))
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    } label: {
                        Text(String(localized: "workspaces.info.branch", defaultValue: "Branch"))
                    }
                }

                LabeledContent(
                    String(localized: "workspaces.info.surfaces", defaultValue: "Panes"),
                    value: "\(workspace.surfaces.count)"
                )

                if workspace.isPinned {
                    LabeledContent {
                        Label(String(localized: "workspaces.pinned", defaultValue: "Pinned"), systemImage: "pin.fill")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } label: {
                        Text(String(localized: "workspaces.info.state", defaultValue: "State"))
                    }
                }
            }

            if let pr = workspace.pullRequest {
                Section(String(localized: "workspaces.info.pullRequest", defaultValue: "Pull Request")) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(verbatim: "\(pr.label) #\(pr.number)")
                                .font(.headline)
                            Spacer()
                            Text(pr.statusLabel)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(prStatusColor(pr.status).opacity(0.16), in: Capsule())
                                .foregroundStyle(prStatusColor(pr.status))
                        }

                        Label(pr.checksLabel, systemImage: prChecksSymbol(pr.checks))
                            .font(.subheadline)
                            .foregroundStyle(prChecksColor(pr.checks))

                        HStack(spacing: 10) {
                            if pr.canShip, let headSHA = pr.headSHA, store.canControlWorkspaces {
                                Button {
                                    shipPR(headSHA: headSHA)
                                } label: {
                                    if isShipping {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Label(
                                            String(localized: "workspaces.pr.ship", defaultValue: "Ship PR"),
                                            systemImage: "arrow.triangle.merge"
                                        )
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(isShipping)
                            }

                            if let urlString = pr.url, let url = URL(string: urlString) {
                                Button {
                                    openURL(url)
                                } label: {
                                    Label(
                                        String(localized: "workspaces.pr.openLink", defaultValue: "Open on GitHub"),
                                        systemImage: "arrow.up.right.square"
                                    )
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            if !workspace.ports.isEmpty {
                Section(String(localized: "workspaces.info.ports", defaultValue: "Listening Ports")) {
                    ForEach(workspace.ports) { port in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: ":\(port.port)")
                                    .font(.system(.body, design: .monospaced, weight: .semibold))
                                Text(String(
                                    localized: "workspaces.info.portDetail",
                                    defaultValue: "\(port.process) (PID \(port.pid))"
                                ))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if store.canManagePorts && store.canControlWorkspaces {
                                Button(role: .destructive) {
                                    stopPort(port)
                                } label: {
                                    if stoppingPortPIDs.contains(port.pid) {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Text(String(localized: "workspaces.info.stopPort", defaultValue: "Stop"))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(stoppingPortPIDs.contains(port.pid))
                            }
                        }
                    }
                }
            }

            if !artifacts.isEmpty {
                Section(String(localized: "workspaces.info.artifacts", defaultValue: "Published Artifacts")) {
                    ForEach(artifacts) { artifact in
                        Button {
                            if store.canUseGlobalChat {
                                selectedArtifact = artifact
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Label(artifact.title, systemImage: "doc.text")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(verbatim: "v\(artifact.latestVersion)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                if let summary = artifact.summary, !summary.isEmpty {
                                    Text(verbatim: summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Text(artifact.updatedAt, format: .dateTime.month().day().hour().minute())
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 2)
                        }
                        .disabled(!store.canUseGlobalChat)
                    }
                }
            }

            Section(String(localized: "workspaces.info.actions", defaultValue: "Workspace Actions")) {
                if let referenceID = workspace.referenceID {
                    MacWorkspaceShareLink(referenceID: referenceID)
                }
                if store.canControlWorkspaces {
                    Button(action: onRename) {
                        Label(String(localized: "workspaces.renameMenu", defaultValue: "Rename…"), systemImage: "pencil")
                    }
                    if !workspace.isPinned {
                        Button(role: .destructive, action: onClose) {
                            Label(String(localized: "workspaces.closeMenu", defaultValue: "Close Workspace…"), systemImage: "xmark.circle")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            await store.refreshWorkspaces()
        }
        .sheet(item: $selectedArtifact) { artifact in
            ArtifactReaderSheet(
                artifact: artifact,
                isVisible: scenePhase == .active,
                request: store.global,
                onClose: { selectedArtifact = nil }
            )
        }
        .alert(
            String(localized: "workspaces.info.notice", defaultValue: "Workspace"),
            isPresented: Binding(
                get: { actionFeedback != nil },
                set: { if !$0 { actionFeedback = nil } }
            )
        ) {
            Button(String(localized: "common.ok", defaultValue: "OK"), role: .cancel) { actionFeedback = nil }
        } message: {
            if let actionFeedback {
                Text(actionFeedback)
            }
        }
    }

    private func shipPR(headSHA: String) {
        guard !isShipping else { return }
        isShipping = true
        Task {
            let response = await store.shipPR(workspaceID: workspace.id, headSHA: headSHA)
            isShipping = false
            switch response {
            case .snapshot, .inputDelivered:
                actionFeedback = String(localized: "workspaces.pr.shippedNotice", defaultValue: "Asked the agent to ship this pull request.")
            case let .failure(issue):
                actionFeedback = issue.label
            default:
                break
            }
        }
    }

    private func stopPort(_ port: RemotePort) {
        guard !stoppingPortPIDs.contains(port.pid) else { return }
        stoppingPortPIDs.insert(port.pid)
        Task {
            let response = await store.stopPort(workspaceID: workspace.id, pid: port.pid)
            stoppingPortPIDs.remove(port.pid)
            if case let .failure(issue) = response {
                actionFeedback = issue.label
            }
        }
    }

    private func prStatusColor(_ status: RemotePullRequest.Status) -> Color {
        switch status {
        case .open: .green
        case .draft: .secondary
        case .merged: .purple
        case .closed: .red
        }
    }

    private func prChecksColor(_ checks: RemotePullRequest.Checks) -> Color {
        switch checks {
        case .pass: .green
        case .fail: .red
        case .pending: .orange
        case .unknown: .secondary
        }
    }

    private func prChecksSymbol(_ checks: RemotePullRequest.Checks) -> String {
        switch checks {
        case .pass: "checkmark.circle.fill"
        case .fail: "xmark.circle.fill"
        case .pending: "clock.fill"
        case .unknown: "questionmark.circle"
        }
    }
}
