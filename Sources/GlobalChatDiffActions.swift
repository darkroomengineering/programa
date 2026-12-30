import CryptoKit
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
        case revert(path: String, revision: String)
    }

    /// The phone's share of the response: at most this many comments, each cut to this size, so the diff and its
    /// comments together stay under `MobileChatWire.maximumResponseBytes`.
    static let maximumComments = 40
    static let maximumCommentBytes = 400
    static let maximumCommentPathBytes = 400
    static let maximumPathBytes = 1_024
    static let maximumLine = 10_000_000

    /// What the phone calls a worktree: a digest, so its path stays on the Mac.
    nonisolated static func worktreeID(_ root: String) -> String {
        SHA256.hash(data: Data(root.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The terminal's diff with the pending review comments, `.unavailable` once sharing or privacy changed, or
    /// `.stale` when the terminal went to another worktree meanwhile.
    static func diff(
        workspaceID: UUID,
        surfaceID: UUID,
        workspaces: GlobalWorkspaceAccess,
        isAuthorized: GlobalChatAuthorization,
        mode: ReviewDiffMode = .uncommitted,
        baseBranch: String = ""
    ) async -> GlobalChatResponse {
        guard let directory = workspaces.diffDirectory(workspaceID: workspaceID, surfaceID: surfaceID) else {
            return .failure(.unavailable)
        }
        let root = ReviewDiffProber.worktreeRoot(containing: directory)
        // An open panel follows the agent's turns; the phone is the only one looking at a review no pane shows.
        let unopened = mode == .uncommitted
            ? root.flatMap {
                workspaces.reviewWorkspace(workspaceID: workspaceID, surfaceID: surfaceID)?
                    .terminalPanel(for: surfaceID)?.unopenedReviews[$0]
            }
            : nil
        let request = unopened?.beginDiffRequest()
        // Git runs off the main actor; a slow repository must not freeze the app.
        let (snapshot, built) = await Task.detached(priority: .userInitiated) {
            let snapshot = ReviewDiffProber.diffSnapshot(
                directory: root ?? directory, mode: mode, baseBranch: baseBranch, inspectUntracked: true
            )
            return (snapshot, GlobalChatDiffBuilder.build(workspaceID: workspaceID, surfaceID: surfaceID, snapshot: snapshot))
        }.value
        var diff = built
        // Sharing or the terminal's privacy may have changed while git ran.
        guard await isAuthorized(),
              let currentDirectory = workspaces.diffDirectory(workspaceID: workspaceID, surfaceID: surfaceID) else {
            return .failure(.unavailable)
        }
        guard ReviewDiffProber.worktreeRoot(containing: currentDirectory) == root else { return .failure(.stale) }
        if let actual = snapshot.repositoryRoot, actual != root { return .failure(.stale) }
        // The folder may have changed inside the worktree, and a later request may have been answered first.
        if let unopened, let request, currentDirectory == directory {
            unopened.apply(snapshot: snapshot, generation: request)
        }
        if let root, let workspace = workspaces.reviewWorkspace(workspaceID: workspaceID, surfaceID: surfaceID) {
            diff.worktree = worktreeID(root)
            let panel = reviewPanel(in: workspace, surfaceID: surfaceID, root: root, mode: mode)
            diff.comments = (panel?.comments ?? []).filter { $0.filePath.utf8.count <= maximumCommentPathBytes }
                .prefix(maximumComments).map {
                    .init(
                        id: $0.id, filePath: $0.filePath, startLine: $0.startLine, endLine: $0.endLine,
                        text: GlobalWorkspaceAccess.revealed($0.text, limit: maximumCommentBytes), isStale: $0.isStale
                    )
                }
        }
        return .diff(diff)
    }

    /// Bridges a versioned `.programa/recaps/<slug>` artifact into the `GlobalChatDiff`
    /// format rendered by iOS `GlobalChatDiffView` and Android `DiffScreen`.
    /// When `fromVersion` is `nil` or `<= 0`, diffs against empty (`0`) so every line of
    /// `toVersion` (or latest when `toVersion` is `nil`) is returned as `+` lines.
    nonisolated static func artifactDiff(
        repoRoot: URL,
        slug: String,
        fromVersion: Int? = nil,
        toVersion: Int? = nil,
        workspaceID: UUID,
        surfaceID: UUID
    ) -> GlobalChatDiff? {
        let resolvedFrom = fromVersion.flatMap { $0 > 0 ? $0 : nil } ?? 0
        guard let diff = try? UltronArtifactStore.diff(
            repoRoot: repoRoot,
            slug: slug,
            fromVersion: resolvedFrom,
            toVersion: toVersion
        ) else {
            return nil
        }
        return diff.toGlobalChatDiff(workspaceID: workspaceID, surfaceID: surfaceID)
    }

    /// `worktree` names the diff the phone acted on. Another one than the terminal's changes nothing; an older phone
    /// names none and acts on the terminal's worktree.
    static func perform(
        _ action: Action, worktree: String? = nil, workspaceID: UUID, surfaceID: UUID, workspaces: GlobalWorkspaceAccess,
        isAuthorized: GlobalChatAuthorization, allowsTyping: @MainActor () -> Bool
    ) async -> GlobalChatResponse {
        guard await isAuthorized(),
              let directory = workspaces.diffDirectory(workspaceID: workspaceID, surfaceID: surfaceID),
              let workspace = workspaces.reviewWorkspace(workspaceID: workspaceID, surfaceID: surfaceID)
        else { return .failure(.unavailable) }
        let root = ReviewDiffProber.worktreeRoot(containing: directory)
        if let worktree, root.map(worktreeID) != worktree { return .failure(.stale) }
        let panel = root.flatMap { reviewPanel(in: workspace, surfaceID: surfaceID, root: $0) }
        switch action {
        case let .comment(path, startLine, endLine, text):
            guard isValidPath(path), path.utf8.count <= maximumCommentPathBytes, startLine > 0, endLine >= startLine, endLine <= maximumLine,
                  isValidText(text) else { return .failure(.invalid) }
            guard let root,
                  let panel = panel ?? makeReviewPanel(in: workspace, surfaceID: surfaceID, root: root, directory: directory) else {
                return .failure(.unavailable)
            }
            guard panel.comments.count < maximumComments,
                  (try? panel.addComment(filePath: path, startLine: startLine, endLine: endLine, text: text)) != nil
            else { return .failure(.invalid) }
        case let .removeComment(id):
            guard let panel, panel.removeComment(id: id) else {
                return .failure(.stale)
            }
        case .send:
            guard let panel else { return .failure(.stale) }
            guard allowsTyping(), !hasUnsentInput(workspace, surfaceID) else { return .failure(.busy) }
            switch panel.sendPendingComments() {
            case .success: break
            case .failure(.worktreeChanged): return .failure(.stale)
            case .failure(.awaitingApproval): return .failure(.busy)
            case .failure: return .failure(.unavailable)
            }
        case let .askToFix(path):
            guard isValidPath(path) else { return .failure(.invalid) }
            let own = panel?.comments.filter { $0.filePath == path } ?? []
            let text = ReviewCommentSerializer.serialize(
                comments: own, preamble: "Please fix your changes in \(path). Review comments"
            )
            let message = text.isEmpty ? "Please review and fix your changes in \(path)." : text
            guard allowsTyping(), !hasUnsentInput(workspace, surfaceID) else { return .failure(.busy) }
            switch workspace.sendReviewComments(sourceSurfaceId: surfaceID, text: message) {
            case .sent: own.forEach { _ = panel?.removeComment(id: $0.id) }
            case .failed(.awaitingApproval): return .failure(.busy)
            case .failed: return .failure(.unavailable)
            }
        case let .revert(path, revision):
            guard isValidPath(path), revision.utf8.count <= 64 else { return .failure(.invalid) }
            guard let root else { return .failure(.stale) }
            let result = await Task.detached(priority: .userInitiated) {
                revert(path: path, revision: revision, directory: root)
            }.value
            guard result == .reverted else { return .failure(result == .changed ? .stale : .unavailable) }
            panel?.refresh()
        }
        if let root, let terminal = workspace.terminalPanel(for: surfaceID),
           terminal.unopenedReviews[root]?.comments.isEmpty == true { terminal.unopenedReviews[root] = nil }
        return await diff(workspaceID: workspaceID, surfaceID: surfaceID, workspaces: workspaces, isAuthorized: isAuthorized)
    }

    /// The matching-mode review of the terminal in the worktree `root`, the one whose diff the phone shows: the open
    /// panel, else the one no pane shows yet. A panel the person opened before the terminal went to another
    /// worktree keeps showing the first one, so its comments are not this diff's.
    private static func reviewPanel(
        in workspace: Workspace, surfaceID: UUID, root: String, mode: ReviewDiffMode = .uncommitted
    ) -> ReviewPanel? {
        workspace.panels.values.lazy.compactMap { $0 as? ReviewPanel }
            .first {
                $0.sourceSurfaceId == surfaceID && $0.mode == mode && $0.reviewedWorktree == root
                    && ReviewDiffProber.worktreeRoot(containing: $0.directory) == root
            }
            ?? (mode == .uncommitted ? workspace.terminalPanel(for: surfaceID)?.unopenedReviews[root] : nil)
    }

    /// Whether the person has typed something in the terminal that was not sent. Sending would paste into it.
    private static func hasUnsentInput(_ workspace: Workspace, _ surfaceID: UUID) -> Bool {
        workspace.terminalPanel(for: surfaceID)?.surface.draftGate.draft != nil
    }

    /// The review the comments live on. When agents may open the panel it opens beside the terminal without taking
    /// focus, the way `review.open` does without `focus`. Otherwise nothing opens: the terminal keeps the review
    /// until the person opens it.
    private static func makeReviewPanel(
        in workspace: Workspace, surfaceID: UUID, root: String, directory: String
    ) -> ReviewPanel? {
        if ReviewPanelSettings.current().allowsAgentOpen,
           let panel = workspace.newReviewSplit(from: surfaceID, orientation: .horizontal, focus: false) { return panel }
        return workspace.terminalPanel(for: surfaceID).map { workspace.unopenedReview(for: $0, root: root, directory: directory) }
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

    enum RevertResult { case reverted, changed, failed }

    /// Restores one tracked, modified or deleted file to the last commit. The path must be a file of the current
    /// diff and still carry the changes `revision` names, so nothing outside the terminal's repository, and
    /// nothing the phone did not show, is ever touched.
    nonisolated static func revert(path: String, revision: String, directory: String) -> RevertResult {
        let snapshot = ReviewDiffProber.diffSnapshot(directory: directory, mode: .uncommitted, baseBranch: "", inspectUntracked: false)
        guard snapshot.error == nil, let root = snapshot.repositoryRoot,
              case let matches = snapshot.files.filter({ GlobalWorkspaceAccess.revealed($0.displayPath, limit: 1024) == path }),
              matches.count == 1, let file = matches.first,
              file.status == .modified || file.status == .deleted,
              file.notDiffableReason != .newUntrackedFile else { return .failed }
        guard root == directory, ReviewDiffProber.worktreeRoot(containing: root) == directory,
              GlobalChatDiffBuilder.revision(of: file) == revision else { return .changed }
        let result = CanonicalSubprocessRunner.runAutomaticGit(
            arguments: [
                "-c", "core.hooksPath=/dev/null", "--literal-pathspecs",
                "restore", "--source=HEAD", "--staged", "--worktree", "--", file.displayPath
            ],
            currentDirectory: root, timeout: 10, stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024
        )
        return result.exitStatus == 0 && result.outcome == .exited ? .reverted : .failed
    }
}
