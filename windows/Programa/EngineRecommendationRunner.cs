using System.ComponentModel;
using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Programa;

/// The local Engine CLI explains a recommendation. It never starts a provider or grants consent.
internal static class EngineRecommendationRunner
{
    private const string LocalRevision = EngineRecommendation.LocalPreviewRevision;
    private const long Lifetime = 3_600_000;
    private sealed record Destination(string Harness, string Account, string[] Models);
    private static readonly Destination[] Catalog =
    [
        new("codex", "current", ["gpt-6.3-astra", "gpt-6.2-sol"]),
        new("claude", "current", ["claude-opus-5-5", "claude-sonnet-5-5"]),
        new("agy", "current", ["gemini-4-hydrogen-medium", "gemini-4-neon-high",
            "claude-opus-5-5-medium", "claude-sonnet-5-5-medium"]),
    ];

    private sealed record Reading(string Pool, string Account, long ObservedAt, double Remaining);
    private sealed record Snapshot(Reading[] Capacity);
    private sealed record Policy(string Revision);
    private sealed record Header(string Project, Policy Policy);
    private static readonly JsonSerializerOptions Json = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        AllowDuplicateProperties = false,
        RespectRequiredConstructorParameters = true,
        RespectNullableAnnotations = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        MaxDepth = 12,
    };

    internal sealed record Request(string Project, string Revision, byte[]? Input);

    internal static string ProjectName(string? workspace)
    {
        var result = new StringBuilder();
        var space = false;
        foreach (var rune in (workspace ?? "").EnumerateRunes())
        {
            if (Rune.IsWhiteSpace(rune)) { space = result.Length > 0; continue; }
            if (GlobalChatTasks.HidesText(rune)) continue;
            if (result.Length + (space ? 1 : 0) + rune.Utf16SequenceLength > 128) break;
            if (space) result.Append('-');
            result.Append(rune.ToString());
            space = false;
        }
        var name = result.ToString().TrimEnd('-');
        return name.Length == 0 ? "workspace" : name;
    }

    internal static Request? PublicRequest(byte[] bytes)
    {
        static bool Safe(string value) => value.Length is > 0 and <= 256 && !value.StartsWith('-')
            && !value.Any(char.IsWhiteSpace) && !GlobalChatTasks.HidesAny(value);
        try
        {
            var header = JsonSerializer.Deserialize<Header>(bytes, Json);
            if (header is null || !Safe(header.Project) || !Safe(header.Policy.Revision)) return null;
            return new(header.Project, header.Policy.Revision, null);
        }
        catch (JsonException) { return null; }
    }

    internal static Request LocalRequest(string? workspace, long now, Func<string, bool> installed, byte[]? snapshot)
    {
        Reading[]? capacity = null;
        if (snapshot is not null)
        {
            try
            {
                capacity = JsonSerializer.Deserialize<Snapshot>(snapshot, Json)?.Capacity
                    .Where(r => r is not null && r.Account == "current"
                        && r.Pool is "codex" or "claude" or "agy-gemini" or "agy-claude"
                        && r.ObservedAt >= 0 && r.ObservedAt <= now && r.Remaining is >= 0 and <= 100)
                    .ToArray();
            }
            catch (JsonException) { } // No usable readings. Engine will show unknown capacity.
        }
        var project = ProjectName(workspace);
        var input = JsonSerializer.SerializeToUtf8Bytes(new
        {
            project, now, performance = false, expectedRevision = LocalRevision,
            available = Catalog.Where(d => installed(d.Harness)).ToArray(),
            capacity = capacity is { Length: > 0 } ? capacity : null,
            policy = new { project, revision = LocalRevision, profile = "approved-cloud",
                expiresAt = now + Lifetime, allowed = Catalog, fallback = true },
        }, Json);
        return new(project, LocalRevision, input);
    }

    internal static EngineRecommendation? Parse(Request request, Stream output, int exitCode, long now)
    {
        if (exitCode is not (0 or 2)) return null;
        var report = EngineRecommendation.Read(output, now);
        if (report is null || report.Project != request.Project || report.Revision != request.Revision
            || (exitCode == 2) != (report.Outcome == "manual")) return null;
        if (request.Input is not null && (report.Performance || report.Profile != "approved-cloud"
            || report.ExpiresAt != report.AsOf + Lifetime || report.Options.Any(s => s.Account != "current"))) return null;
        return report;
    }

    internal static async Task<EngineRecommendation.Discovered?> PreferSavedAsync(
        EngineRecommendation.Discovered? saved, string? explicitPath, long now, Func<Task<EngineRecommendation?>> live)
    {
        if (explicitPath is not null || saved?.Report.IsCurrent(now) == true) return saved;
        var report = await live();
        return report is not null && (saved is null || saved.Report.AsOf <= report.AsOf)
            ? new(null, report) : saved;
    }

    internal static async Task<EngineRecommendation.Discovered?> ResolveAsync(
        string? explicitPath, string? workspace, CancellationToken token)
    {
        try
        {
            var saved = EngineRecommendation.ResolveLatest(explicitPath, null);
            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var chosen = await PreferSavedAsync(saved, explicitPath, now, () => LiveAsync(workspace, now, token));
            if (chosen is not null || explicitPath is not null) return chosen;
            var last = EngineRecommendation.LoadLastPath();
            return last is not null && EngineRecommendation.Open(last) is { } picked ? new(last, picked) : null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException
            or NotSupportedException or System.Security.SecurityException or Win32Exception or InvalidOperationException
            or OperationCanceledException)
        {
            return null;
        }
    }

    private static async Task<EngineRecommendation?> LiveAsync(string? workspace, long now, CancellationToken token)
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var codex = Environment.GetEnvironmentVariable("CODEX_HOME");
        var roots = new[]
        {
            Path.Combine(home, ".claude"),
            Path.Combine(string.IsNullOrWhiteSpace(codex) ? Path.Combine(home, ".codex") : codex, "darkroom", "source"),
            Path.Combine(home, ".gemini", "config", "plugins", "darkroom"),
            Path.Combine(home, ".gemini", "config", "cc-settings-runtime"),
        };
        var script = roots.Select(root => Path.Combine(root, "src", "scripts", "audit-route.ts")).FirstOrDefault(LocalFile);
        if (script is null) return null;
        var bun = Path.Combine(home, ".bun", "bin", "bun.exe");
        if (!LocalFile(bun))
        {
            if (Storage.FindTool("bun") is not { } path || !path.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)
                || !LocalFile(path)) return null;
            bun = path;
        }

        var directory = EngineRecommendation.DefaultDirectory();
        var policy = Path.Combine(directory, "public-audit.json");
        Request? request;
        try
        {
            // A configured policy that cannot be validated must never become a synthetic one.
            request = EngineRecommendation.ReadLocalJson(policy) is { } bytes ? PublicRequest(bytes) : null;
        }
        catch (IOException error) when (error is FileNotFoundException or DirectoryNotFoundException)
        {
            byte[]? snapshot = null;
            try { snapshot = EngineRecommendation.ReadLocalJson(Path.Combine(directory, "programa-capacity.json")); }
            catch (IOException) { }
            request = LocalRequest(workspace, now, name => ProviderUsage.FindExecutable(name) is not null, snapshot);
        }
        if (request is null || request.Input?.Length > EngineRecommendation.MaximumBytes) return null;
        var src = Path.GetDirectoryName(Path.GetDirectoryName(script))!;
        var config = Path.Combine(src, "bunfig.toml");
        return await RunAsync(bun, script, LocalFile(config) ? config : null, request, token);
    }

    private static bool LocalFile(string path)
    {
        if (path.Length < 3 || !char.IsAsciiLetter(path[0]) || path[1] != ':' || path[2] != '\\'
            || path.AsSpan(2).Contains(':') || new DriveInfo(path[..3]).DriveType != DriveType.Fixed) return false;
        var current = path[..3];
        foreach (var part in Path.GetFullPath(path)[3..].Split(Path.DirectorySeparatorChar))
        {
            current = Path.Join(current, part);
            if (!Path.Exists(current) || !EngineRecommendation.Resident(File.GetAttributes(current))) return false;
        }
        return File.Exists(current);
    }

    internal static async Task<EngineRecommendation?> RunAsync(string bun, string script, string? config,
        Request request, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var start = new ProcessStartInfo(bun)
        {
            WorkingDirectory = Path.GetDirectoryName(script)!,
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
        };
        start.Environment.Clear();
        foreach (var key in new[] { "SystemRoot", "USERPROFILE", "TEMP", "TMP", "LOCALAPPDATA", "APPDATA" })
            if (Environment.GetEnvironmentVariable(key) is { } value) start.Environment[key] = value;
        start.ArgumentList.Add("--no-env-file");
        if (config is not null) start.ArgumentList.Add("--config=" + config);
        start.ArgumentList.Add(script);
        start.ArgumentList.Add("--explain");
        if (request.Input is null)
        {
            start.ArgumentList.Add(request.Project);
            start.ArgumentList.Add(request.Revision);
        }
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(10));
        using var process = Process.Start(start);
        if (process is null) return null;
        try
        {
            var stop = deadline.Token;
            var drain = process.StandardError.BaseStream.CopyToAsync(Stream.Null, stop);
            var bytes = new byte[EngineRecommendation.MaximumBytes + 1];
            var output = process.StandardOutput.BaseStream.ReadAtLeastAsync(bytes, bytes.Length,
                throwOnEndOfStream: false, stop).AsTask();
            if (request.Input is { } input)
                await process.StandardInput.BaseStream.WriteAsync(input, stop).AsTask().WaitAsync(stop);
            process.StandardInput.Close();
            var count = await output.WaitAsync(stop);
            if (count == bytes.Length) return null;
            await process.WaitForExitAsync(stop);
            await drain.WaitAsync(stop);
            using var stream = new MemoryStream(bytes, 0, count, writable: false);
            return Parse(request, stream, process.ExitCode, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        }
        finally
        {
            try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
            catch (Exception error) when (error is InvalidOperationException or Win32Exception) { }
        }
    }
}
