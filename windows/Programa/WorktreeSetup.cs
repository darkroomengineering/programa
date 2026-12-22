using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;

namespace Programa;

/// <summary>The `worktreeSetup` section of programa.json, as macOS (Sources/WorktreeProvisioning.swift):
/// paths to copy from the main checkout and a script to run in each new worktree.</summary>
internal sealed record WorktreeSetupConfig(IReadOnlyList<string> CopyIgnored, string? Script, double TimeoutSeconds)
{
    internal const double DefaultTimeoutSeconds = 300;
    internal const double MaxTimeoutSeconds = 1800;

    internal bool IsEmpty => CopyIgnored.Count == 0 && Script is null;

    /// <summary>A path or script holding an invisible formatting character (bidi controls, zero-width and
    /// tag characters), which could make the approval dialog show something other than what runs.</summary>
    internal sealed class InvisibleCharacterException() : FormatException("invisible formatting characters");

    internal static WorktreeSetupConfig Parse(JsonElement section)
    {
        if (section.ValueKind != JsonValueKind.Object) throw new FormatException("worktreeSetup must be an object");
        var copy = new List<string>();
        if (section.TryGetProperty("copyIgnored", out var list) && list.ValueKind != JsonValueKind.Null)
        {
            if (list.ValueKind != JsonValueKind.Array) throw new FormatException("copyIgnored must be an array");
            foreach (var item in list.EnumerateArray())
                copy.Add(item.ValueKind == JsonValueKind.String ? item.GetString()! : throw new FormatException("copyIgnored must hold strings"));
        }
        string? script = null;
        if (section.TryGetProperty("script", out var rawScript) && rawScript.ValueKind != JsonValueKind.Null)
            script = rawScript.ValueKind == JsonValueKind.String ? rawScript.GetString() : throw new FormatException("script must be a string");
        // Refused rather than stripped, so the file always holds exactly what runs.
        if (copy.Append(script ?? string.Empty).Any(ContainsInvisibleFormatting)) throw new InvisibleCharacterException();
        double? timeout = null;
        if (section.TryGetProperty("timeoutSeconds", out var rawTimeout) && rawTimeout.ValueKind != JsonValueKind.Null)
            timeout = rawTimeout.ValueKind == JsonValueKind.Number ? rawTimeout.GetDouble() : throw new FormatException("timeoutSeconds must be a number");
        return new WorktreeSetupConfig(copy, string.IsNullOrWhiteSpace(script) ? null : script, ClampedTimeout(timeout));
    }

    internal static double ClampedTimeout(double? raw) =>
        raw is { } value && double.IsFinite(value) ? Math.Min(MaxTimeoutSeconds, Math.Max(1, value)) : DefaultTimeoutSeconds;

    internal static bool ContainsInvisibleFormatting(string text) =>
        text.EnumerateRunes().Any(rune => Rune.GetUnicodeCategory(rune) == UnicodeCategory.Format || rune.Value is >= 0xE0000 and <= 0xE007F
            || Rune.GetUnicodeCategory(rune) == UnicodeCategory.Control && rune.Value is not ('\n' or '\t' or '\r'));
}

/// <summary>A loaded, not yet approved or approved, setup: where it was read and the digest it was read under.</summary>
internal sealed record WorktreeSetupPlan(string SourceRoot, string ConfigPath, string Digest, WorktreeSetupConfig Config)
{
    /// <summary>The approval dialog's text: every listed path and the whole script, never shortened; any
    /// other invisible character written out as \u{XXXX}.</summary>
    internal string ApprovalText(Func<int, string> copyHeading, Func<int, int, string> scriptHeading)
    {
        var sections = new List<string>();
        if (Config.CopyIgnored.Count > 0)
            sections.Add(string.Join('\n', Config.CopyIgnored.Select(path => "  " + Visible(path, keepLineBreaks: false)).Prepend(copyHeading(Config.CopyIgnored.Count))));
        if (Config.Script is { } script)
            sections.Add(scriptHeading(script.Split('\n').Length, Encoding.UTF8.GetByteCount(script)) + "\n" + Visible(script, keepLineBreaks: true));
        return string.Join("\n\n", sections);
    }

    internal static string Visible(string text, bool keepLineBreaks)
    {
        var result = new StringBuilder();
        foreach (var rune in text.EnumerateRunes())
        {
            var value = rune.Value;
            var hidden = value < 0x20 || value is >= 0x7F and <= 0x9F || value is 0x2028 or 0x2029 || WorktreeSetupConfig.ContainsInvisibleFormatting(rune.ToString());
            if (hidden && !(keepLineBreaks && value is '\n' or '\t')) result.Append(CultureInfo.InvariantCulture, $"\\u{{{value:X4}}}");
            else result.Append(rune.ToString());
        }
        return result.ToString();
    }
}

/// <summary>Where a worktree's setup is. The job moves through these in order and ends in Done, Failed or Skipped.</summary>
internal abstract record WorktreeSetupPhase
{
    internal sealed record Pending : WorktreeSetupPhase;
    /// <summary><see cref="Reason"/> is the payload's: not_configured, invalid_config (with <see cref="Invalid"/>),
    /// not_trusted, declined, untrusted_ref or no_main_checkout.</summary>
    internal sealed record Skipped(string Reason, string? Invalid = null) : WorktreeSetupPhase;
    internal sealed record Copying : WorktreeSetupPhase;
    internal sealed record SettingUp(string Script, string LogPath) : WorktreeSetupPhase;
    internal sealed record Done(WorktreeFileCopier.Report Copy, int? SetupSeconds) : WorktreeSetupPhase;
    /// <summary><see cref="Reason"/>: exit_status, timed_out, launch_failed, copy_limit_exceeded or ignore_check_failed.
    /// <see cref="LogPath"/> is null when the run failed before the script started.</summary>
    internal sealed record Failed(string Reason, WorktreeFileCopier.Report Copy, string? LogPath, int? ExitStatus = null, int? TimeoutSeconds = null, string? Message = null) : WorktreeSetupPhase;

    internal bool IsTerminal => this is Skipped or Done or Failed;

    /// <summary>The kinds of unreadable section, with the English text the payload carries.</summary>
    internal static readonly Dictionary<string, string> InvalidMessages = new(StringComparer.Ordinal)
    {
        ["unreadable"] = "programa.json could not be read, so worktree setup was skipped.",
        ["no_digest"] = "programa.json could not be verified, so worktree setup was skipped.",
        ["invisible_characters"] = "The worktreeSetup section of programa.json contains invisible formatting characters (such as bidi or zero-width characters), so worktree setup was skipped. Remove them and approve the setup again.",
        ["invalid_section"] = "The worktreeSetup section of programa.json is invalid, so worktree setup was skipped.",
    };

    /// <summary>The `provision` object of `worktree.create`. Script output is never in it, only in the log.</summary>
    internal Dictionary<string, object?> Payload()
    {
        switch (this)
        {
            case Skipped skipped:
                var result = new Dictionary<string, object?> { ["state"] = "skipped", ["reason"] = skipped.Reason };
                if (skipped.Invalid is { } kind) result["message"] = InvalidMessages[kind];
                return result;
            case Copying: return new() { ["state"] = "copying" };
            case SettingUp setUp: return new() { ["state"] = "setting_up", ["script"] = setUp.Script, ["log_path"] = setUp.LogPath };
            case Done done:
                var payload = new Dictionary<string, object?> { ["state"] = "done", ["copy"] = done.Copy.Payload() };
                if (done.SetupSeconds is { } seconds) payload["setup_seconds"] = seconds;
                return payload;
            case Failed failed:
                var failure = new Dictionary<string, object?> { ["state"] = "failed", ["copy"] = failed.Copy.Payload(), ["reason"] = failed.Reason };
                if (failed.LogPath is { } log) failure["log_path"] = log;
                if (failed.ExitStatus is { } status) failure["exit_status"] = status;
                if (failed.TimeoutSeconds is { } limit) failure["timeout_seconds"] = limit;
                if (failed.Message is { } message) failure["message"] = message;
                return failure;
            default: return new() { ["state"] = "pending" };
        }
    }
}

/// <summary>Runs the copy and the setup script for one new worktree off the UI thread, as macOS
/// WorktreeProvisionJob. The config and the files come from the main checkout, never from the new
/// worktree, whose programa.json is branch content. Nothing unapproved runs without asking, and an
/// approval covers only code the main checkout already contains.</summary>
internal sealed class WorktreeSetupJob
{
    internal sealed record Request(string RepoRoot, string WorktreePath, string? Branch, bool BranchExisted, string? Head);

    /// <summary>Kept logs live here, newest 50.</summary>
    internal static string LogDirectory { get; set; } = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programa", "Logs", "worktree-setup");
    private const int KeptLogCount = 50;
    private static readonly Lock ExcludeLock = new();

    private readonly Action<WorktreeSetupPhase> _sink;
    private readonly TaskCompletionSource _finished = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private volatile WorktreeSetupPhase _phase = new WorktreeSetupPhase.Pending();

    private WorktreeSetupJob(Action<WorktreeSetupPhase> sink) => _sink = sink;

    internal WorktreeSetupPhase Phase => _phase;

    /// <summary>Starts the job. <paramref name="sink"/> sees each phase on a background thread.
    /// <paramref name="approver"/>, when given, is asked about a setup that is not approved or a branch that is
    /// not vetted; without one those are skipped.</summary>
    internal static WorktreeSetupJob Start(Request request, Func<WorktreeSetupPlan, Task<bool>>? approver, Action<WorktreeSetupPhase> sink)
    {
        var job = new WorktreeSetupJob(sink);
        _ = Task.Run(async () =>
        {
            try { await job.RunAsync(request, approver); }
            catch (Exception error)
            {
                LaunchLog.Write($"worktree setup: {error}");
                if (!job._phase.IsTerminal) job.Move(new WorktreeSetupPhase.Failed("launch_failed", new WorktreeFileCopier.Report(), null, Message: error.Message));
            }
            finally { job._finished.TrySetResult(); }
        });
        return job;
    }

    /// <summary>The phase once the job ends, or where it is when <paramref name="timeout"/> passes.</summary>
    internal async Task<WorktreeSetupPhase> WaitAsync(TimeSpan timeout)
    {
        await Task.WhenAny(_finished.Task, Task.Delay(timeout));
        return _phase;
    }

    private void Move(WorktreeSetupPhase next)
    {
        _phase = next;
        _sink(next);
    }

    private async Task RunAsync(Request request, Func<WorktreeSetupPlan, Task<bool>>? approver)
    {
        // git lists the main checkout first; a bare layout has none.
        WorktreeEntry? main;
        try { main = Worktrees.List(request.RepoRoot).FirstOrDefault(); }
        catch (Worktrees.GitException) { main = null; }
        if (main is null || main.Bare)
        {
            Move(new WorktreeSetupPhase.Skipped("no_main_checkout"));
            return;
        }
        var (load, plan) = Load(main.Path);
        switch (load)
        {
            case "not_configured":
                Move(new WorktreeSetupPhase.Skipped("not_configured"));
                return;
            case "approved" when IsVetted(request, main.Path):
                break;
            case "approved" or "needs_approval":
                // The caller picks the branch, and an approved script runs that branch's code with the
                // copied secrets in place, so anything the main checkout does not contain asks again.
                if (approver is null)
                {
                    Move(new WorktreeSetupPhase.Skipped(load == "approved" ? "untrusted_ref" : "not_trusted"));
                    return;
                }
                if (!await approver(plan!))
                {
                    Move(new WorktreeSetupPhase.Skipped("declined"));
                    return;
                }
                break;
            default:
                Move(new WorktreeSetupPhase.Skipped("invalid_config", load));
                return;
        }

        var config = plan!.Config;
        var report = new WorktreeFileCopier.Report();
        if (config.CopyIgnored.Count > 0)
        {
            Move(new WorktreeSetupPhase.Copying());
            report = WorktreeFileCopier.Copy(config.CopyIgnored, plan.SourceRoot, request.WorktreePath, ignoredPaths: paths => IgnoredPaths(paths, request.WorktreePath));
            if (report.LimitExceeded is { } limit)
            {
                Move(new WorktreeSetupPhase.Failed("copy_limit_exceeded", report, null, Message: limit));
                return;
            }
            if (report.IgnoreCheckFailed)
            {
                Move(new WorktreeSetupPhase.Failed("ignore_check_failed", report, null));
                return;
            }
            if (!ExcludeFromGit(report.CopiedPaths, request.WorktreePath))
                report.Problems.Add(new WorktreeFileCopier.Problem("info/exclude", "the copied files could not be added to the repository's info/exclude"));
        }
        if (config.Script is not { } script)
        {
            Move(new WorktreeSetupPhase.Done(report, null));
            return;
        }
        string logPath;
        try { logPath = CreateLog(plan.SourceRoot, request.Branch); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Move(new WorktreeSetupPhase.Failed("launch_failed", report, null, Message: $"could not create the setup log: {error.Message}"));
            return;
        }
        Move(new WorktreeSetupPhase.SettingUp(script, logPath));
        var started = Stopwatch.StartNew();
        var outcome = await RunScriptAsync(script, request, plan.SourceRoot, logPath, TimeSpan.FromSeconds(config.TimeoutSeconds));
        Move(outcome switch
        {
            { Launch: { } message } => new WorktreeSetupPhase.Failed("launch_failed", report, logPath, Message: message),
            { TimedOut: true } => new WorktreeSetupPhase.Failed("timed_out", report, logPath, TimeoutSeconds: (int)config.TimeoutSeconds),
            { ExitCode: 0 } => new WorktreeSetupPhase.Done(report, (int)Math.Round(started.Elapsed.TotalSeconds)),
            _ => new WorktreeSetupPhase.Failed("exit_status", report, logPath, ExitStatus: outcome.ExitCode),
        });
    }

    /// <summary>The main checkout's setup: not_configured, approved or needs_approval with the plan, or an
    /// <see cref="WorktreeSetupPhase.InvalidMessages"/> kind.</summary>
    internal static (string Load, WorktreeSetupPlan? Plan) Load(string sourceRoot)
    {
        var configPath = Path.Combine(sourceRoot, "programa.json");
        string text;
        try
        {
            if (!File.Exists(configPath) || (text = File.ReadAllText(configPath)).Length == 0) return ("not_configured", null);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return ("unreadable", null); }
        JsonDocument document;
        try { document = JsonDocument.Parse(text, ProgramaConfig.Options); }
        catch (JsonException) { return ("unreadable", null); }
        using (document)
        {
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return ("unreadable", null);
            if (!root.TryGetProperty("worktreeSetup", out var section)) return ("not_configured", null);
            WorktreeSetupConfig config;
            try { config = WorktreeSetupConfig.Parse(section); }
            catch (WorktreeSetupConfig.InvisibleCharacterException) { return ("invisible_characters", null); }
            catch (FormatException) { return ("invalid_section", null); }
            if (config.IsEmpty) return ("not_configured", null);
            if (ProgramaConfig.WorktreeSetupDigest(root) is not { } digest) return ("no_digest", null);
            var plan = new WorktreeSetupPlan(sourceRoot, configPath, digest, config);
            return (ProgramaConfig.IsWorktreeSetupApproved(configPath, digest) ? "approved" : "needs_approval", plan);
        }
    }

    /// <summary>A branch created here at a commit the main checkout's HEAD already contains. An existing branch,
    /// a base outside that history and anything git cannot confirm fail closed.</summary>
    internal static bool IsVetted(Request request, string mainCheckout) =>
        !request.BranchExisted && request.Head is { Length: > 0 } head && Git(mainCheckout, null, "merge-base", "--is-ancestor", head, "HEAD").Code == 0;

    /// <summary>`git check-ignore --stdin -z` in the new worktree, or null when git could not say. git gives up on the
    /// whole batch at the first path inside a submodule (exit 128, its output so far incomplete), so those paths are
    /// found in the worktree's index, set aside, and the rest asked again.</summary>
    internal static WorktreeFileCopier.IgnoreCheck? IgnoredPaths(IReadOnlyList<string> paths, string worktreePath)
    {
        var inside = new HashSet<string>(StringComparer.Ordinal);
        if (paths.Count == 0) return new WorktreeFileCopier.IgnoreCheck([], inside);
        var (code, output) = CheckIgnore(paths, worktreePath);
        if (code == 128)
        {
            if (SubmoduleRoots(worktreePath) is not { } roots) return null;
            inside = paths.Where(path => IsInsideAny(path, roots)).ToHashSet(StringComparer.Ordinal);
            if (inside.Count == 0) return null;
            var remaining = paths.Where(path => !inside.Contains(path)).ToList();
            (code, output) = remaining.Count == 0 ? (1, string.Empty) : CheckIgnore(remaining, worktreePath);
        }
        return code switch
        {
            0 when output.EndsWith('\0') => new WorktreeFileCopier.IgnoreCheck(output.Split('\0', StringSplitOptions.RemoveEmptyEntries).ToHashSet(StringComparer.Ordinal), inside),
            1 => new WorktreeFileCopier.IgnoreCheck([], inside),
            _ => null,
        };
    }

    private static (int Code, string Output) CheckIgnore(IReadOnlyList<string> paths, string worktreePath) =>
        Git(worktreePath, string.Concat(paths.Select(path => path + "\0")), "check-ignore", "--stdin", "-z");

    private static bool IsInsideAny(string path, HashSet<string> roots)
    {
        for (var slash = path.IndexOf('/'); slash >= 0; slash = path.IndexOf('/', slash + 1))
            if (roots.Contains(path[..slash])) return true;
        return false;
    }

    /// <summary>The submodule folders (gitlinks, mode 160000) in the worktree's index, or null when it could not be read.</summary>
    private static HashSet<string>? SubmoduleRoots(string worktreePath)
    {
        var (code, output) = Git(worktreePath, null, "ls-files", "--stage", "-z");
        if (code != 0 || !output.EndsWith('\0')) return null;
        // Windows folders ignore case, so a listed `Lib/demo` is the submodule `lib/demo`.
        var roots = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var entry in output.Split('\0', StringSplitOptions.RemoveEmptyEntries))
        {
            // <mode> <object> <stage>TAB<path>
            var tab = entry.IndexOf('\t');
            if (tab < 0 || tab == entry.Length - 1) return null;
            if (entry.StartsWith("160000 ", StringComparison.Ordinal)) roots.Add(entry[(tab + 1)..]);
        }
        return roots;
    }

    /// <summary>Adds each copied file to the repository's shared info/exclude, anchored with a leading `/`, so a
    /// later checkout of a branch without the matching .gitignore rule cannot stage it.</summary>
    internal static bool ExcludeFromGit(IReadOnlyList<string> relativePaths, string worktreePath)
    {
        if (relativePaths.Count == 0) return true;
        var (code, output) = Git(worktreePath, null, "rev-parse", "--path-format=absolute", "--git-common-dir");
        if (code != 0 || output.Trim() is not { Length: > 0 } common) return false;
        var info = Path.Combine(Path.GetFullPath(common.Replace('/', '\\')), "info");
        var exclude = Path.Combine(info, "exclude");
        lock (ExcludeLock)
        {
            try
            {
                Directory.CreateDirectory(info);
                var text = File.Exists(exclude) ? File.ReadAllText(exclude) : string.Empty;
                var present = text.Replace("\r\n", "\n").Split('\n', StringSplitOptions.RemoveEmptyEntries).ToHashSet(StringComparer.Ordinal);
                var added = new StringBuilder();
                foreach (var line in relativePaths.Select(ExcludePattern))
                    if (present.Add(line)) added.Append(line).Append('\n');
                if (added.Length == 0) return true;
                if (text.Length > 0 && !text.EndsWith('\n')) text += "\n";
                var temporary = exclude + ".programa-tmp";
                File.WriteAllText(temporary, text + added, new UTF8Encoding(false));
                File.Move(temporary, exclude, overwrite: true);
                return true;
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return false; }
        }
    }

    /// <summary><paramref name="relative"/> as a gitignore pattern matching only that path from the worktree root.</summary>
    internal static string ExcludePattern(string relative)
    {
        var pattern = new StringBuilder("/");
        foreach (var character in relative)
        {
            if (character is '\\' or '*' or '?' or '[') pattern.Append('\\');
            pattern.Append(character);
        }
        // git drops trailing spaces from a pattern unless each is escaped.
        var text = pattern.ToString();
        var trimmed = text.TrimEnd(' ');
        return trimmed + string.Concat(Enumerable.Repeat("\\ ", text.Length - trimmed.Length));
    }

    /// <summary>A new, empty log that belongs to this job alone (a unique name, created exclusively).</summary>
    private static string CreateLog(string repoRoot, string? branch)
    {
        Directory.CreateDirectory(LogDirectory);
        var name = $"{Worktrees.BranchSlug(Path.GetFileName(repoRoot.TrimEnd('\\')))}-{Worktrees.BranchSlug(branch ?? "worktree")}-{DateTimeOffset.UtcNow.ToUnixTimeSeconds()}-{Guid.NewGuid().ToString("N")[..8]}.log";
        var path = Path.Combine(LogDirectory, name);
        using (new FileStream(path, FileMode.CreateNew, FileAccess.Write)) { }
        try
        {
            foreach (var old in new DirectoryInfo(LogDirectory).EnumerateFiles("*.log").OrderByDescending(file => file.LastWriteTimeUtc).Skip(KeptLogCount))
                old.Delete();
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        return path;
    }

    internal sealed record ScriptOutcome(int ExitCode, bool TimedOut, string? Launch);

    /// <summary>Git for Windows' bash, which every machine that makes worktrees has. The script is the one the
    /// repository shares with macOS, where it runs in zsh, so it runs in a POSIX shell here too. PATH lookup is
    /// avoided: C:\Windows\System32\bash.exe is WSL's.</summary>
    internal static Func<string?> BashPath { get; set; } = FindGitBash;

    private static string? FindGitBash()
    {
        var (code, output) = Git(Environment.CurrentDirectory, null, "--exec-path");
        if (code != 0 || output.Trim() is not { Length: > 0 } execPath) return null;
        for (var folder = new DirectoryInfo(Path.GetFullPath(execPath.Replace('/', '\\'))); folder is not null; folder = folder.Parent)
            foreach (var candidate in new[] { Path.Combine(folder.FullName, "bin", "bash.exe"), Path.Combine(folder.FullName, "usr", "bin", "bash.exe") })
                if (File.Exists(candidate)) return candidate;
        return null;
    }

    /// <summary>Runs the script as `bash -l -c` in the worktree with its output in the log; on timeout the
    /// whole process tree is ended.</summary>
    internal static async Task<ScriptOutcome> RunScriptAsync(string script, Request request, string sourceRoot, string logPath, TimeSpan timeout)
    {
        if (BashPath() is not { } bash) return new ScriptOutcome(-1, false, "Git Bash was not found; install Git for Windows to run worktree setup scripts");
        var start = new ProcessStartInfo(bash)
        {
            WorkingDirectory = request.WorktreePath, CreateNoWindow = true, UseShellExecute = false,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
        };
        foreach (var argument in new[] { "-l", "-c", script }) start.ArgumentList.Add(argument);
        start.Environment["PROGRAMA_SETUP_LOG"] = logPath;
        start.Environment["PROGRAMA_WORKTREE_PATH"] = request.WorktreePath;
        start.Environment["PROGRAMA_REPO_ROOT"] = sourceRoot;
        start.Environment["PROGRAMA_WORKTREE_BRANCH"] = request.Branch ?? string.Empty;
        // A login shell would otherwise start in the home folder.
        start.Environment["CHERE_INVOKING"] = "1";
        Process process;
        try { process = Process.Start(start) ?? throw new InvalidOperationException("bash did not start"); }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException) { return new ScriptOutcome(-1, false, error.Message); }
        using (process)
        await using (var log = new FileStream(logPath, FileMode.Open, FileAccess.Write, FileShare.Read))
        {
            process.StandardInput.Close();
            var gate = new SemaphoreSlim(1, 1);
            async Task Pump(Stream source)
            {
                var buffer = new byte[8192];
                int read;
                while ((read = await source.ReadAsync(buffer)) > 0)
                {
                    await gate.WaitAsync();
                    try { await log.WriteAsync(buffer.AsMemory(0, read)); }
                    finally { gate.Release(); }
                }
            }
            var pumps = Task.WhenAll(Pump(process.StandardOutput.BaseStream), Pump(process.StandardError.BaseStream));
            using var limit = new CancellationTokenSource(timeout);
            try
            {
                await process.WaitForExitAsync(limit.Token);
            }
            catch (OperationCanceledException)
            {
                try { process.Kill(entireProcessTree: true); }
                catch (Exception error) when (error is InvalidOperationException or System.ComponentModel.Win32Exception) { }
                await Task.WhenAny(pumps, Task.Delay(TimeSpan.FromSeconds(5)));
                return new ScriptOutcome(-1, true, null);
            }
            // A background child can hold the pipes open after the shell exits; the log stops there.
            await Task.WhenAny(pumps, Task.Delay(TimeSpan.FromSeconds(5)));
            return new ScriptOutcome(process.ExitCode, false, null);
        }
    }

    private static (int Code, string Output) Git(string directory, string? input, params string[] arguments)
    {
        var start = new ProcessStartInfo("git")
        {
            WorkingDirectory = directory, CreateNoWindow = true, UseShellExecute = false,
            RedirectStandardInput = input is not null, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = new UTF8Encoding(false),
        };
        if (input is not null) start.StandardInputEncoding = new UTF8Encoding(false);
        foreach (var argument in arguments) start.ArgumentList.Add(argument);
        try
        {
            using var process = Process.Start(start);
            if (process is null) return (-1, string.Empty);
            // Both are read while the input is written: check-ignore answers each path as it reads it.
            var error = process.StandardError.ReadToEndAsync();
            var output = process.StandardOutput.ReadToEndAsync();
            if (input is not null)
            {
                try
                {
                    process.StandardInput.Write(input);
                    process.StandardInput.Close();
                }
                // git stopped before reading all of it; its exit code says why.
                catch (IOException) { }
            }
            process.WaitForExit();
            _ = error.Result;
            return (process.ExitCode, output.Result);
        }
        catch (Exception error) when (error is System.ComponentModel.Win32Exception or IOException or InvalidOperationException) { return (-1, string.Empty); }
    }
}
