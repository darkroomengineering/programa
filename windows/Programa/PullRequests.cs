using System.Diagnostics;
using System.Text.Json;

namespace Programa;

/// <summary>Checks is pass, fail or pending from the pull request's status checks, as the macOS probe reads
/// them; null when it has none. <see cref="HeadSha"/> is the head commit Ultra's Ship may pin: set only for a
/// ready (not draft) pull request from the same repository whose head is the commit checked out where it was
/// looked up. <see cref="RepoSlug"/> is the `owner/name` it was opened in, read from its URL.</summary>
internal sealed record PullRequestInfo(int Number, string State, string Url, string? Checks = null, string? HeadSha = null)
{
    internal string? RepoSlug => PullRequests.RepoSlug(Url);
}

/// <summary>What GitHub says right before Ship types anything (macOS GitMetadataProber.ShipVerdict).</summary>
internal enum GlobalShipVerdict { Ready, Merged, Closed, TemporarilyUnavailable, HeadMoved, ChecksNotPassing, Unverified }

/// <summary>A branch's pull request, from the GitHub CLI as on macOS: `gh pr list --head`, preferring
/// an open one, then merged, then closed, then the most recently updated.</summary>
internal static class PullRequests
{
    private static readonly string? Gh = FindGh();

    internal static bool Available => Gh is not null;

    internal static PullRequestInfo? Preferred(string json, string? checkedOut = null)
    {
        using var document = JsonDocument.Parse(json);
        if (document.RootElement.ValueKind != JsonValueKind.Array) return null;
        return document.RootElement.EnumerateArray()
            .Select(item => (
                Number: item.TryGetProperty("number", out var number) && number.TryGetInt32(out var value) ? value : 0,
                State: item.TryGetProperty("state", out var state) ? state.GetString()?.ToLowerInvariant() : null,
                Url: item.TryGetProperty("url", out var url) ? url.GetString() : null,
                Updated: item.TryGetProperty("updatedAt", out var updated) ? updated.GetString() ?? string.Empty : string.Empty,
                Checks: item.TryGetProperty("statusCheckRollup", out var rollup) ? Checks(rollup) : null,
                Head: ShippableHead(item, checkedOut)))
            .Where(item => item.Number > 0 && item.Url is not null && item.State is "open" or "merged" or "closed")
            .OrderByDescending(item => item.State switch { "open" => 3, "merged" => 2, _ => 1 })
            .ThenByDescending(item => item.Updated, StringComparer.Ordinal)
            .Select(item => new PullRequestInfo(item.Number, item.State!, item.Url!, item.Checks, item.Head))
            .FirstOrDefault();
    }

    /// <summary>The head commit Ship may pin, or null (macOS shippableHead): `--head` matches the branch name in every
    /// fork, so a pull request from another repository (or one `gh` did not say) never is, nor a draft, nor one whose
    /// head is not the checked-out commit.</summary>
    private static string? ShippableHead(JsonElement item, string? checkedOut)
    {
        if (checkedOut is null || !item.TryGetProperty("isCrossRepository", out var cross) || cross.ValueKind != JsonValueKind.False) return null;
        if (item.TryGetProperty("isDraft", out var draft) && draft.ValueKind == JsonValueKind.True) return null;
        return item.TryGetProperty("headRefOid", out var head) && head.ValueKind == JsonValueKind.String && IsCommit(head.GetString()!)
            && head.GetString() == checkedOut ? checkedOut : null;
    }

    private static bool IsCommit(string text) => text.Length == 40 && text.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f');

    /// <summary>`owner/name` from a GitHub pull request URL, only as `[A-Za-z0-9-]+/[A-Za-z0-9._-]+`, since Ship types
    /// it after `--repo`.</summary>
    internal static string? RepoSlug(string url)
    {
        var match = System.Text.RegularExpressions.Regex.Match(url, "^https://github\\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/pull/[0-9]+/?$");
        return match.Success ? $"{match.Groups[1].Value}/{match.Groups[2].Value}" : null;
    }

    /// <summary>Asks GitHub, right before Ship types anything, whether pull request <paramref name="number"/> in
    /// <paramref name="repoSlug"/> is still open at <paramref name="headSha"/> with every check passed, and whether
    /// <paramref name="directory"/> still has that commit checked out. Blocks; call it off the UI thread.</summary>
    internal static GlobalShipVerdict ShipVerdict(int number, string repoSlug, string directory, string headSha)
    {
        if (Run("git", directory, ["rev-parse", "HEAD"]) is not { } checkedOut) return GlobalShipVerdict.Unverified;
        if (checkedOut.Trim() != headSha) return GlobalShipVerdict.TemporarilyUnavailable;
        if (Gh is null || Run(Gh, directory, ["pr", "view", number.ToString(System.Globalization.CultureInfo.InvariantCulture), "--repo", repoSlug, "--json", "state,isDraft,headRefOid,statusCheckRollup"]) is not { } json)
            return GlobalShipVerdict.Unverified;
        return ClassifyShip(json, headSha);
    }

    /// <summary>The verdict from `gh pr view --json state,isDraft,headRefOid,statusCheckRollup` (macOS classifyShip),
    /// once the checkout is known to be at <paramref name="headSha"/>.</summary>
    internal static GlobalShipVerdict ClassifyShip(string json, string headSha)
    {
        try
        {
            using var document = JsonDocument.Parse(json);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("state", out var state) || state.ValueKind != JsonValueKind.String)
                return GlobalShipVerdict.Unverified;
            switch (state.GetString()!.ToUpperInvariant())
            {
                case "MERGED": return GlobalShipVerdict.Merged;
                case "CLOSED": return GlobalShipVerdict.Closed;
                case "OPEN": break;
                default: return GlobalShipVerdict.Unverified;
            }
            var head = root.TryGetProperty("headRefOid", out var oid) && oid.ValueKind == JsonValueKind.String ? oid.GetString() : null;
            if (head != headSha) return GlobalShipVerdict.HeadMoved;
            if (root.TryGetProperty("isDraft", out var draft) && draft.ValueKind == JsonValueKind.True) return GlobalShipVerdict.TemporarilyUnavailable;
            return root.TryGetProperty("statusCheckRollup", out var rollup) && Checks(rollup) == "pass" ? GlobalShipVerdict.Ready : GlobalShipVerdict.ChecksNotPassing;
        }
        catch (JsonException) { return GlobalShipVerdict.Unverified; }
    }

    /// <summary>A command's output, or null when it fails, is missing or takes over 15 seconds. Blocks.</summary>
    private static string? Run(string executable, string directory, string[] arguments)
    {
        if (!Directory.Exists(directory)) return null;
        var start = new ProcessStartInfo(executable) { WorkingDirectory = directory, CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var argument in arguments) start.ArgumentList.Add(argument);
        try
        {
            using var process = Process.Start(start);
            if (process is null) return null;
            _ = process.StandardError.ReadToEndAsync();
            var output = process.StandardOutput.ReadToEndAsync();
            if (!process.WaitForExit(15_000))
            {
                try { process.Kill(entireProcessTree: true); } catch (InvalidOperationException) { }
                return null;
            }
            return process.ExitCode == 0 ? output.Result : null;
        }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException) { return null; }
    }

    /// <summary>A command's stdout, exit status and how it ended, for output that must be capped: past
    /// <paramref name="stdoutLimit"/> bytes or <paramref name="timeout"/> the process tree is killed and nothing is returned.
    /// A non-zero exit still returns its output (`gh pr checks` exits 8 while checks fail or wait). Blocks.</summary>
    internal static CIProcessResult Capture(string executable, string directory, string[] arguments, TimeSpan timeout, int stdoutLimit)
    {
        if (!Directory.Exists(directory)) return new CIProcessResult(null, null, CIProcessOutcome.LaunchFailed);
        var start = new ProcessStartInfo(executable) { WorkingDirectory = directory, CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var argument in arguments) start.ArgumentList.Add(argument);
        start.Environment["GH_PROMPT_DISABLED"] = "1";
        start.Environment["GIT_TERMINAL_PROMPT"] = "0";
        try
        {
            using var process = Process.Start(start);
            if (process is null) return new CIProcessResult(null, null, CIProcessOutcome.LaunchFailed);
            var exceeded = false;
            var output = new MemoryStream();
            var reading = Task.Run(() =>
            {
                var buffer = new byte[8192];
                int read;
                while ((read = process.StandardOutput.BaseStream.Read(buffer, 0, buffer.Length)) > 0)
                {
                    if (output.Length + read > stdoutLimit)
                    {
                        exceeded = true;
                        try { process.Kill(entireProcessTree: true); } catch (InvalidOperationException) { }
                        return;
                    }
                    output.Write(buffer, 0, read);
                }
            });
            _ = process.StandardError.BaseStream.CopyToAsync(Stream.Null);
            if (!process.WaitForExit(timeout) || !reading.Wait(TimeSpan.FromSeconds(5)))
            {
                try { process.Kill(entireProcessTree: true); } catch (InvalidOperationException) { }
                return new CIProcessResult(null, null, CIProcessOutcome.TimedOut);
            }
            return exceeded ? new CIProcessResult(null, null, CIProcessOutcome.StdoutLimitExceeded)
                : new CIProcessResult(System.Text.Encoding.UTF8.GetString(output.ToArray()), process.ExitCode, CIProcessOutcome.Exited);
        }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException) { return new CIProcessResult(null, null, CIProcessOutcome.LaunchFailed); }
    }

    /// <summary>The checks verdict, as macOS's GitMetadataProber: any failing check fails, else any pending one is
    /// pending, else any passing one passes. A check run reads its conclusion once completed, else its status;
    /// a commit status reads its state.</summary>
    internal static string? Checks(JsonElement rollup)
    {
        if (rollup.ValueKind != JsonValueKind.Array) return null;
        bool pending = false, passed = false;
        foreach (var check in rollup.EnumerateArray())
        {
            if (check.ValueKind != JsonValueKind.Object) continue;
            string? Field(string name) => check.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString()!.Trim().ToLowerInvariant() : null;
            var status = Field("status");
            var state = status is null ? Field("state") : status == "completed" ? Field("conclusion") ?? "completed" : status;
            switch (state)
            {
                case "fail" or "failure" or "failed" or "error" or "timed_out" or "timedout" or "cancel" or "cancelled" or "canceled" or "action_required" or "startup_failure":
                    return "fail";
                case "pending" or "queued" or "in_progress" or "requested" or "waiting" or "expected":
                    pending = true;
                    break;
                case "pass" or "success" or "successful" or "completed" or "neutral" or "skipping" or "skipped":
                    passed = true;
                    break;
            }
        }
        return pending ? "pending" : passed ? "pass" : null;
    }

    /// <summary>Null when there is no pull request, `gh` is missing or fails (not signed in, no
    /// GitHub remote), or it takes over 15 seconds.</summary>
    internal static async Task<PullRequestInfo?> LookupAsync(string directory, string branch)
    {
        if (Gh is null || !Directory.Exists(directory)) return null;
        var start = new ProcessStartInfo(Gh) { WorkingDirectory = directory, CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
        // The checked-out commit, so Ship only ever pins a head this checkout has.
        var checkedOut = await Task.Run(() => Run("git", directory, ["rev-parse", "HEAD"])?.Trim());
        foreach (var argument in new[] { "pr", "list", "--state", "all", "--head", branch, "--json", "number,state,url,updatedAt,statusCheckRollup,headRefOid,isDraft,isCrossRepository" })
            start.ArgumentList.Add(argument);
        Process? process = null;
        try
        {
            process = Process.Start(start);
            if (process is null) return null;
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
            var output = await process.StandardOutput.ReadToEndAsync(timeout.Token);
            await process.WaitForExitAsync(timeout.Token);
            return process.ExitCode == 0 ? Preferred(output, checkedOut) : null;
        }
        catch (OperationCanceledException)
        {
            try { process?.Kill(entireProcessTree: true); } catch (InvalidOperationException) { }
            return null;
        }
        catch (Exception error) when (error is JsonException or System.ComponentModel.Win32Exception or InvalidOperationException)
        {
            return null;
        }
        finally
        {
            process?.Dispose();
        }
    }

    /// <summary>gh.exe on PATH, or null when GitHub CLI is not installed.</summary>
    internal static string? GhExecutable => Gh;

    private static string? FindGh() =>
        (Environment.GetEnvironmentVariable("PATH") ?? string.Empty)
            .Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)
            .Select(directory => Path.Combine(directory.Trim('"'), "gh.exe"))
            .FirstOrDefault(File.Exists);
}
