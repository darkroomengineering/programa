using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Programa;

/// <summary>One Global chat turn with the Codex or Claude Code CLI, as macOS's GlobalChatProviderRunner:
/// no tools, no MCP servers, no approvals and a read-only sandbox, in the chat's own folder, with 100
/// seconds and 4 MB of output at most. Claude runs `--print` once per turn and resumes its session;
/// Codex runs `app-server` and resumes its thread.</summary>
internal sealed class GlobalChatProviderRunner : IGlobalChatRunner
{
    internal static readonly TimeSpan Deadline = TimeSpan.FromSeconds(100);
    private const int OutputLimit = 4 * 1024 * 1024;

    internal static readonly string[] DisabledCodexFeatures =
    [
        "apps", "browser_use", "computer_use", "hooks", "image_generation", "multi_agent", "multi_agent_v2",
        "plugins", "remote_control", "remote_plugin", "shell_snapshot", "shell_tool", "tool_suggest", "unified_exec",
    ];

    /// <summary>Ends the providers that are running and refuses new ones, as macOS's endProvidersForQuit. The quit calls
    /// it, so a chat first opened once the quit began is refused too.</summary>
    internal static void EndProvidersForQuit() => ProviderProcess.Quit();

    /// <summary>Lets a test undo <see cref="EndProvidersForQuit"/>; the quit state is process-wide.</summary>
    internal static void ResetQuitForTesting() => ProviderProcess.ResetQuit();

    /// <summary>Runs on the thread pool, so starting and reading the CLI never holds up the UI.</summary>
    public Task<GlobalProviderReply> RunAsync(GlobalChatProvider provider, string prompt, string? sessionId, string directory, CancellationToken token) =>
        Task.Run(() => RunTurnAsync(provider, prompt, sessionId, directory, token), CancellationToken.None);

    private static async Task<GlobalProviderReply> RunTurnAsync(GlobalChatProvider provider, string prompt, string? sessionId, string directory, CancellationToken token)
    {
        if (!ProviderProcess.Admits) throw new GlobalProviderException(GlobalProviderRunError.Failed);
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(Deadline);
        if (ProviderUsage.FindExecutable(provider.Raw()) is not { } executable) throw new GlobalProviderException(GlobalProviderRunError.ExecutableUnavailable);
        try
        {
            return provider == GlobalChatProvider.Codex
                ? await RunCodexAsync(executable, directory, prompt, sessionId, deadline.Token)
                : await RunClaudeAsync(executable, directory, prompt, sessionId, deadline.Token);
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested)
        {
            throw new GlobalProviderException(GlobalProviderRunError.TimedOut);
        }
        catch (Exception error) when (error is IOException or JsonException or InvalidOperationException or ObjectDisposedException)
        {
            throw new GlobalProviderException(GlobalProviderRunError.Failed);
        }
    }

    // Claude Code

    private static async Task<GlobalProviderReply> RunClaudeAsync(string executable, string directory, string prompt, string? sessionId, CancellationToken token)
    {
        var requested = ValidatedSessionId(sessionId) ?? Guid.NewGuid();
        using (var account = ProviderProcess.Start(executable, ["auth", "status", "--json"], directory, token))
        {
            account.CloseInput();
            var status = await account.ReadToEndAsync(token);
            await account.WaitAsync(token);
            if (!SignedIn(status, out var loggedIn)) throw new GlobalProviderException(GlobalProviderRunError.Failed);
            if (!loggedIn) throw new GlobalProviderException(GlobalProviderRunError.AuthenticationRequired);
        }
        // The empty MCP configuration goes in a file: JSON on the command line does not survive cmd.exe
        // when Claude is an npm .cmd shim.
        var mcpConfig = Path.Combine(directory, "empty-mcp.json");
        await File.WriteAllTextAsync(mcpConfig, """{"mcpServers":{}}""", token);
        var id = requested.ToString("D");
        using var worker = ProviderProcess.Start(executable,
        [
            "--print", "--input-format", "text", "--output-format", "json", "--safe-mode", "--restricted",
            "--tools", "", "--strict-mcp-config", "--mcp-config", mcpConfig,
            "--permission-prompts", "none", sessionId is null ? "--session-id" : "--resume", id,
        ], directory, token);
        await worker.WriteAsync(Encoding.UTF8.GetBytes(prompt), token);
        worker.CloseInput();
        var output = await worker.ReadToEndAsync(token);
        var exit = await worker.WaitAsync(token);
        if (exit != 0 || ClaudeResult(output, requested) is not { } text) throw new GlobalProviderException(GlobalProviderRunError.Failed);
        return Reply(text, id);
    }

    /// <summary>`claude auth status --json`'s loggedIn; false when the output is not that object.</summary>
    internal static bool SignedIn(string output, out bool loggedIn)
    {
        loggedIn = false;
        try
        {
            if (JsonNode.Parse(output) is JsonObject root && root["loggedIn"] is JsonValue value && value.TryGetValue<bool>(out loggedIn)) return true;
        }
        catch (JsonException) { }
        return false;
    }

    /// <summary>The answer of `claude --print --output-format json`: a result that is not an error,
    /// for the session asked for; null otherwise.</summary>
    internal static string? ClaudeResult(string output, Guid session)
    {
        try
        {
            if (JsonNode.Parse(output) is not JsonObject root) return null;
            return Text(root["type"]) == "result" && root["is_error"] is JsonValue error && error.TryGetValue<bool>(out var isError) && !isError
                && Guid.TryParse(Text(root["session_id"]), out var id) && id == session ? Text(root["result"]) : null;
        }
        catch (JsonException) { return null; }
    }

    // Codex

    private static async Task<GlobalProviderReply> RunCodexAsync(string executable, string directory, string prompt, string? sessionId, CancellationToken token)
    {
        var requested = ValidatedSessionId(sessionId);
        List<string> arguments =
        [
            "app-server", "--stdio", "-c", "model_provider=\"openai\"", "-c", "web_search=\"disabled\"",
            "-c", "sandbox_mode=\"read-only\"", "-c", "approval_policy=\"never\"",
            .. DisabledCodexFeatures.SelectMany(feature => new[] { "--disable", feature }),
        ];
        var client = await CodexClient.StartAsync(executable, arguments, directory, token);
        try
        {
            var enabled = await client.EnabledServersAsync(directory, token);
            if (enabled.Count > 0)
            {
                if (DisabledMcpTable(enabled) is not { } table) throw new GlobalProviderException(GlobalProviderRunError.PolicyConflict);
                client.Dispose();
                client = await CodexClient.StartAsync(executable, [.. arguments, "-c", table], directory, token);
                if ((await client.EnabledServersAsync(directory, token)).Count > 0) throw new GlobalProviderException(GlobalProviderRunError.PolicyConflict);
            }
            var account = await client.RequestAsync("account/read", 2, new JsonObject { ["refreshToken"] = false }, token);
            if (account["requiresOpenaiAuth"] is JsonValue requires && requires.TryGetValue<bool>(out var needsAuth) && needsAuth && account["account"] is null)
                throw new GlobalProviderException(GlobalProviderRunError.AuthenticationRequired);

            JsonObject thread;
            if (requested is { } resumed)
            {
                try
                {
                    thread = await client.RequestAsync("thread/resume", 3, new JsonObject
                    {
                        ["threadId"] = resumed.ToString("D"), ["cwd"] = directory, ["approvalPolicy"] = "never", ["sandbox"] = "read-only", ["excludeTurns"] = true,
                    }, token);
                }
                catch (GlobalProviderException error) when (error.Error == GlobalProviderRunError.Failed)
                {
                    throw new GlobalProviderException(GlobalProviderRunError.SessionUnavailable);
                }
                if (ThreadId(thread) != resumed) throw new GlobalProviderException(GlobalProviderRunError.SessionUnavailable);
            }
            else
            {
                thread = await client.RequestAsync("thread/start", 3, new JsonObject
                {
                    ["cwd"] = directory, ["approvalPolicy"] = "never", ["sandbox"] = "read-only", ["environments"] = new JsonArray(), ["dynamicTools"] = new JsonArray(),
                }, token);
            }
            if (ThreadId(thread) is not { } threadGuid) throw new GlobalProviderException(GlobalProviderRunError.Failed);
            var threadId = threadGuid.ToString("D");
            var answer = await client.TurnAsync(threadId, prompt, token);
            return Reply(answer, threadId);
        }
        finally { client.Dispose(); }
    }

    private static Guid? ThreadId(JsonObject envelope) =>
        envelope["thread"] is JsonObject thread && Guid.TryParse(Text(thread["id"]), out var id) ? id : null;

    /// <summary>The -c override that turns off each enabled MCP server: Codex merges tables
    /// recursively, so an empty table would leave them all on. Null for a name it cannot write.</summary>
    internal static string? DisabledMcpTable(IReadOnlyCollection<string> names)
    {
        if (names.Count > 128 || !names.All(name => name.Length is > 0 and <= 100 && name.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '.' or '_'))) return null;
        return "mcp_servers={" + string.Join(',', names.Order(StringComparer.Ordinal).Select(name => $"\"{name}\"={{enabled=false}}")) + "}";
    }

    /// <summary>Whether `config/read`'s answer holds the policy every Global turn runs under.</summary>
    internal static bool PolicyHolds(JsonObject config)
    {
        if (Text(config["model_provider"]) != "openai" || Text(config["approval_policy"]) != "never"
            || Text(config["sandbox_mode"]) != "read-only" || Text(config["web_search"]) != "disabled") return false;
        var features = config["features"] as JsonObject;
        return DisabledCodexFeatures.All(feature => features?[feature] is JsonValue value && value.TryGetValue<bool>(out var on) && !on);
    }

    /// <summary>A Codex item's text when it is the agent's final answer.</summary>
    internal static string? CodexAnswer(JsonNode? item) =>
        item is JsonObject value && Text(value["type"]) == "agentMessage" && Text(value["phase"]) is null or "final_answer" ? Text(value["text"]) : null;

    private sealed class CodexClient : IDisposable
    {
        private readonly ProviderProcess _worker;

        private CodexClient(ProviderProcess worker) => _worker = worker;

        internal static async Task<CodexClient> StartAsync(string executable, IReadOnlyList<string> arguments, string directory, CancellationToken token)
        {
            var client = new CodexClient(ProviderProcess.Start(executable, arguments, directory, token));
            try
            {
                await client.RequestAsync("initialize", 0, new JsonObject
                {
                    ["clientInfo"] = new JsonObject { ["name"] = "programa", ["title"] = "Programa", ["version"] = BuildIdentity.Version.Length > 0 ? BuildIdentity.Version : "0" },
                    // Codex gates the empty environments list behind its experimental protocol.
                    ["capabilities"] = new JsonObject { ["experimentalApi"] = true, ["requestAttestation"] = false },
                }, token);
                await client.SendAsync("initialized", null, new JsonObject(), token);
                return client;
            }
            catch
            {
                client.Dispose();
                throw;
            }
        }

        internal async Task<List<string>> EnabledServersAsync(string directory, CancellationToken token)
        {
            var response = await RequestAsync("config/read", 1, new JsonObject { ["cwd"] = directory }, token);
            if (response["config"] is not JsonObject config || !PolicyHolds(config)) throw new GlobalProviderException(GlobalProviderRunError.PolicyConflict);
            return (config["mcp_servers"] as JsonObject ?? new JsonObject())
                .Where(pair => pair.Value is JsonObject server && server["enabled"] is JsonValue enabled && enabled.TryGetValue<bool>(out var on) && on)
                .Select(pair => pair.Key).ToList();
        }

        internal async Task<JsonObject> RequestAsync(string method, int id, JsonObject parameters, CancellationToken token)
        {
            await SendAsync(method, id, parameters, token);
            while (await _worker.ReadLineAsync(token) is { } line)
            {
                var message = Parse(line);
                // Codex asking anything (an approval, a tool) breaks the policy the turn runs under.
                if (message["id"] is not null && message["method"] is not null) throw new GlobalProviderException(GlobalProviderRunError.PolicyConflict);
                if (message["id"] is JsonValue value && value.TryGetValue<int>(out var answered) && answered == id)
                    return message["result"] as JsonObject ?? throw new GlobalProviderException(GlobalProviderRunError.Failed);
            }
            throw new GlobalProviderException(GlobalProviderRunError.Failed);
        }

        internal async Task<string> TurnAsync(string threadId, string prompt, CancellationToken token)
        {
            const int requestId = 4;
            await SendAsync("turn/start", requestId, new JsonObject
            {
                ["threadId"] = threadId,
                ["input"] = new JsonArray(new JsonObject { ["type"] = "text", ["text"] = prompt, ["text_elements"] = new JsonArray() }),
                ["environments"] = new JsonArray(),
            }, token);
            string? turnId = null;
            var answers = new Dictionary<string, string>(StringComparer.Ordinal);
            JsonObject? completed = null;
            while (await _worker.ReadLineAsync(token) is { } line)
            {
                var message = Parse(line);
                var method = Text(message["method"]);
                if (message["id"] is not null && method is not null) throw new GlobalProviderException(GlobalProviderRunError.PolicyConflict);
                if (message["id"] is JsonValue value && value.TryGetValue<int>(out var answered) && answered == requestId)
                    turnId = Text((message["result"] as JsonObject)?["turn"]?["id"]) ?? throw new GlobalProviderException(GlobalProviderRunError.Failed);
                var parameters = message["params"] as JsonObject;
                switch (method)
                {
                    case "item/completed" when Text(parameters?["threadId"]) == threadId && CodexAnswer(parameters?["item"]) is { } answer && Text(parameters?["turnId"]) is { } itemTurn:
                        answers[itemTurn] = answer;
                        break;
                    case "turn/completed" when Text(parameters?["threadId"]) == threadId:
                        completed = parameters?["turn"] as JsonObject;
                        break;
                }
                if (turnId is not null && completed is not null && Text(completed["id"]) == turnId)
                {
                    var items = (completed["items"] as JsonArray ?? new JsonArray()).Reverse().Select(CodexAnswer).OfType<string>();
                    if (Text(completed["status"]) != "completed" || (items.FirstOrDefault() ?? answers.GetValueOrDefault(turnId)) is not { } text)
                        throw new GlobalProviderException(GlobalProviderRunError.Failed);
                    return text;
                }
            }
            throw new GlobalProviderException(GlobalProviderRunError.Failed);
        }

        private Task SendAsync(string method, int? id, JsonObject parameters, CancellationToken token)
        {
            var message = new JsonObject();
            if (id is { } value) message["id"] = value;
            message["method"] = method;
            message["params"] = parameters;
            return _worker.WriteAsync(Encoding.UTF8.GetBytes(message.ToJsonString() + "\n"), token);
        }

        private static JsonObject Parse(string line) =>
            JsonNode.Parse(line) as JsonObject ?? throw new GlobalProviderException(GlobalProviderRunError.Failed);

        public void Dispose() => _worker.Dispose();
    }

    private static Guid? ValidatedSessionId(string? id)
    {
        if (id is null) return null;
        return Guid.TryParse(id, out var value) ? value : throw new GlobalProviderException(GlobalProviderRunError.SessionUnavailable);
    }

    private static GlobalProviderReply Reply(string text, string sessionId)
    {
        var trimmed = text.Trim();
        if (trimmed.Length == 0 || Utf8Text.Bytes(trimmed) > 16 * 1024) throw new GlobalProviderException(GlobalProviderRunError.Failed);
        return new GlobalProviderReply(trimmed, sessionId);
    }

    private static string? Text(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;

    /// <summary>A provider CLI with only the environment it needs (no PROGRAMA_* variables, so it does
    /// not report to a terminal), stdin and stdout piped, at most 4 MB read, killed with its children
    /// when disposed or when Programa quits.</summary>
    private sealed class ProviderProcess : IDisposable
    {
        private static readonly string[] KeptVariables =
        [
            "SystemRoot", "SystemDrive", "windir", "ComSpec", "PATHEXT", "PATH", "USERPROFILE", "HOMEDRIVE", "HOMEPATH",
            "APPDATA", "LOCALAPPDATA", "ProgramData", "ProgramFiles", "ProgramFiles(x86)", "ProgramW6432", "CommonProgramFiles",
            "TEMP", "TMP", "USERNAME", "USERDOMAIN", "COMPUTERNAME", "NUMBER_OF_PROCESSORS", "PROCESSOR_ARCHITECTURE", "OS", "LANG", "LC_ALL",
        ];

        private static readonly Lock Gate = new();
        /// <summary>The running providers, or null once Programa is quitting: nothing new starts then.</summary>
        private static HashSet<ProviderProcess>? _running = [];

        private readonly Process _process;
        private int _received;

        internal static bool Admits
        {
            get { lock (Gate) return _running is not null; }
        }

        internal static void Quit()
        {
            HashSet<ProviderProcess>? owned;
            lock (Gate)
            {
                owned = _running;
                _running = null;
            }
            foreach (var provider in owned ?? []) provider.Kill();
        }

        internal static void ResetQuit()
        {
            lock (Gate) _running ??= [];
        }

        private ProviderProcess(Process process) => _process = process;

        internal static ProviderProcess Start(string executable, IEnumerable<string> arguments, string directory, CancellationToken token)
        {
            var script = executable.EndsWith(".cmd", StringComparison.OrdinalIgnoreCase) || executable.EndsWith(".bat", StringComparison.OrdinalIgnoreCase);
            var start = new ProcessStartInfo(script ? Environment.GetEnvironmentVariable("ComSpec") ?? "cmd.exe" : executable)
            {
                WorkingDirectory = directory, CreateNoWindow = true, UseShellExecute = false,
                RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8,
            };
            if (script) foreach (var argument in new[] { "/d", "/c", executable }) start.ArgumentList.Add(argument);
            foreach (var argument in arguments) start.ArgumentList.Add(argument);
            var inherited = start.Environment.ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.OrdinalIgnoreCase);
            start.Environment.Clear();
            foreach (var name in KeptVariables)
                if (inherited.GetValueOrDefault(name) is { } value) start.Environment[name] = value;
            Process process;
            token.ThrowIfCancellationRequested();
            try { process = Process.Start(start) ?? throw new GlobalProviderException(GlobalProviderRunError.ExecutableUnavailable); }
            catch (Exception error) when (error is System.ComponentModel.Win32Exception or InvalidOperationException)
            {
                throw new GlobalProviderException(GlobalProviderRunError.ExecutableUnavailable);
            }
            // stderr is read and dropped, so a chatty provider never fills the pipe and stalls.
            process.ErrorDataReceived += (_, _) => { };
            process.BeginErrorReadLine();
            var provider = new ProviderProcess(process);
            bool admitted;
            lock (Gate) admitted = _running?.Add(provider) ?? false;
            if (admitted) return provider;
            // The quit began while it was starting.
            provider.Dispose();
            throw new GlobalProviderException(GlobalProviderRunError.Failed);
        }

        internal async Task WriteAsync(byte[] bytes, CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            await _process.StandardInput.BaseStream.WriteAsync(bytes, token);
            await _process.StandardInput.BaseStream.FlushAsync(token);
        }

        internal void CloseInput()
        {
            try { _process.StandardInput.Close(); }
            catch (IOException) { }
        }

        internal async Task<string?> ReadLineAsync(CancellationToken token)
        {
            while (await _process.StandardOutput.ReadLineAsync(token) is { } line)
            {
                Count(line.Length + 1);
                if (line.Length > 0) return line;
            }
            return null;
        }

        internal async Task<string> ReadToEndAsync(CancellationToken token)
        {
            var builder = new StringBuilder();
            var buffer = new char[16 * 1024];
            int read;
            while ((read = await _process.StandardOutput.ReadAsync(buffer.AsMemory(), token)) > 0)
            {
                Count(read);
                builder.Append(buffer, 0, read);
            }
            return builder.ToString();
        }

        internal async Task<int> WaitAsync(CancellationToken token)
        {
            await _process.WaitForExitAsync(token);
            return _process.ExitCode;
        }

        private void Count(int characters)
        {
            _received += characters;
            if (_received > OutputLimit) throw new GlobalProviderException(GlobalProviderRunError.Failed);
        }

        private void Kill()
        {
            try { if (!_process.HasExited) _process.Kill(entireProcessTree: true); }
            catch (Exception error) when (error is InvalidOperationException or System.ComponentModel.Win32Exception or AggregateException) { }
        }

        public void Dispose()
        {
            lock (Gate) _running?.Remove(this);
            Kill();
            _process.Dispose();
        }
    }
}
