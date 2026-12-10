using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32;

namespace Programa;

/// <summary>programa:// links, as on macOS (Sources/ExternalOpenPolicy.swift AppReference.settingsNavigationTarget):
/// `programa://settings` opens Settings and `programa://settings/<section>` opens it at a category or row.
/// The installed app registers the scheme for the current user (the Store package declares it in its
/// manifest); development builds register `programa-dev` and also take `programa`, as macOS Debug builds do.
/// Windows starts programa.exe with the link as an argument: the first instance opens it once its windows are
/// up, and a second instance hands it to the running one over its own pipe, then exits.</summary>
internal static class DeepLinks
{
    internal const string ReleaseScheme = "programa";
    internal const string DevelopmentScheme = "programa-dev";

    /// <summary>A pipe and argument hold one link at most this long; anything longer is not a link Programa opens.</summary>
    internal const int MaxLinkLength = 2048;

    /// <summary>Development builds also take programa-dev links.</summary>
    internal static bool IsDevelopment => BuildIdentity.DevSuffix.StartsWith("-dev", StringComparison.Ordinal);

    /// <summary>The scheme this build registers: none for smoke runs and the Store package (its manifest has it).</summary>
    internal static string? RegisteredScheme => BuildIdentity.IsSmoke || BuildIdentity.IsStore ? null
        : IsDevelopment ? DevelopmentScheme : ReleaseScheme;

    /// <summary>The first argument that is a Programa link, or null.</summary>
    internal static string? FromArguments(IEnumerable<string> args, bool development) =>
        args.FirstOrDefault(argument => argument.Length <= MaxLinkLength && IsProgramaScheme(SchemeOf(argument), development));

    private static string? SchemeOf(string link) => link.IndexOf(':') is > 0 and var colon ? link[..colon] : null;

    internal static bool IsProgramaScheme(string? scheme, bool development) =>
        string.Equals(scheme, ReleaseScheme, StringComparison.OrdinalIgnoreCase)
        || development && string.Equals(scheme, DevelopmentScheme, StringComparison.OrdinalIgnoreCase);

    /// <summary>Whether <paramref name="link"/> opens Settings, and at which settings.open target (null: the
    /// default category). One path segment at most; a target is tried as written, then lowercased, and
    /// `worktrees` opens Storage and `keyboard-shortcuts` the Shortcuts category, as on macOS. False for any
    /// other link, an unknown section or a deeper path, which then does nothing.</summary>
    internal static bool TryParseSettings(string link, bool development, out string? target)
    {
        target = null;
        if (link.Length > MaxLinkLength || !Uri.TryCreate(link, UriKind.Absolute, out var uri)) return false;
        if (!IsProgramaScheme(uri.Scheme, development) || !string.Equals(uri.Host, "settings", StringComparison.OrdinalIgnoreCase)) return false;
        var segments = uri.AbsolutePath.Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (segments.Length == 0) return true;
        if (segments.Length > 1) return false;
        var raw = Uri.UnescapeDataString(segments[0]);
        if (SettingsCatalog.Resolve(raw) is not null)
        {
            target = raw;
            return true;
        }
        var lower = raw.ToLowerInvariant();
        var alias = lower switch
        {
            "worktrees" => "storage",
            "keyboardshortcuts" or "keyboard-shortcuts" => "keyboardShortcuts",
            _ => lower,
        };
        if (SettingsCatalog.Resolve(alias) is null) return false;
        target = alias;
        return true;
    }

    // Registration (installed, unpackaged builds).

    private static string ClassesKey(string scheme) => $@"Software\Classes\{scheme}";

    /// <summary>The shell command Windows runs for a link: this executable, given the link as its one argument.</summary>
    internal static string OpenCommand(string executable) => $"\"{executable}\" \"%1\"";

    /// <summary>Points this build's scheme at this executable for the current user, unless it already does.</summary>
    internal static void Register()
    {
        if (RegisteredScheme is not { } scheme || Environment.ProcessPath is not { Length: > 0 } executable) return;
        try
        {
            var command = OpenCommand(executable);
            using (var existing = Registry.CurrentUser.OpenSubKey(ClassesKey(scheme) + @"\shell\open\command"))
                if (existing?.GetValue(null) as string == command) return;
            using var key = Registry.CurrentUser.CreateSubKey(ClassesKey(scheme));
            key.SetValue(null, "URL:Programa");
            key.SetValue("URL Protocol", "");
            using (var icon = key.CreateSubKey("DefaultIcon")) icon.SetValue(null, $"\"{executable}\",0");
            using (var open = key.CreateSubKey(@"shell\open\command")) open.SetValue(null, command);
            LaunchLog.Write($"links: registered {scheme}:// for {executable}");
        }
        catch (Exception error) when (error is UnauthorizedAccessException or IOException or System.Security.SecurityException)
        {
            LaunchLog.Write($"links: could not register {scheme}://: {error.Message}");
        }
    }

    /// <summary>Removes the scheme when the app is uninstalled, if it still points at this executable.</summary>
    internal static void Unregister()
    {
        if (RegisteredScheme is not { } scheme || Environment.ProcessPath is not { Length: > 0 } executable) return;
        try
        {
            using (var existing = Registry.CurrentUser.OpenSubKey(ClassesKey(scheme) + @"\shell\open\command"))
                if (existing?.GetValue(null) as string != OpenCommand(executable)) return;
            Registry.CurrentUser.DeleteSubKeyTree(ClassesKey(scheme), throwOnMissingSubKey: false);
        }
        catch (Exception error) when (error is UnauthorizedAccessException or IOException or System.Security.SecurityException) { }
    }

    // Handing a link to the running instance.

    /// <summary>The running instance's link pipe; development builds and the Store package have their own, like the control pipe.</summary>
    internal static string PipeName { get; } = $"programa{BuildIdentity.DevSuffix}-{Environment.UserName}-links";

    /// <summary>A link that arrived before the first window was up, opened by <see cref="Listen"/>.</summary>
    internal static string? Pending { get; set; }

    /// <summary>From a second instance: sends <paramref name="link"/> to the running one, letting it come to the
    /// foreground (this process has the right, since the user just opened the link). False when none answered.</summary>
    internal static bool Forward(string link)
    {
        try
        {
            using var pipe = new NamedPipeClientStream(".", PipeName, PipeDirection.Out, PipeOptions.CurrentUserOnly);
            pipe.Connect(2000);
            if (GetNamedPipeServerProcessId(pipe.SafePipeHandle, out var server)) AllowSetForegroundWindow(server);
            var bytes = Encoding.UTF8.GetBytes(link + "\n");
            pipe.Write(bytes, 0, bytes.Length);
            pipe.Flush();
            return true;
        }
        catch (Exception error) when (error is IOException or TimeoutException or UnauthorizedAccessException)
        {
            LaunchLog.Write($"links: could not hand the link to the running Programa: {error.Message}");
            return false;
        }
    }

    /// <summary>In the first instance: opens <see cref="Pending"/>, then each link a later launch sends, with
    /// <paramref name="open"/> on the caller's (UI) thread.</summary>
    internal static void Listen(Microsoft.UI.Dispatching.DispatcherQueue dispatcher, Action<string> open)
    {
        if (Pending is { } pending)
        {
            Pending = null;
            dispatcher.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () => open(pending));
        }
        _ = Task.Run(async () =>
        {
            while (true)
            {
                NamedPipeServerStream pipe;
                try
                {
                    pipe = new NamedPipeServerStream(PipeName, PipeDirection.In, 1, PipeTransmissionMode.Byte,
                        PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
                }
                catch (IOException error)
                {
                    LaunchLog.Write($"links: pipe {PipeName} unavailable: {error.Message}");
                    return;
                }
                await using (pipe)
                {
                    try
                    {
                        await pipe.WaitForConnectionAsync();
                        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(2));
                        if (await ReadLinkAsync(pipe, timeout.Token) is { } link) dispatcher.TryEnqueue(() => open(link));
                    }
                    catch (Exception error) when (error is IOException or OperationCanceledException) { }
                }
            }
        });
    }

    /// <summary>One line of UTF-8, at most <see cref="MaxLinkLength"/> bytes; null when longer or empty.</summary>
    internal static async Task<string?> ReadLinkAsync(Stream stream, CancellationToken cancellation)
    {
        var buffer = new byte[MaxLinkLength + 1];
        var length = 0;
        while (length < buffer.Length)
        {
            var read = await stream.ReadAsync(buffer.AsMemory(length), cancellation);
            if (read == 0) break;
            var end = Array.IndexOf(buffer, (byte)'\n', length, read);
            length += read;
            if (end >= 0)
            {
                length = end;
                break;
            }
        }
        if (length == 0 || length > MaxLinkLength) return null;
        return Encoding.UTF8.GetString(buffer, 0, length).TrimEnd('\r');
    }

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetNamedPipeServerProcessId(Microsoft.Win32.SafeHandles.SafePipeHandle pipe, out uint serverProcessId);

    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AllowSetForegroundWindow(uint processId);
}
