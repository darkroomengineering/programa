using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Programa;

/// <summary>One key per confirmation. Neither account identifiers nor process output leave this probe.</summary>
internal sealed class EngineAccountProbe
{
    private readonly byte[] _key = RandomNumberGenerator.GetBytes(32);
    private const int OutputLimit = 64 * 1024;
    private static readonly string[] RemovedVariables =
    [
        "ANTHROPIC_API_KEY", "CLAUDE_API_KEY", "OPENAI_API_KEY", "CODEX_API_KEY", "GEMINI_API_KEY",
        "GOOGLE_API_KEY", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN", "GH_TOKEN", "GITHUB_TOKEN",
        "LINEAR_API_KEY", "DARKY_TOKEN",
    ];

    internal static long Now() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    // The terminal host inherits its own environment. Explicit empty overrides keep it from
    // supplying an API key after the account probe ran without it.
    internal static void ClearOverrides(IDictionary<string, string> environment)
    {
        foreach (var name in RemovedVariables) environment[name] = "";
    }

    internal sealed record Invocation(string Program, string[] Arguments);

    // Loading a split and projecting its UI can both try to start it. A failed verified
    // launch may never retry the command or fall through to the user's default shell.
    internal sealed class SplitLaunch(Invocation invocation, long observedAt)
    {
        private Invocation? _pending = invocation;

        internal Invocation? Take(long now, bool reattach, string? directory)
        {
            var pending = Interlocked.Exchange(ref _pending, null);
            return reattach || directory is null || now - observedAt > EngineAccountGate.EvidenceFreshnessMs
                || observedAt > now + EngineAccountGate.EvidenceMaxFutureSkewMs ? null : pending;
        }
    }

    // local_pty uses PtyOptions::default (escape_args=false). ConPTY joins the arguments with
    // spaces, matching StartInfo.Arguments. Keep cmd's /s outer quotes and the shim path's inner pair.
    internal static Invocation Command(string executable, params string[] args)
    {
        if (args.Any(arg => arg.Length == 0 || !arg.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '.')))
            throw new ArgumentException("Invalid Engine argument", nameof(args));
        if (!executable.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase)) return new(executable, args);
        var shim = executable[(executable.LastIndexOf('\\') + 1)..^4].ToLowerInvariant();
        if (EngineAccountGate.LaunchCommand(shim) is null || !EngineAccountGate.IsSafeExecutablePath(executable, shim)
            || executable.IndexOfAny(['&', '!', '^']) >= 0)
            throw new ArgumentException("Invalid Engine shim", nameof(executable));
        return new(Path.Combine(Environment.SystemDirectory, "cmd.exe"),
            ["/d", "/v:off", "/s", "/c", $"\"\"{executable}\" {string.Join(' ', args)}\""]);
    }

    internal static ProcessStartInfo StartInfo(string executable, string harness)
    {
        if (!EngineAccountGate.IsSafeExecutablePath(executable, harness))
            throw new ArgumentException("Invalid Engine executable", nameof(executable));
        var invocation = harness switch
        {
            "claude" => Command(executable, "auth", "status", "--json"),
            "codex" => Command(executable, "app-server"),
            "agy" => Command(executable, "login", "--status"),
            _ => throw new ArgumentException("Unknown Engine harness", nameof(harness)),
        };
        var start = new ProcessStartInfo(invocation.Program)
        {
            WorkingDirectory = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            CreateNoWindow = true,
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false),
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
        };
        foreach (var name in RemovedVariables) start.Environment.Remove(name);
        if (executable.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase))
            start.Arguments = string.Join(' ', invocation.Arguments);
        else
            foreach (var argument in invocation.Arguments) start.ArgumentList.Add(argument);
        return start;
    }

    // Called on a background thread by the synchronous gate. Never run a command from a report.
    internal EngineAccountEvidence Probe(string harness)
    {
        var unknown = new EngineAccountEvidence.Unverifiable(harness);
        try
        {
            if (EngineAccountGate.LaunchCommand(harness) is not { } name) return unknown;
            if (ProviderUsage.FindExecutable(name) is not { } path) return new EngineAccountEvidence.NotInstalled(harness);
            if (!EngineAccountGate.IsSafeExecutablePath(path, name)) return unknown;
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            using var process = Process.Start(StartInfo(path, harness));
            if (process is null) return unknown;
            try
            {
                return ReadAccountAsync(process, harness, path, timeout.Token).GetAwaiter().GetResult();
            }
            finally
            {
                try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
                catch (Exception e) when (e is InvalidOperationException or System.ComponentModel.Win32Exception) { }
            }
        }
        catch (Exception error) when (error is IOException or OperationCanceledException or InvalidOperationException
            or ArgumentException or InvalidDataException or FormatException or System.ComponentModel.Win32Exception
            or UnauthorizedAccessException or JsonException)
        {
            return unknown;
        }
    }

    internal async Task<EngineAccountEvidence> ReadAccountAsync(Process process, string harness, string path,
        CancellationToken token)
    {
        if (harness == "codex")
        {
            using var drain = CancellationTokenSource.CreateLinkedTokenSource(token);
            var stderr = ReadBoundedAsync(process.StandardError, drain.Token);
            string response;
            try { response = await ReadCodexAsync(process.StandardOutput, process.StandardInput, token); }
            finally
            {
                await drain.CancelAsync();
                try { await stderr; }
                catch (OperationCanceledException) when (drain.IsCancellationRequested) { }
            }
            if (token.IsCancellationRequested || process.HasExited && process.ExitCode != 0)
                return new EngineAccountEvidence.Unverifiable(harness);
            return EngineAccountGate.ParseCodexAccountResponse(response, _key, Now(), path);
        }
        process.StandardInput.Close();
        var error = ReadBoundedAsync(process.StandardError, token);
        var output = ReadBoundedAsync(process.StandardOutput, token);
        await Task.WhenAll(output, error, process.WaitForExitAsync(token));
        return harness switch
        {
            "claude" => EngineAccountGate.ParseClaudeStatus(await output, process.ExitCode, _key, Now(), path),
            "agy" => EngineAccountGate.ParseAgyStatus(await output, await error, process.ExitCode, _key, Now(), path),
            _ => new EngineAccountEvidence.Unverifiable(harness),
        };
    }

    private static async Task<string> ReadBoundedAsync(TextReader reader, CancellationToken token)
    {
        var text = new StringBuilder();
        var buffer = new char[4096];
        while (true)
        {
            var count = await reader.ReadAsync(buffer.AsMemory(), token).AsTask().WaitAsync(token);
            if (count == 0) return text.ToString();
            if (text.Length + count > OutputLimit) throw new InvalidDataException();
            text.Append(buffer, 0, count);
        }
    }

    // The app-server remains alive after replying. Consume newline-delimited replies without
    // waiting for EOF. Bound the whole exchange, including notifications and unterminated lines.
    internal static async Task<string> ReadCodexAsync(TextReader output, TextWriter input, CancellationToken token)
    {
        async Task Send(string message)
        {
            await input.WriteAsync((message + "\n").AsMemory(), token).WaitAsync(token);
            await input.FlushAsync(token).WaitAsync(token);
        }
        await Send("""{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"clientInfo":{"name":"programa","version":"1"},"capabilities":{}}}""");
        var initialized = false;
        var buffer = new char[4096];
        var pending = new StringBuilder();
        var received = 0;
        while (true)
        {
            var count = await output.ReadAsync(buffer.AsMemory(), token).AsTask().WaitAsync(token);
            if (count == 0 || (received += count) > OutputLimit) throw new InvalidDataException();
            for (var index = 0; index < count; index++)
            {
                if (buffer[index] != '\n') { pending.Append(buffer[index]); continue; }
                var line = pending.ToString();
                pending.Clear();
                using var document = JsonDocument.Parse(line, new JsonDocumentOptions { AllowDuplicateProperties = false });
                var message = document.RootElement;
                if (!message.TryGetProperty("id", out var id)) continue;
                if (id.GetInt32() != (initialized ? 1 : 0) || message.TryGetProperty("error", out _)
                    || !message.TryGetProperty("result", out _)) throw new InvalidDataException();
                if (initialized) return line;
                initialized = true;
                await Send("""{"jsonrpc":"2.0","method":"initialized","params":{}}""");
                await Send("""{"jsonrpc":"2.0","id":1,"method":"account/read","params":{"refreshToken":false}}""");
            }
        }
    }
}
