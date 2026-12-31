using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace Programa;

/// <summary>The phone's diff of a terminal and what it can do from it, as macOS's GlobalChatDiffActions: comment on a
/// line, send the comments, ask the agent to fix a file, revert a file. Comments are the Review panel's own, or wait on
/// the terminal until one opens, so a phone comment and a PC comment are one list. Every answer is the refreshed diff; git runs off the UI thread.</summary>
public sealed partial class MainWindow
{
    internal static bool IsDiffRequest(GlobalChatRequest request) => request is GlobalChatRequest.Diff or GlobalChatRequest.ReviewComment
        or GlobalChatRequest.ReviewRemoveComment or GlobalChatRequest.ReviewSend or GlobalChatRequest.AskToFix or GlobalChatRequest.RevertFile;

    /// <summary>Answers a diff request. <paramref name="shared"/> is asked again after git runs, since sharing may change
    /// meanwhile; <paramref name="allowsTyping"/> before anything is typed into the terminal.</summary>
    internal static async Task<GlobalChatResponse> HandleDiffAsync(GlobalChatRequest request, Func<bool> shared, Func<bool> allowsTyping)
    {
        var (workspaceId, surfaceId, worktree) = request switch
        {
            GlobalChatRequest.Diff value => (value.WorkspaceId, value.SurfaceId, null),
            GlobalChatRequest.ReviewComment value => (value.WorkspaceId, value.SurfaceId, value.Worktree),
            GlobalChatRequest.ReviewRemoveComment value => (value.WorkspaceId, value.SurfaceId, value.Worktree),
            GlobalChatRequest.ReviewSend value => (value.WorkspaceId, value.SurfaceId, value.Worktree),
            GlobalChatRequest.AskToFix value => (value.WorkspaceId, value.SurfaceId, value.Worktree),
            GlobalChatRequest.RevertFile value => (value.WorkspaceId, value.SurfaceId, value.Worktree),
            _ => (Guid.Empty, Guid.Empty, (string?)null),
        };
        if (!shared() || GlobalAccess.Shared.DiffTarget(workspaceId, surfaceId) is not (var window, var terminal) || terminal.WorkingDirectory is not { } directory)
            return new GlobalChatResponse.Failure(GlobalChatIssue.Unavailable);
        var root = GlobalChatDiffs.WorktreeRoot(directory);
        if (!GlobalChatDiffs.ActsOn(worktree, root)) return new GlobalChatResponse.Failure(GlobalChatIssue.Stale);
        GlobalChatIssue? failure = request switch
        {
            GlobalChatRequest.Diff => null,
            GlobalChatRequest.ReviewComment comment => window.CommentFromPhone(terminal, root, comment),
            GlobalChatRequest.ReviewRemoveComment remove => window.UncommentFromPhone(terminal, root, remove.CommentId),
            GlobalChatRequest.ReviewSend => window.SendFromPhone(terminal, root, null, allowsTyping),
            GlobalChatRequest.AskToFix fix => GlobalChatDiffs.IsValidPath(fix.FilePath) ? window.SendFromPhone(terminal, root, fix.FilePath, allowsTyping) : GlobalChatIssue.Invalid,
            GlobalChatRequest.RevertFile revert => await window.RevertFromPhoneAsync(terminal, root, revert.FilePath, revert.Revision),
            _ => GlobalChatIssue.Invalid,
        };
        if (failure is { } issue) return new GlobalChatResponse.Failure(issue);
        if (root is not null) terminal.UnopenedReviews.DropEmpty(root);
        ReviewSnapshot? snapshot = null;
        var notRepository = false;
        try { snapshot = await Task.Run(() => ReviewDiff.Snapshot(root ?? directory, "uncommitted", null)); }
        catch (ReviewDiff.ReviewException error) { notRepository = error.NotRepository; }
        var diff = await Task.Run(() => GlobalChatDiffs.Build(workspaceId, surfaceId, snapshot, notRepository));
        // Sharing or the terminal itself may have changed while git ran.
        if (!shared() || GlobalAccess.Shared.DiffTarget(workspaceId, surfaceId) is not (var current, var reviewed))
            return new GlobalChatResponse.Failure(GlobalChatIssue.Unavailable);
        var currentRoot = reviewed.WorkingDirectory is { } folder ? GlobalChatDiffs.WorktreeRoot(folder) : null;
        if (!string.Equals(currentRoot, root, StringComparison.OrdinalIgnoreCase)) return new GlobalChatResponse.Failure(GlobalChatIssue.Stale);
        if (root is not null)
        {
            // An open panel follows the agent's turns; the phone is the only one looking at comments no panel shows.
            if (snapshot is not null) reviewed.UnopenedReviews.Find(root)?.Check(snapshot.Files);
            diff = diff with { Worktree = GlobalChatDiffs.WorktreeId(root), Comments = GlobalChatDiffs.Comments(reviewed.SurfaceId, current.PhoneComments(reviewed, root)) };
        }
        return new GlobalChatResponse.Diff(diff);
    }

    /// <summary>The open Review panel of the terminal's uncommitted changes in the worktree <paramref name="root"/>.</summary>
    private ReviewPanel? PhoneReview(TerminalView terminal, string? root) => root is null ? null
        : _panels.Values.OfType<ReviewPanel>().FirstOrDefault(panel => panel.SourceSurfaceId == terminal.SurfaceId && panel.Mode == "uncommitted"
            && string.Equals(panel.WorktreeRoot, root, StringComparison.OrdinalIgnoreCase));

    /// <summary>The comments the phone shows and sends: the open panel's, else those waiting on the terminal.</summary>
    private IReadOnlyList<ReviewComment> PhoneComments(TerminalView terminal, string? root) => root is null ? []
        : PhoneReview(terminal, root)?.Comments ?? terminal.UnopenedReviews.Find(root)?.Items ?? [];

    private bool RemovePhoneComment(TerminalView terminal, string? root, string id) => root is not null
        && (PhoneReview(terminal, root)?.RemoveComment(id) ?? terminal.UnopenedReviews.Find(root)?.Remove(id) ?? false);

    private GlobalChatIssue? CommentFromPhone(TerminalView terminal, string? root, GlobalChatRequest.ReviewComment comment)
    {
        if (!GlobalChatDiffs.IsValidPath(comment.FilePath) || Encoding.UTF8.GetByteCount(comment.FilePath) > GlobalChatDiffs.MaximumCommentPathBytes
            || comment.StartLine < 1 || comment.EndLine < comment.StartLine || comment.EndLine > GlobalChatDiffs.MaximumLine || !GlobalChatDiffs.IsValidText(comment.Text))
            return GlobalChatIssue.Invalid;
        if (root is null) return GlobalChatIssue.Unavailable;
        if (PhoneComments(terminal, root).Count >= GlobalChatDiffs.MaximumComments) return GlobalChatIssue.Invalid;
        var panel = PhoneReview(terminal, root);
        if (panel is null && AppSettings.Load().ReviewPanel.AllowsAgentOpen())
        {
            // Opened beside the terminal without taking focus, as review.open does. Where agents may not open it the
            // comment waits on the terminal.
            panel = CreateReviewPanel(terminal.SurfaceId, "uncommitted", null);
            var (_, _, workspaceId) = SplitPanel(JsonSerializer.SerializeToElement(new { surface_id = terminal.SurfaceId }), panel, focus: false);
            ClearReviewNudges(workspaceId);
        }
        try
        {
            if (panel is null) terminal.UnopenedReviews.Open(root).Add(comment.FilePath, comment.StartLine, comment.EndLine, comment.Text);
            else panel.AddComment(comment.FilePath, comment.StartLine, comment.EndLine, comment.Text);
        }
        catch (ControlException) { return GlobalChatIssue.Invalid; }
        return null;
    }

    private GlobalChatIssue? UncommentFromPhone(TerminalView terminal, string? root, Guid commentId)
    {
        if (PhoneComments(terminal, root).FirstOrDefault(comment => GlobalChatDiffs.CommentId(terminal.SurfaceId, comment.Id) == commentId) is not { } found
            || !RemovePhoneComment(terminal, root, found.Id)) return GlobalChatIssue.Stale;
        return null;
    }

    /// <summary>Send (every pending comment) or, with <paramref name="fixPath"/>, Ask to Fix (that file's comments, or a
    /// plain request). Busy while typing is not allowed, the owner has typed a draft, or the agent waits on an approval.</summary>
    private GlobalChatIssue? SendFromPhone(TerminalView terminal, string? root, string? fixPath, Func<bool> allowsTyping)
    {
        var comments = PhoneComments(terminal, root);
        if (fixPath is null && comments.Count == 0 && PhoneReview(terminal, root) is null) return GlobalChatIssue.Stale;
        if (!allowsTyping() || terminal.HasDraft) return GlobalChatIssue.Busy;
        if (terminal.HasExited) return GlobalChatIssue.Unavailable;
        if (terminal.EffectiveStatus?.State == "blocked" && AppSettings.Load().ProtectApprovalPrompts) return GlobalChatIssue.Busy;
        var own = comments.Where(comment => fixPath is null || comment.FilePath == fixPath).ToList();
        if (fixPath is null && own.Count == 0) return null;
        var text = fixPath is null ? ReviewDiff.Serialize(own) : GlobalChatDiffs.AskToFixMessage(fixPath, own);
        try
        {
            terminal.PasteText(text);
            terminal.SendText("\r");
        }
        catch (ControlException) { return GlobalChatIssue.Unavailable; }
        foreach (var comment in own) RemovePhoneComment(terminal, root, comment.Id);
        return null;
    }

    private async Task<GlobalChatIssue?> RevertFromPhoneAsync(TerminalView terminal, string? root, string path, string revision)
    {
        if (!GlobalChatDiffs.IsValidPath(path) || revision.Length > 64) return GlobalChatIssue.Invalid;
        if (root is null) return GlobalChatIssue.Stale;
        // In the worktree just checked, even if the terminal's folder leads to another one by the time git runs.
        var result = await Task.Run(() => RevertFile(root, path, revision));
        if (result != RevertResult.Reverted) return result == RevertResult.Changed ? GlobalChatIssue.Stale : GlobalChatIssue.Unavailable;
        if (PhoneReview(terminal, root) is { } panel) _ = panel.RefreshAsync();
        return null;
    }

    internal enum RevertResult { Reverted, Changed, Failed }

    /// <summary>Restores one tracked, modified or deleted file to the last commit, as macOS's revert: the path must be a
    /// file of the current diff that still has the changes <paramref name="revision"/> names, so nothing outside the
    /// repository, and nothing the phone did not show, is touched.</summary>
    internal static RevertResult RevertFile(string directory, string path, string revision)
    {
        ReviewSnapshot snapshot;
        try { snapshot = ReviewDiff.Snapshot(directory, "uncommitted", null); }
        catch (ReviewDiff.ReviewException) { return RevertResult.Failed; }
        var matches = snapshot.Files.Where(file => GlobalChatDiffs.Revealed(file.Path, 1024) == path).ToList();
        if (matches is not [{ Status: "modified" or "deleted", Untracked: false } file]) return RevertResult.Failed;
        if (GlobalChatDiffs.Revision(file) != revision) return RevertResult.Changed;
        var start = new ProcessStartInfo("git") { WorkingDirectory = snapshot.Root, CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var argument in new[] { "-c", "core.hooksPath=NUL", "--literal-pathspecs", "restore", "--source=HEAD", "--staged", "--worktree", "--", file.Path })
            start.ArgumentList.Add(argument);
        try
        {
            using var process = Process.Start(start)!;
            var error = process.StandardError.ReadToEndAsync();
            var output = process.StandardOutput.ReadToEndAsync();
            Task[] drains = [output, error];
            if (!process.WaitForExit(10_000) || !Task.WaitAll(drains, 5_000))
            {
                try { process.Kill(entireProcessTree: true); } catch (InvalidOperationException) { }
                foreach (var drain in drains) _ = drain.ContinueWith(static t => _ = t.Exception, TaskContinuationOptions.OnlyOnFaulted);
                return RevertResult.Failed;
            }
            return process.ExitCode == 0 ? RevertResult.Reverted : RevertResult.Failed;
        }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or AggregateException or IOException or InvalidOperationException)
        {
            return RevertResult.Failed;
        }
    }
}
