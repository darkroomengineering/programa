using Darkroom.AppLink.Windows;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
#if !PROGRAMA_MSIX
using Velopack;
#endif
using WinRT;

namespace Programa;

public static class Program
{
#if PROGRAMA_WALKTHROUGHS
    // A walkthrough drives a whole scene, so it gets longer; its runner kills it after 5 minutes.
    private static int SmokeWatchdogSeconds => Walkthrough.Current is null ? 25 : 240;
#else
    private const int SmokeWatchdogSeconds = 25;
#endif

    [STAThread]
    public static void Main(string[] args)
    {
#if !PROGRAMA_MSIX
        // Must run before anything else, --version included: Velopack's install, update and
        // uninstall hooks start the app with arguments that are handled and exit here.
        VelopackApp.Build().OnBeforeUninstallFastCallback(_ => DeepLinks.Unregister()).Run();
#endif

        if (args.FirstOrDefault() == CompanionDiscovery.LaunchArgument)
        {
            using var output = SettingsCheck.Utf8Writer(Console.OpenStandardOutput());
            using var error = SettingsCheck.Utf8Writer(Console.OpenStandardError());
            try
            {
                Environment.ExitCode = CompanionDiscovery.Run(args[1..],
                    () => BrowseeWindowsStatus.ReadAsync().GetAwaiter().GetResult(), output, error);
            }
            catch (Exception failure) when (failure is IOException or UnauthorizedAccessException or InvalidOperationException
                or TimeoutException or System.Text.Json.JsonException)
            {
                error.WriteLine("Couldn’t check companion apps. Try again.");
                Environment.ExitCode = 2;
            }
            return;
        }

        if (args.Any(argument => argument is "--version" or "-V"))
        {
            Console.WriteLine(BuildIdentity.Value);
            return;
        }
        // Headless modes behind `programa config check` and `programa themes`, which read stdout from a pipe.
        if (args.FirstOrDefault() is SettingsCheck.LaunchArgument or ThemesCommand.LaunchArgument)
        {
            using var output = SettingsCheck.Utf8Writer(Console.OpenStandardOutput());
            using var error = SettingsCheck.Utf8Writer(Console.OpenStandardError());
            Environment.Exit(args[0] == SettingsCheck.LaunchArgument
                ? SettingsCheck.Run(args.ElementAtOrDefault(1), ShortcutSettings.SettingsPath, output, error)
                : ThemesCommand.Run(args[1..], ShortcutSettings.SettingsPath, ThemesCommand.ThemeDirectories(), output, error));
        }
        var conptyLoaded = LoadBundledConpty();
        if (args.Contains("--verify-native-libraries", StringComparer.Ordinal))
        {
            using var core = new CoreClient();
            _ = core.Snapshot();
            _ = NativeProbe.programa_terminal_is_terminated(nint.Zero);
            var openConsole = File.Exists(Path.Combine(AppContext.BaseDirectory, "OpenConsole.exe"));
            Console.WriteLine(conptyLoaded && openConsole ? "ok" : "bundled ConPTY missing (conpty.dll or OpenConsole.exe)");
            if (!conptyLoaded || !openConsole) Environment.Exit(1);
            return;
        }

#if PROGRAMA_WALKTHROUGHS
        if (Walkthrough.Requested && Walkthrough.Current is null)
        {
            Console.Error.WriteLine(Walkthrough.Usage);
            Environment.Exit(2);
        }
#endif
        var smoke = BuildIdentity.IsSmoke;

        AppDomain.CurrentDomain.UnhandledException += (_, eventArgs) =>
        {
            var error = eventArgs.ExceptionObject as Exception ?? new Exception($"Non-Exception unhandled object: {eventArgs.ExceptionObject}");
            LaunchLog.ReportFatal("Programa failed to start", error);
        };

        if (smoke)
        {
            // MainWindow's own smoke check only starts once the window has activated, and
            // caps itself at 20s waiting for a terminal snapshot. This is a second, wider
            // net for the case that MainWindow never activates at all -- e.g. Application.Start
            // itself blocks forever on a runner with no interactive desktop session, rather
            // than throwing. Runs on the thread pool, so it fires even if the STA/UI thread
            // is the one that's stuck; Environment.Exit terminates the whole process
            // regardless of what any other thread is doing.
            _ = Task.Delay(TimeSpan.FromSeconds(SmokeWatchdogSeconds)).ContinueWith(_ =>
            {
#if PROGRAMA_WALKTHROUGHS
                if (Walkthrough.Current is { } walkthrough)
                {
                    LaunchLog.Write(WalkthroughRun.DescribeStall());
                    // Should this hang as well, the runner kills the process a minute later; the line above is already written.
                    WalkthroughRun.DumpStacks(walkthrough);
                    // Environment.Exit can itself wait on whatever is stuck, so this process ends outright.
                    using var self = System.Diagnostics.Process.GetCurrentProcess();
                    self.Kill();
                }
#endif
                LaunchLog.Write("smoke: watchdog fired -- Application.Start never reached a shown window in time");
                Environment.Exit(1);
            }, TaskScheduler.Default);
        }

        try
        {
            // A second UI would restore the same session IDs and prune the first one's live shells.
            using var identity = WindowsIdentity.GetCurrent();
            var user = identity.User ?? throw new InvalidOperationException("Could not identify the current Windows user.");
            using var instance = new Mutex(false, $"Darkroom.Programa{BuildIdentity.DevSuffix}.{user}",
                new NamedWaitHandleOptions { CurrentSessionOnly = false }, out var firstInstance);
            var link = smoke ? null : DeepLinks.FromArguments(args, DeepLinks.IsDevelopment);
            if (!firstInstance)
            {
                // A programa:// link opened while Programa runs goes to the running instance.
                if (link is not null && DeepLinks.Forward(link)) LaunchLog.Write("launch skipped: link handed to the running Programa");
                else LaunchLog.Write("launch skipped: this Programa instance is already running");
                return;
            }
            DeepLinks.Pending = link;
            DeepLinks.Register();
            LaunchLog.Write($"launch: starting (smoke={smoke}, conpty={(conptyLoaded ? "bundled" : "inbox")})");
            ComWrappersSupport.InitializeComWrappers();
            Application.Start(_1 =>
            {
                var dispatcher = DispatcherQueue.GetForCurrentThread();
                SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(dispatcher));
                _ = new App(smoke);
            });
        }
        catch (Exception error)
        {
            LaunchLog.ReportFatal("Programa failed to start", error);
            Environment.Exit(1);
        }
    }

    /// <summary>Loads the bundled conpty.dll from the app folder (the extraction folder for
    /// single-file builds, where the exe's own folder is not). The terminal library asks for
    /// "conpty.dll" by name and Windows reuses a loaded module of that name, so every session runs
    /// on the OpenConsole.exe beside it. False leaves sessions on the inbox ConPTY.</summary>
    private static bool LoadBundledConpty() =>
        NativeLibrary.TryLoad(Path.Combine(AppContext.BaseDirectory, "conpty.dll"), out _);
}

internal static partial class NativeProbe
{
    [LibraryImport("programa_terminal")]
    internal static partial byte programa_terminal_is_terminated(nint session);
}

public static class BuildIdentity
{
    private static readonly IReadOnlyDictionary<string, string> Metadata = Assembly
        .GetExecutingAssembly()
        .GetCustomAttributes<AssemblyMetadataAttribute>()
        .ToDictionary(attribute => attribute.Key, attribute => attribute.Value ?? "", StringComparer.Ordinal);

    public static string Value => $"programa {Get("ProgramaVersion")} (build {Get("ProgramaBuild")}, commit {Get("ProgramaCommit")})";

    public static string Version => Get("ProgramaVersion");

    public static string Build => Get("ProgramaBuild");

    public static string Commit => Get("ProgramaCommit");

    private static string Get(string key) => Metadata.TryGetValue(key, out var value) ? value : "unknown";

#if PROGRAMA_WALKTHROUGHS
    /// <summary>A CI launch check, `--smoke` or, in the walkthrough build, `--walkthrough`: no session, links, control
    /// pipe or saved state of yours (a walkthrough's second launch opens what its first one saved).</summary>
    internal static bool IsSmoke { get; } = Environment.GetCommandLineArgs().Contains("--smoke", StringComparer.Ordinal) || Walkthrough.Current is not null;
#else
    internal static bool IsSmoke { get; } = Environment.GetCommandLineArgs().Contains("--smoke", StringComparer.Ordinal);
#endif

    /// <summary>What a development build adds to the names of its pipe and files: "-dev", or "-dev-<tag>"
    /// with PROGRAMA_DEV_TAG (letters, digits and hyphens), so tagged dev builds run side by side as
    /// macOS reload.sh --tag builds do. The Store channel uses its own stable suffix.</summary>
#if PROGRAMA_MSIX
    internal const bool IsStore = true;
    private static readonly Lazy<string> StoreData = new(() => Windows.Storage.ApplicationData.Current.LocalFolder.Path);
    internal static string DataDirectory => StoreData.Value;
#else
    internal const bool IsStore = false;
#if PROGRAMA_WALKTHROUGHS
    // A walkthrough keeps its files (session, gates, selections, the launch log) beside its report.
    internal static string DataDirectory { get; } = Walkthrough.Current is { } walkthrough ? walkthrough.DataFolder
        : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programa");
#else
    internal static string DataDirectory { get; } =
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programa");
#endif
#endif

    public static string DevSuffix { get; } = IsSmoke ? "-smoke"
        : IsStore ? "-store" : DevSuffixFor(Value, Environment.GetEnvironmentVariable("PROGRAMA_DEV_TAG"));

    internal static string DevSuffixFor(string identity, string? tag) =>
        !identity.Contains("0.0.0-dev", StringComparison.Ordinal) ? string.Empty
        : tag is { Length: > 0 and <= 32 } && tag.All(c => char.IsAsciiLetterOrDigit(c) || c == '-') ? $"-dev-{tag.ToLowerInvariant()}"
        : "-dev";
}
