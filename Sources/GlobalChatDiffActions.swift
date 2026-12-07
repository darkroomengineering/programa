import Foundation

/// What the phone can do from its diff: comment on a line, send the comments, ask the agent to fix a file, and
/// revert a file. Comments are the Review panel's own `ReviewComment`s, so a phone comment and a Mac comment are
/// one list. Every answer is the refreshed diff.
@MainActor
enum GlobalChatDiffActions {
    enum Action {
        case comment(path: String, startLine: Int, endLine: Int, text: String)
        case removeComment(UUID)
        case send
        case askToFix(path: String)
        case revert(path: String)
    }

    static let maximumComments = 100
    static let maximumCommentBytes = 2_000
    static let maximumPathBytes = 1_024
    static let maximumLine = 10_000_000

    /// The terminal's diff with the pending review comments, or `.unavailable` once sharing or privacy changed.
    static func diff(
        workspaceID: UUID, surfaceID: UUID, workspaces: GlobalWorkspaceAccess, isAuthorized: GlobalChatAuthorization
    ) async -> GlobalChatResponse {
        guard let directory = workspaces.diffDirectory(workspaceID: workspaceID, surfaceID: surfaceID) else {
            return .failure(.unavailable)
        }
        // Git runs off the main actor; a slow repository must not freeze the app.
        var diff = await Task.detached(priority: .userInitiated) {
            GlobalChatDiffBuilder.build(
                workspaceID: workspaceID, surfaceID: surfaceID,
                snapshot: ReviewDiffProber.diffSnapshot(
                    directory: directory, mode: .uncommitted, baseBranch: "", inspectUntracked: false
                )
            )
        }.value
        // Sharing or the terminal's privacy may have changed while git ran.
        guard await isAuthorized(), workspaces.diffDirectory(workspaceID: workspaceID, surfaceID: surfaceID) != nil else {
            return .failure(.unavailable)
        }
        if let workspace = workspaces.reviewWorkspace(workspaceID: workspaceID, surfaceID: surfaceID),
           let panel = reviewPanel(in: workspace, surfaceID: surfaceID) {
            diff.comments = panel.comments.prefix(maximumComments).map {
                .init(
                    id: $0.id, filePath: $0.filePath, startLine: $0.startLine, endLine: $0.endLine,
                    text: $0.text, isStale: $0.isStale
                )
            }
        }
        return .diff(diff)
    }

    static func perform(
        _ action: Action, workspaceID: UUID, surfaceID: UUID, workspaces: GlobalWorkspaceAccess,
        isAuthorized: GlobalChatAuthorization, allowsTyping: @MainActor () -> Bool
    ) async -> GlobalChatResponse {
        guard await isAuthorized(),
              let directory = workspaces.diffDirectory(workspaceID: workspaceID, surfaceID: surfaceID),
              let workspace = workspaces.reviewWorkspace(workspaceID: workspaceID, surfaceID: surfaceID)
        else { return .failure(.unavailable) }
        switch action {
        case let .comment(path, startLine, endLine, text):
            guard isValidPath(path), startLine > 0, endLine >= startLine, endLine <= maximumLine,
                  isValidText(text) else { return .failure(.invalid) }
            guard let panel = reviewPanel(in: workspace, surfaceID: surfaceID)
                ?? makeReviewPanel(in: workspace, surfaceID: surfaceID) else { return .failure(.unavailable) }
            guard panel.comments.count < maximumComments,
                  (try? panel.addComment(filePath: path, startLine: startLine, endLine: endLine, text: text)) != nil
            else { return .failure(.invalid) }
        case let .removeComment(id):
            guard let panel = reviewPanel(in: workspace, surfaceID: surfaceID), panel.removeComment(id: id) else {
                return .failure(.stale)
            }
        case .send:
            guard let panel = reviewPanel(in: workspace, surfaceID: surfaceID) else { return .failure(.stale) }
            guard allowsTyping() else { return .failure(.unavailable) }
            switch panel.sendPendingComments() {
            case .success: break
            case .failure(.awaitingApproval): return .failure(.busy)
            case .failure: return .failure(.unavailable)
            }
        case let .askToFix(path):
            guard isValidPath(path) else { return .failure(.invalid) }
            let panel = reviewPanel(in: workspace, surfaceID: surfaceID)
            let own = panel?.comments.filter { $0.filePath == path } ?? []
            let text = ReviewCommentSerializer.serialize(
                comments: own, preamble: "Please fix your changes in \(path). Review comments"
            )
            let message = text.isEmpty ? "Please review and fix your changes in \(path)." : text
            guard allowsTyping() else { return .failure(.unavailable) }
            switch workspace.sendReviewComments(sourceSurfaceId: surfaceID, text: message) {
            case .sent: own.forEach { _ = panel?.removeComment(id: $0.id) }
            case .failed(.awaitingApproval): return .failure(.busy)
            case .failed: return .failure(.unavailable)
            }
        case let .revert(path):
            guard isValidPath(path) else { return .failure(.invalid) }
            let done = await Task.detached(priority: .userInitiated) { revert(path: path, directory: directory) }.value
            guard done else { return .failure(.unavailable) }
            reviewPanel(in: workspace, surfaceID: surfaceID)?.refresh()
        }
        return await diff(workspaceID: workspaceID, surfaceID: surfaceID, workspaces: workspaces, isAuthorized: isAuthorized)
    }

    private static func reviewPanel(in workspace: Workspace, surfaceID: UUID) -> ReviewPanel? {
        workspace.panels.values.lazy.compactMap { $0 as? ReviewPanel }.first { $0.sourceSurfaceId == surfaceID }
    }

    /// The Review panel the comments live on. Opened beside the terminal without taking focus, the way
    /// `review.open` does without `focus`.
    private static func makeReviewPanel(in workspace: Workspace, surfaceID: UUID) -> ReviewPanel? {
        guard let panel = workspace.newReviewSplit(from: surfaceID, orientation: .horizontal, focus: false) else { return nil }
        panel.refresh()
        return panel
    }

    nonisolated static func isValidPath(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= maximumPathBytes, !path.hasPrefix("/"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == ".." || $0 == "." || $0.isEmpty }
    }

    nonisolated static func isValidText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && text.utf8.count <= maximumCommentBytes
            && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" }
    }

    /// Restores one tracked, modified or deleted file to the last commit. The path must be a file of the current
    /// diff, so nothing outside the terminal's repository (or outside the changes shown) is ever touched.
    nonisolated static func revert(path: String, directory: String) -> Bool {
        let snapshot = ReviewDiffProber.diffSnapshot(directory: directory, mode: .uncommitted, baseBranch: "", inspectUntracked: false)
        guard snapshot.error == nil, let root = snapshot.repositoryRoot,
              let file = snapshot.files.first(where: { $0.displayPath == path }),
              file.status == .modified || file.status == .deleted,
              file.notDiffableReason != .newUntrackedFile else { return false }
        let result = CanonicalSubprocessRunner.runAutomaticGit(
            arguments: [
                "-c", "core.hooksPath=/dev/null", "--literal-pathspecs",
                "restore", "--source=HEAD", "--staged", "--worktree", "--", path
            ],
            currentDirectory: root, timeout: 10, stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024
        )
        return result.exitStatus == 0 && result.outcome == .exited
    }
}
