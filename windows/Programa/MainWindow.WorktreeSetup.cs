using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Programa;

/// <summary>Starts the repository's `worktreeSetup` for a new worktree's workspace and reports each phase in
/// its sidebar status and log, as macOS Workspace.beginWorktreeProvisioning / recordWorktreeProvision.</summary>
public sealed partial class MainWindow
{
    private const string WorktreeSetupStatusKey = "worktree_setup";

    /// <summary><paramref name="canPrompt"/> lets a setup that is not approved, or a branch that is not vetted, ask
    /// (New Worktree Workspace); socket callers pass false, so nothing unapproved runs unattended.</summary>
    private WorktreeSetupJob StartWorktreeSetup(string workspaceId, string repo, WorktreeEntry entry, bool branchExisted, bool canPrompt) =>
        WorktreeSetupJob.Start(
            new WorktreeSetupJob.Request(repo, entry.Path, entry.Branch, branchExisted, entry.Head),
            canPrompt ? (Func<WorktreeSetupPlan, Task<bool>>)(plan => OnUiThreadAsync(() => ConfirmWorktreeSetupAsync(plan))) : null,
            phase => DispatcherQueue.TryEnqueue(() => RecordWorktreeSetup(workspaceId, phase)));

    private Task<T> OnUiThreadAsync<T>(Func<Task<T>> work)
    {
        var done = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!DispatcherQueue.TryEnqueue(async () =>
            {
                try { done.SetResult(await work()); }
                catch (CoreCommandException error) { done.SetException(new ControlException(error.Code == "not_found" ? "not_found" : "invalid_params", error.Message)); }
                catch (Exception error) { done.SetException(error); }
            }))
            done.SetException(new ControlException("unavailable", "Programa is closing."));
        return done.Task;
    }

    /// <summary>Shows exactly what will be copied and run. Cancel is the default button.</summary>
    private async Task<bool> ConfirmWorktreeSetupAsync(WorktreeSetupPlan plan)
    {
        if (_dialogOpen || Root.XamlRoot is null) return false;
        var content = new StackPanel { Spacing = 12, MaxWidth = 520 };
        content.Children.Add(new TextBlock { Text = Localizer.Get("WorktreeSetupDisclosure"), TextWrapping = TextWrapping.Wrap });
        content.Children.Add(new ScrollViewer
        {
            MaxHeight = 260, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = new TextBlock
            {
                Text = plan.ApprovalText(
                    count => string.Format(Localizer.Get("WorktreeSetupCopyHeading"), count),
                    (lines, bytes) => string.Format(Localizer.Get("WorktreeSetupScriptHeading"), lines, bytes)),
                IsTextSelectionEnabled = true, FontSize = 12, FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Cascadia Mono, Consolas"),
            },
        });
        // An approval under a root settings.json does not list would be dropped, so it is not offered.
        CheckBox? always = ProgramaConfig.IsManaged && !ProgramaConfig.HasTrustedRoot(plan.ConfigPath)
            ? null
            : new CheckBox { Content = Localizer.Get("WorktreeSetupAlwaysAllow") };
        if (always is not null) content.Children.Add(always);
        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot, Title = Localizer.Get("WorktreeSetupTitle"), Content = content,
            PrimaryButtonText = Localizer.Get("WorktreeSetupRun"), CloseButtonText = Localizer.Get("Cancel"), DefaultButton = ContentDialogButton.Close,
        };
        _dialogOpen = true;
        try
        {
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return false;
        }
        finally { _dialogOpen = false; }
        if (always?.IsChecked == true) ProgramaConfig.ApproveWorktreeSetup(plan.ConfigPath, plan.Digest);
        return true;
    }

    private void RecordWorktreeSetup(string workspaceId, WorktreeSetupPhase phase)
    {
        // A workspace closed since keeps no metadata.
        if (!_snapshot.Workspaces.Any(item => item.Id == workspaceId)) return;
        void Send(string method, object parameters) =>
            SidebarMetadata.FromControl(method, workspaceId, JsonSerializer.SerializeToElement(parameters), DateTimeOffset.Now);
        void Log(string message, string level) => Send("workspace.log", new { message, level, source = "worktree" });
        void Status(string value, string icon, string? color = null) => Send("workspace.set_status", new { key = WorktreeSetupStatusKey, value, icon, color });
        void CopyWarnings(WorktreeFileCopier.Report report)
        {
            foreach (var problem in report.Problems.Take(5)) Log(string.Format(Localizer.Get("WorktreeSetupCopyProblem"), problem.Path, problem.Reason), "warning");
            if (report.Missing.Count > 0) Log(string.Format(Localizer.Get("WorktreeSetupCopyMissing"), string.Join(", ", report.Missing)), "warning");
        }
        string CopySummary(WorktreeFileCopier.Report report) => string.Format(Localizer.Get("WorktreeSetupCopySummary"), report.CopiedPaths.Count, report.SkippedExistingCount);

        switch (phase)
        {
            case WorktreeSetupPhase.Skipped { Reason: "invalid_config", Invalid: { } kind }:
                Log(Localizer.Get(kind switch
                {
                    "unreadable" => "WorktreeSetupInvalidConfig",
                    "no_digest" => "WorktreeSetupNoDigest",
                    "invisible_characters" => "WorktreeSetupInvisibleCharacters",
                    _ => "WorktreeSetupInvalidSection",
                }), "warning");
                break;
            case WorktreeSetupPhase.Skipped { Reason: "not_trusted" }:
                Log(Localizer.Get("WorktreeSetupSkippedNotTrusted"), "warning");
                break;
            case WorktreeSetupPhase.Skipped { Reason: "declined" }:
                Log(Localizer.Get("WorktreeSetupSkippedDeclined"), "info");
                break;
            case WorktreeSetupPhase.Skipped { Reason: "untrusted_ref" }:
                Log(Localizer.Get("WorktreeSetupSkippedUntrustedRef"), "warning");
                break;
            case WorktreeSetupPhase.Skipped { Reason: "no_main_checkout" }:
                Log(Localizer.Get("WorktreeSetupSkippedNoMainCheckout"), "info");
                break;
            case WorktreeSetupPhase.Copying:
                Status(Localizer.Get("WorktreeSetupStatusCopying"), "doc.on.doc");
                break;
            case WorktreeSetupPhase.SettingUp settingUp:
                Status(Localizer.Get("WorktreeSetupStatusSettingUp"), "gearshape");
                Log(string.Format(Localizer.Get("WorktreeSetupStarted"), settingUp.Script, settingUp.LogPath), "progress");
                break;
            case WorktreeSetupPhase.Done done:
                Send("workspace.clear_status", new { key = WorktreeSetupStatusKey });
                if (!done.Copy.IsEmpty) Log(CopySummary(done.Copy), "info");
                CopyWarnings(done.Copy);
                if (done.SetupSeconds is { } seconds) Log(string.Format(Localizer.Get("WorktreeSetupFinished"), seconds), "success");
                break;
            case WorktreeSetupPhase.Failed failed:
                if (!failed.Copy.IsEmpty) Log(CopySummary(failed.Copy), "info");
                CopyWarnings(failed.Copy);
                var reason = failed.Reason switch
                {
                    "exit_status" => string.Format(Localizer.Get("WorktreeSetupFailedExit"), failed.ExitStatus),
                    "timed_out" => string.Format(Localizer.Get("WorktreeSetupFailedTimeout"), failed.TimeoutSeconds),
                    "ignore_check_failed" => Localizer.Get("WorktreeSetupFailedIgnoreCheck"),
                    _ => failed.Message ?? string.Empty,
                };
                Status(Localizer.Get("WorktreeSetupStatusFailed"), "exclamationmark.triangle", "#E5484D");
                Log(failed.LogPath is { } log
                    ? string.Format(Localizer.Get("WorktreeSetupScriptFailed"), reason, log)
                    : string.Format(Localizer.Get("WorktreeSetupFailedBeforeScript"), reason), "error");
                break;
        }
    }
}
