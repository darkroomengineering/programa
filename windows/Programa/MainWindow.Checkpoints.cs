namespace Programa;

/// <summary>Turn checkpoints, as on macOS: when an agent starts a turn (its status goes to Working from idle or done,
/// not from a prompt it was waiting on), its repository's files are saved, and when the turn ends what it changed is
/// recorded (<see cref="Checkpoints"/>). The review panel's Revert Files to Before Last Turn then undoes the agent's
/// last turn, and Undo File Revert the revert. Closing a workspace deletes its checkpoints.</summary>
public sealed partial class MainWindow
{
    /// <summary>The last agent state seen per terminal, to find where a turn starts and ends.</summary>
    private readonly Dictionary<string, string?> _turnStates = new(StringComparer.Ordinal);
    /// <summary>The running turn per terminal, and the save of its start, which its end waits for.</summary>
    private readonly Dictionary<string, (Checkpoints.Turn Turn, Task Started)> _checkpointTurns = new(StringComparer.Ordinal);

    private void NoteTurn(TerminalView terminal)
    {
        var state = terminal.EffectiveStatus?.State;
        var previous = _turnStates.GetValueOrDefault(terminal.SurfaceId);
        _turnStates[terminal.SurfaceId] = state;
        var now = DateTimeOffset.UtcNow;
        if (state == "working" && previous is not ("working" or "blocked"))
        {
            // A prompt answered mid-turn (blocked to working) is the same turn.
            _checkpointTurns.Remove(terminal.SurfaceId);
            if (terminal.WorkingDirectory is not { } directory) return;
            NoteReviewNudgeTurn(terminal, directory, started: true);
            var turn = new Checkpoints.Turn(directory, terminal.WorkspaceId, terminal.SurfaceId, now);
            _checkpointTurns[terminal.SurfaceId] = (turn, RunCheckpointWork(() => turn.Begin()));
        }
        else if (state is not ("working" or "blocked") && previous is ("working" or "blocked"))
        {
            if (terminal.WorkingDirectory is { } directory) NoteReviewNudgeTurn(terminal, directory, started: false);
            if (!_checkpointTurns.Remove(terminal.SurfaceId, out var running)) return;
            _ = running.Started.ContinueWith(_ => RunCheckpointWork(() => running.Turn.Finish(now)), TaskScheduler.Default).Unwrap();
        }
    }

    private static Task RunCheckpointWork(Action work) => Task.Run(async () =>
    {
        await Checkpoints.Gate.WaitAsync();
        try { work(); }
        catch (Checkpoints.CheckpointException error) { LaunchLog.Write($"checkpoint: not saved: {error.Failure} {error.Message}"); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { LaunchLog.Write($"checkpoint: not saved: {error.Message}"); }
        finally { Checkpoints.Gate.Release(); }
    });

    /// <summary>The review panel's revert button: asks, then undoes what the reviewed terminal's newest checkpoint
    /// recorded, and refreshes the panel. Files changed since are listed and overwritten only on Revert anyway.</summary>
    private async Task RevertToCheckpointAsync(ReviewPanel panel)
    {
        if (_dialogOpen || Root.XamlRoot is null || panel.LatestCheckpoint is not { } checkpoint) return;
        if (_terminals.GetValueOrDefault(panel.SourceSurfaceId) is not { WorkingDirectory: { } directory } terminal) return;
        var undo = checkpoint.Kind == Checkpoints.BeforeRevert;
        if (!await ConfirmAsync(Localizer.Get(undo ? "ReviewUndoRevert" : "ReviewRevert"), Localizer.Get(undo ? "ReviewUndoMessage" : "ReviewRevertMessage"), Localizer.Get("ReviewRevertConfirm"))) return;
        var (workspaceId, surfaceId) = (terminal.WorkspaceId, terminal.SurfaceId);
        IReadOnlySet<string>? confirmed = null;
        while (true)
        {
            Checkpoints.CheckpointException? failure = null;
            try
            {
                await Task.Run(async () =>
                {
                    await Checkpoints.Gate.WaitAsync();
                    try { Checkpoints.Restore(directory, workspaceId, surfaceId, checkpoint, confirmed); }
                    finally { Checkpoints.Gate.Release(); }
                });
            }
            catch (Checkpoints.CheckpointException error) { failure = error; }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { failure = new(CheckpointFailure.Git, error.Message); }
            if (failure is null || failure.Failure is CheckpointFailure.Conflicts or CheckpointFailure.Git) await panel.RefreshAsync();
            if (failure is null) return;
            var message = CheckpointMessage(failure);
            // Files changed after the checkpoint: as on macOS, Revert anyway overwrites exactly those.
            if (failure.Failure == CheckpointFailure.Conflicts && failure.Paths.Count > 0
                && await ConfirmAsync(Localizer.Get("ReviewRevertFailed"), message, Localizer.Get("ReviewRevertAnyway")))
            {
                confirmed = failure.Paths.ToHashSet(StringComparer.Ordinal);
                continue;
            }
            if (failure.Failure != CheckpointFailure.Conflicts) await ShowErrorAsync(Localizer.Get("ReviewRevertFailed"), message);
            return;
        }
    }

    private static string CheckpointMessage(Checkpoints.CheckpointException failure) => failure.Failure switch
    {
        CheckpointFailure.NotGitRepository => Localizer.Get("ReviewCheckpointNotGit"),
        CheckpointFailure.NotFound => Localizer.Get("ReviewCheckpointNotFound"),
        CheckpointFailure.TooLarge => Localizer.Get("ReviewCheckpointTooLarge"),
        CheckpointFailure.TurnEndUnavailable => Localizer.Get("ReviewCheckpointTurnEndUnavailable"),
        CheckpointFailure.Conflicts => string.Format(Localizer.Get("ReviewCheckpointConflicts"), string.Join("\n", failure.Paths)),
        CheckpointFailure.BlockedPaths => string.Format(Localizer.Get("ReviewCheckpointBlocked"), string.Join("\n", failure.Paths)),
        _ => string.Format(Localizer.Get("ReviewCheckpointGit"), failure.Message),
    };

    /// <summary>Deletes the checkpoints of workspaces that closed, in each closed terminal's repository.</summary>
    private void DeleteCheckpointsOfClosedWorkspaces(IEnumerable<TerminalView> closed)
    {
        var alive = _snapshot.Workspaces.Select(workspace => workspace.Id).ToHashSet(StringComparer.Ordinal);
        var gone = closed.Where(terminal => !alive.Contains(terminal.WorkspaceId) && terminal.WorkingDirectory is not null)
            .Select(terminal => (terminal.WorkspaceId, Directory: terminal.WorkingDirectory!)).Distinct().ToList();
        foreach (var terminal in closed)
        {
            _turnStates.Remove(terminal.SurfaceId);
            _checkpointTurns.Remove(terminal.SurfaceId);
            ReviewNudgeTracker.Clear(terminal.SurfaceId);
        }
        if (gone.Count == 0) return;
        _ = RunCheckpointWork(() => { foreach (var (workspaceId, directory) in gone) Checkpoints.DeleteWorkspace(directory, workspaceId); });
    }
}
