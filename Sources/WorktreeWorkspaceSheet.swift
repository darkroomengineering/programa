import AppKit
import SwiftUI

struct WorktreeGitHubIssue: Identifiable, Hashable, Codable, Sendable {
    let number: Int
    let title: String
    let url: String

    var id: Int { number }

    var suggestedBranchName: String {
        WorktreeIssueReference.slugifiedBranchName(prefix: "issue-\(number)", title: title)
    }

    var suggestedAgentPrompt: String {
        "Work on GitHub issue #\(number): \(title) (\(url))"
    }
}

struct WorktreeWorkspaceSheetResult: Sendable {
    let branch: String
    let initialAgentPrompt: String?

    var initialTerminalInput: String? {
        guard let initialAgentPrompt else { return nil }
        return WorktreeIssueReference.shellCommandForAgentPrompt(initialAgentPrompt)
    }
}

enum WorktreeIssueReference {
    struct ParsedIssue: Equatable, Sendable {
        let branchName: String
        let agentPrompt: String
    }

    static func parse(_ rawInput: String, loadedIssues: [WorktreeGitHubIssue] = []) -> ParsedIssue? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Match "#123" or "123"
        let strippedHash = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        if let number = Int(strippedHash), number > 0, strippedHash.allSatisfy(\.isNumber) {
            if let match = loadedIssues.first(where: { $0.number == number }) {
                return ParsedIssue(
                    branchName: match.suggestedBranchName,
                    agentPrompt: match.suggestedAgentPrompt
                )
            }
            return ParsedIssue(
                branchName: "issue-\(number)",
                agentPrompt: "Work on GitHub issue #\(number)"
            )
        }

        // Match GitHub issue URL: https://github.com/owner/repo/issues/123
        if let url = URL(string: trimmed),
           let host = url.host?.lowercased(),
           host == "github.com" || host == "www.github.com" {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 4, parts[2] == "issues", let number = Int(parts[3]), number > 0 {
                let normalizedURL = trimmed.lowercased()
                if let match = loadedIssues.first(where: { $0.number == number && $0.url.lowercased() == normalizedURL }) {
                    return ParsedIssue(
                        branchName: match.suggestedBranchName,
                        agentPrompt: match.suggestedAgentPrompt
                    )
                }
                return ParsedIssue(
                    branchName: "issue-\(number)",
                    agentPrompt: "Work on GitHub issue #\(number) (\(trimmed))"
                )
            }
        }

        // Match Linear URL: https://linear.app/<team>/issue/<KEY-123>/<optional-slug>
        if let url = URL(string: trimmed),
           let host = url.host?.lowercased(),
           host == "linear.app" || host.hasSuffix(".linear.app") {
            let parts = url.pathComponents.filter { $0 != "/" }
            if let issueIndex = parts.firstIndex(of: "issue"), issueIndex + 1 < parts.count {
                let key = parts[issueIndex + 1]
                let slug = issueIndex + 2 < parts.count ? parts[issueIndex + 2] : nil
                let branch = slugifiedBranchName(prefix: key.lowercased(), title: slug)
                return ParsedIssue(
                    branchName: branch,
                    agentPrompt: "Work on Linear issue \(key) (\(trimmed))"
                )
            }
        }

        // Match Linear key like "ENG-123"
        let linearParts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
        if linearParts.count == 2,
           linearParts[0].count >= 2, linearParts[0].count <= 10,
           linearParts[0].allSatisfy({ $0.isASCII && $0.isLetter }),
           !linearParts[1].isEmpty,
           linearParts[1].allSatisfy(\.isNumber) {
            let key = trimmed.uppercased()
            return ParsedIssue(
                branchName: key.lowercased(),
                agentPrompt: "Work on Linear issue \(key)"
            )
        }

        return nil
    }

    static func slugifiedBranchName(prefix: String, title: String?, maxSlugLength: Int = 36) -> String {
        let cleanPrefix = slugifySegment(prefix, maxLength: 32)
        let basePrefix = cleanPrefix.isEmpty ? "issue" : cleanPrefix
        guard let title, !title.isEmpty else { return basePrefix }
        let titleSlug = slugifySegment(title, maxLength: maxSlugLength)
        guard !titleSlug.isEmpty else { return basePrefix }
        return "\(basePrefix)-\(titleSlug)"
    }

    private static func slugifySegment(_ text: String, maxLength: Int) -> String {
        var result = ""
        var previousWasHyphen = false
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                result.unicodeScalars.append(scalar)
                previousWasHyphen = false
            } else if !previousWasHyphen && !result.isEmpty {
                result.append("-")
                previousWasHyphen = true
            }
        }
        while result.hasSuffix("-") {
            result.removeLast()
        }
        if result.count <= maxLength {
            return result
        }
        let cutoff = result.index(result.startIndex, offsetBy: maxLength)
        var truncated = String(result[..<cutoff])
        if let lastHyphen = truncated.lastIndex(of: "-"),
           truncated.distance(from: truncated.startIndex, to: lastHyphen) >= maxLength / 2 {
            truncated = String(truncated[..<lastHyphen])
        }
        while truncated.hasSuffix("-") {
            truncated.removeLast()
        }
        return truncated
    }

    static func shellCommandForAgentPrompt(_ prompt: String) -> String? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let escaped = trimmed.replacingOccurrences(of: "'", with: "'\\''")
        return "claude '\(escaped)'\n"
    }
}

enum WorktreeGitHubIssueLoader {
    enum LoadState: Equatable, Sendable {
        case loading
        case loaded([WorktreeGitHubIssue])
        case unavailable
    }

    private static let stdoutLimit = 2 * 1024 * 1024
    private static let stderrLimit = 512 * 1024

    nonisolated static func loadOpenIssues(repoRoot: String) async -> LoadState {
        await Task.detached(priority: .utility) {
            let remoteResult = CanonicalSubprocessRunner.runAutomaticGit(
                arguments: ["remote", "-v"],
                currentDirectory: repoRoot,
                timeout: 5.0,
                stdoutLimit: stdoutLimit,
                stderrLimit: stderrLimit
            )
            guard !remoteResult.timedOut,
                  remoteResult.exitStatus == 0,
                  let remoteStdout = remoteResult.stdout,
                  !GitMetadataProber.githubRepositorySlugs(fromGitRemoteVOutput: remoteStdout).isEmpty else {
                return LoadState.unavailable
            }

            let ghResult = CanonicalSubprocessRunner.run(
                executable: "gh",
                arguments: ["issue", "list", "--limit", "20", "--json", "number,title,url"],
                currentDirectory: repoRoot,
                timeout: 8.0,
                stdoutLimit: stdoutLimit,
                stderrLimit: stderrLimit,
                environmentOverrides: CanonicalSubprocessRunner.automaticGitEnvironment
            )
            guard !ghResult.timedOut,
                  ghResult.executionError == nil,
                  ghResult.exitStatus == 0,
                  let stdout = ghResult.stdout,
                  let data = stdout.data(using: .utf8),
                  let issues = try? JSONDecoder().decode([WorktreeGitHubIssue].self, from: data) else {
                return LoadState.unavailable
            }
            return LoadState.loaded(issues)
        }.value
    }
}

private struct WorktreeWorkspaceSheetView: View {
    let repoRoot: String
    let repoName: String
    let onCancel: () -> Void
    let onSubmit: (WorktreeWorkspaceSheetResult) -> Void

    @State private var issueQuery: String = ""
    @State private var branchName: String = ""
    @State private var initialAgentPrompt: String = ""
    @State private var selectedIssueNumber: Int?
    @State private var issueLoadState: WorktreeGitHubIssueLoader.LoadState = .loading
    @FocusState private var isBranchFieldFocused: Bool

    private var loadedIssues: [WorktreeGitHubIssue] {
        if case .loaded(let issues) = issueLoadState {
            return issues
        }
        return []
    }

    private var filteredIssues: [WorktreeGitHubIssue] {
        let query = issueQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return loadedIssues }
        let strippedQuery = query.hasPrefix("#") ? String(query.dropFirst()) : query
        return loadedIssues.filter { issue in
            String(issue.number).contains(strippedQuery) ||
            issue.title.lowercased().contains(query)
        }
    }

    private var parsedManualIssue: WorktreeIssueReference.ParsedIssue? {
        WorktreeIssueReference.parse(issueQuery, loadedIssues: loadedIssues)
    }

    private var trimmedBranch: String {
        branchName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "worktreeSheet.title", defaultValue: "New Worktree Workspace"))
                    .font(.headline)
                Text(repoName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "worktreeSheet.fromIssue.label", defaultValue: "From Issue (GitHub # or URL)"))
                    .font(.subheadline.weight(.medium))

                HStack(spacing: 6) {
                    TextField(
                        String(
                            localized: "worktreeSheet.fromIssue.placeholder",
                            defaultValue: "#123, GitHub issue URL, or Linear URL"
                        ),
                        text: $issueQuery
                    )
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        applyManualIssueIfPresent()
                    }

                    if parsedManualIssue != nil {
                        Button(String(localized: "worktreeSheet.fromIssue.apply", defaultValue: "Use")) {
                            applyManualIssueIfPresent()
                        }
                        .controlSize(.regular)
                    }
                }

                switch issueLoadState {
                case .loading:
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(String(
                            localized: "worktreeSheet.fromIssue.loading",
                            defaultValue: "Loading open GitHub issues…"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                case .loaded(let issues) where !issues.isEmpty:
                    if filteredIssues.isEmpty {
                        Text(String(
                            localized: "worktreeSheet.fromIssue.noMatches",
                            defaultValue: "No open issues match your filter."
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(filteredIssues) { issue in
                                    Button {
                                        selectIssue(issue)
                                    } label: {
                                        HStack(spacing: 8) {
                                            Text("#\(issue.number)")
                                                .font(.caption.monospacedDigit().weight(.semibold))
                                                .foregroundStyle(.secondary)
                                                .frame(minWidth: 40, alignment: .leading)
                                            Text(issue.title)
                                                .font(.callout)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            Spacer(minLength: 0)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .fill(
                                                    selectedIssueNumber == issue.number
                                                        ? Color.accentColor.opacity(0.18)
                                                        : Color.clear
                                                )
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(4)
                        }
                        .frame(maxHeight: 144)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
                        )
                    }
                case .loaded, .unavailable:
                    EmptyView()
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "worktreeSheet.branch.label", defaultValue: "Branch"))
                    .font(.subheadline.weight(.medium))
                TextField(
                    String(localized: "alert.newWorktreeWorkspace.placeholder", defaultValue: "feature/my-branch"),
                    text: $branchName
                )
                .textFieldStyle(.roundedBorder)
                .focused($isBranchFieldFocused)
                .onSubmit {
                    submitIfValid()
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "worktreeSheet.prompt.label", defaultValue: "Initial Agent Prompt (Optional)"))
                    .font(.subheadline.weight(.medium))
                TextField(
                    String(
                        localized: "worktreeSheet.prompt.placeholder",
                        defaultValue: "Work on GitHub issue #123: …"
                    ),
                    text: $initialAgentPrompt,
                    axis: .vertical
                )
                .lineLimit(2...4)
                .textFieldStyle(.roundedBorder)
            }

            HStack {
                Spacer()
                Button(String(localized: "alert.newWorktreeWorkspace.cancel", defaultValue: "Cancel")) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Button(String(localized: "alert.newWorktreeWorkspace.create", defaultValue: "Create")) {
                    submitIfValid()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedBranch.isEmpty)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 480)
        .task(id: repoRoot) {
            issueLoadState = .loading
            issueLoadState = await WorktreeGitHubIssueLoader.loadOpenIssues(repoRoot: repoRoot)
        }
        .onAppear {
            isBranchFieldFocused = true
        }
    }

    private func selectIssue(_ issue: WorktreeGitHubIssue) {
        selectedIssueNumber = issue.number
        branchName = issue.suggestedBranchName
        initialAgentPrompt = issue.suggestedAgentPrompt
    }

    private func applyManualIssueIfPresent() {
        guard let parsed = parsedManualIssue else { return }
        branchName = parsed.branchName
        initialAgentPrompt = parsed.agentPrompt
    }

    private func submitIfValid() {
        guard !trimmedBranch.isEmpty else { return }
        let trimmedPrompt = initialAgentPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        onSubmit(
            WorktreeWorkspaceSheetResult(
                branch: trimmedBranch,
                initialAgentPrompt: trimmedPrompt.isEmpty ? nil : trimmedPrompt
            )
        )
    }
}

@MainActor
enum WorktreeWorkspaceSheetController {
    private final class RetainedSheetState {
        var panel: NSPanel?
    }

    static func present(
        repoRoot: String,
        parentWindow: NSWindow? = nil,
        completion: @escaping (WorktreeWorkspaceSheetResult?) -> Void
    ) {
        let resolvedParentWindow = parentWindow ?? NSApp.keyWindow
        let state = RetainedSheetState()
        let repoName = GitWorktreeManager.repoName(forRepoRoot: repoRoot)

        var didComplete = false
        func finish(_ result: WorktreeWorkspaceSheetResult?) {
            guard !didComplete else { return }
            didComplete = true
            if let panel = state.panel {
                if let resolvedParentWindow, panel.isSheet {
                    resolvedParentWindow.endSheet(panel)
                } else {
                    panel.orderOut(nil)
                    NSApp.stopModal()
                }
                state.panel = nil
            }
            completion(result)
        }

        let rootView = WorktreeWorkspaceSheetView(
            repoRoot: repoRoot,
            repoName: repoName,
            onCancel: { finish(nil) },
            onSubmit: { result in finish(result) }
        )

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.safeAreaRegions = []
        let fittingSize = hostingView.fittingSize
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: max(480, fittingSize.width), height: max(260, fittingSize.height))),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.contentView = hostingView
        panel.title = String(localized: "worktreeSheet.title", defaultValue: "New Worktree Workspace")
        panel.isReleasedWhenClosed = false
        state.panel = panel

        if let resolvedParentWindow {
            resolvedParentWindow.beginSheet(panel) { _ in
                if !didComplete {
                    didComplete = true
                    state.panel = nil
                    completion(nil)
                }
            }
        } else {
            panel.center()
            NSApp.runModal(for: panel)
            if !didComplete {
                didComplete = true
                state.panel = nil
                completion(nil)
            }
        }
    }
}
