using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace Programa;

/// <summary>The phone's diff of a terminal and what it can do from it, as macOS's GlobalChatDiffActions: comment on a
/// line, send the comments, ask the agent to fix a file, revert a file. Comments are the Review panel's own, so a
/// phone comment and a PC comment are one list. Every answer is the refreshed diff; git runs off the UI thread.</summary>
public sealed partial class MainWindow
{
    internal static bool IsDiffRequest(GlobalChatRequest request) => request is GlobalChatRequest.Diff or GlobalChatRequest.ReviewComment
        or GlobalChatRequest.ReviewRemoveComment or GlobalChatRequest.ReviewSend or GlobalChatRequest.AskToFix or GlobalChatRequest.RevertFile;

    /// <summary>Answers a diff request. <paramref name="shared"/> is asked again after git runs, since sharing may change
    /// meanwhile; <paramref name="allowsTyping"/> before anything is typed into the terminal.</summary>
    internal static async Task<GlobalChatResponse> HandleDiffAsync(GlobalChatRequest request, Func<bool> shared, Func<bool> allowsTyping)
    {
        var (workspaceId, surfaceId) = request switch
        {
            GlobalChatRequest.Diff value => (value.WorkspaceId, value.SurfaceId),
            GlobalChatRequest.ReviewComment value => (value.WorkspaceId, value.SurfaceId),
            GlobalChatRequest.ReviewRemoveComment value => (value.WorkspaceId, value.SurfaceId),
            GlobalChatRequest.ReviewSend value => (value.WorkspaceId, value.SurfaceId),
            GlobalChatRequest.AskToFix value => (value.WorkspaceId, value.SurfaceId),
            GlobalChatRequest.RevertFile value => (value.WorkspaceId, value.SurfaceId),
            _ => (Guid.Empty, Guid.Empty),
        };
        if (!shared() || GlobalAccess.Shared.DiffTarget(workspaceId, surfaceId) is not (var window, var terminal) || terminal.WorkingDirectory is not { } directory)
            return new GlobalChatResponse.Failure(GlobalChatIssue.Unavailable);
        GlobalChatIssue? failure = request switch
        {
            GlobalChatRequest.Diff => null,
            GlobalChatRequest.ReviewComment comment => window.CommentFromPhone(terminal, comment),
            GlobalChatRequest.ReviewRemoveComment remove => window.UncommentFromPhone(terminal, remove.CommentId),
            GlobalChatRequest.ReviewSend => window.SendFromPhone(terminal, null, allowsTyping),
            GlobalChatRequest.AskToFix fix => GlobalChatDiffs.IsValidPath(fix.FilePath) ? window.SendFromPhone(terminal, fix.FilePath, allowsTyping) : GlobalChatIssue.Invalid,
            GlobalChatRequest.RevertFile revert => await window.RevertFromPhoneAsync(terminal, directory, revert.FilePath, revert.Revision),
            _ => GlobalChatIssue.Invalid,
        };
        if (failure is { } issue) return new GlobalChatResponse.Failure(issue);
        ReviewSnapshot? snapshot = null;
        var notRepository = false;
        try { snapshot = await Task.Run(() => ReviewDiff.Snapshot(directory, "uncommitted", null)); }
        catch (ReviewDiff.ReviewException error) { notRepository = error.NotRepository; }
        var diff = await Task.Run(() => GlobalChatDiffs.Build(workspaceId, surfaceId, snapshot, notRepository));
        // Sharing or the terminal itself may have changed while git ran.
        if (!shared() || GlobalAccess.Shared.DiffTarget(workspaceId, surfaceId) is not (var current, var reviewed))
            return new GlobalChatResponse.Failure(GlobalChatIssue.Unavailable);
        if (current.PhoneReview(reviewed) is { } panel) diff = diff with { Comments = GlobalChatDiffs.Comments(reviewed.SurfaceId, panel.Comments) };
        return new GlobalChatResponse.Diff(diff);
    }

    /// <summary>The terminal's uncommitted-changes Review panel, the one whose comments the phone shows.</summary>
    private ReviewPanel? PhoneReview(TerminalView terminal) =>
        _panels.Values.OfType<ReviewPanel>().FirstOrDefault(panel => panel.SourceSurfaceId == terminal.SurfaceId && panel.Mode == "uncommitted");

    private GlobalChatIssue? CommentFromPhone(TerminalView terminal, GlobalChatRequest.ReviewComment comment)
    {
        if (!GlobalChatDiffs.IsValidPath(comment.FilePath) || Encoding.UTF8.GetByteCount(comment.FilePath) > GlobalChatDiffs.MaximumCommentPathBytes
            || comment.StartLine < 1 || comment.EndLine < comment.StartLine || comment.EndLine > GlobalChatDiffs.MaximumLine || !GlobalChatDiffs.IsValidText(comment.Text))
            return GlobalChatIssue.Invalid;
        var panel = PhoneReview(terminal);
        if (panel is null)
        {
            // Opened beside the terminal without taking focus, as review.open does, and only where agents may open it.
            if (!AppSettings.Load().ReviewPanel.AllowsAgentOpen()) return GlobalChatIssue.Unavailable;
            panel = CreateReviewPanel(terminal.SurfaceId, "uncommitted", null);
            var (_, _, workspaceId) = SplitPanel(JsonSerializer.SerializeToElement(new { surface_id = terminal.SurfaceId }), panel, focus: false);
            ClearReviewNudges(workspaceId);
        }
        if (panel.Comments.Count >= GlobalChatDiffs.MaximumComments) return GlobalChatIssue.Invalid;
        try { panel.AddComment(comment.FilePath, comment.StartLine, comment.EndLine, comment.Text); }
        catch (ControlException) { return GlobalChatIssue.Invalid; }
        return null;
    }

    private GlobalChatIssue? UncommentFromPhone(TerminalView terminal, Guid commentId)
    {
        if (PhoneReview(terminal) is not { } panel
            || panel.Comments.FirstOrDefault(comment => GlobalChatDiffs.CommentId(terminal.SurfaceId, comment.Id) == commentId) is not { } found
            || !panel.RemoveComment(found.Id)) return GlobalChatIssue.Stale;
        return null;
    }

    /// <summary>Send (every pending comment) or, with <paramref name="fixPath"/>, Ask to Fix (that file's comments, or a
    /// plain request). Busy while typing is not allowed, the owner has typed a draft, or the agent waits on an approval.</summary>
    private GlobalChatIssue? SendFromPhone(TerminalView terminal, string? fixPath, Func<bool> allowsTyping)
    {
        var panel = PhoneReview(terminal);
        if (fixPath is null && panel is null) return GlobalChatIssue.Stale;
        if (!allowsTyping() || terminal.HasDraft) return GlobalChatIssue.Busy;
        if (terminal.HasExited) return GlobalChatIssue.Unavailable;
        if (terminal.EffectiveStatus?.State == "blocked" && AppSettings.Load().ProtectApprovalPrompts) return GlobalChatIssue.Busy;
        var own = panel?.Comments.Where(comment => fixPath is null || comment.FilePath == fixPath).ToList() ?? [];
        if (fixPath is null && own.Count == 0) return null;
        var text = fixPath is null ? ReviewDiff.Serialize(own) : GlobalChatDiffs.AskToFixMessage(fixPath, own);
        try
        {
            terminal.PasteText(text);
            terminal.SendText("\r");
        }
        catch (ControlException) { return GlobalChatIssue.Unavailable; }
        foreach (var comment in own) panel?.RemoveComment(comment.Id);
        return null;
    }

    private async Task<GlobalChatIssue?> RevertFromPhoneAsync(TerminalView terminal, string directory, string path, string revision)
    {
        if (!GlobalChatDiffs.IsValidPath(path) || revision.Length > 64) return GlobalChatIssue.Invalid;
        var result = await Task.Run(() => RevertFile(directory, path, revision));
        if (result != RevertResult.Reverted) return result == RevertResult.Changed ? GlobalChatIssue.Stale : GlobalChatIssue.Unavailable;
        if (PhoneReview(terminal) is { } panel) _ = panel.RefreshAsync();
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
