using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;
using Windows.System;

namespace Programa;

/// <summary>`programa.exe --walkthrough &lt;scene&gt; &lt;out-dir&gt; [normal|enlarged]`: opens the real main window on
/// synthetic fixtures (temp folders and git repositories the scene makes; no agent, network or Engine call),
/// drives it with the keyboard, checks accessible names, visible text and focus order, saves a PNG at each
/// named step and writes report.json under &lt;out-dir&gt;/&lt;scene&gt;[-enlarged]. Exits 0 when every check passed,
/// 1 on any miss, 2 on bad arguments. A normal launch never reaches any of this. A `&lt;scene&gt;-restarted` scene is the
/// second launch of that scene: it opens the session the first one saved when it quit, so it runs right after it.</summary>
internal static class Walkthrough
{
    internal const string LaunchArgument = "--walkthrough";
    internal static readonly string[] Scenes = ["review-findings", "review-findings-restarted", "run-inspector", "run-inspector-restarted",
        "first-run-approvals", "mission-progress", "waiting-for-you"];
    private const string RestartedSuffix = "-restarted";

    internal sealed record Request(string Scene, string OutDirectory, bool Enlarged)
    {
        /// <summary>Where this run writes: one folder per scene and variant.</summary>
        internal string Folder => Path.Combine(OutDirectory, Enlarged ? Scene + "-enlarged" : Scene);

        /// <summary>This launch is a scene's second one, on the state its first launch saved.</summary>
        internal bool WalkthroughRestarted => Scene.EndsWith(RestartedSuffix, StringComparison.Ordinal);

        /// <summary>Where the app keeps its files for this run (session, selections, settings, gates, log): beside the
        /// report, and for a second launch the first one's folder.</summary>
        internal string DataFolder => Path.Combine(WalkthroughRestarted ? (this with { Scene = Scene[..^RestartedSuffix.Length] }).Folder : Folder, "data");
    }

    /// <summary>The walkthrough asked for on the command line, or null for every other launch.</summary>
    internal static Request? Current { get; } = Parse(Environment.GetCommandLineArgs());

    internal static bool Requested { get; } = Environment.GetCommandLineArgs().Contains(LaunchArgument, StringComparer.Ordinal);

    internal static Request? Parse(string[] args)
    {
        var index = Array.IndexOf(args, LaunchArgument);
        if (index < 0 || index + 2 >= args.Length || !Scenes.Contains(args[index + 1]) || args[index + 2].Length == 0) return null;
        var variant = index + 3 < args.Length ? args[index + 3] : "normal";
        if (variant is not ("normal" or "enlarged")) return null;
        return new Request(args[index + 1], Path.GetFullPath(args[index + 2]), variant == "enlarged");
    }

    internal static string Usage => $"usage: programa.exe {LaunchArgument} <{string.Join("|", Scenes)}> <out-dir> [normal|enlarged]";
}

/// <summary>One walkthrough run: the report, keyboard input, the live XAML tree and PNG captures. Runs on the UI thread.</summary>
internal sealed partial class WalkthroughRun(Window window, Walkthrough.Request request)
{
    internal sealed record Check(string Name, bool Passed, string? Expected, string? Actual);
    internal sealed record Gap(string Requirement, string Detail);
    internal sealed class Step(string name)
    {
        public string Name { get; } = name;
        public List<string> Captures { get; } = [];
        public List<Check> Checks { get; } = [];
        public List<string> Input { get; } = [];
    }

    private readonly List<Step> _steps = [];
    private readonly List<Gap> _gaps = [];
    private readonly List<string> _notes = [];
    private readonly DateTimeOffset _started = DateTimeOffset.UtcNow;
    private Step _step = new("start");
    private string _keyboard = "unknown";
    private int _captureIndex;

    internal Window Window => window;
    internal Walkthrough.Request Request => request;
    internal XamlRoot Root => window.Content.XamlRoot;
    internal int Failures => _steps.Sum(step => step.Checks.Count(check => !check.Passed));

    // Read by the watchdog from another thread when the run stops moving.
    private static volatile string _at = "before the first step";
    private static volatile Microsoft.UI.Dispatching.DispatcherQueue? _dispatcher;

    /// <summary>For the watchdog: the step or wait the run stopped in, and whether the UI thread still answers. A UI
    /// thread that answers means an awaited call never finished; one that does not is stuck itself.</summary>
    internal static string DescribeStall()
    {
        // Not disposed: a UI thread that answers late still sets it.
        var answered = new ManualResetEventSlim();
        var answers = _dispatcher is { } dispatcher && dispatcher.TryEnqueue(() => answered.Set()) && answered.Wait(TimeSpan.FromSeconds(5));
        return $"walkthrough stopped moving in: {_at}; the UI thread {(answers ? "still answers" : "does not answer")}";
    }

    /// <summary>For the watchdog: saves every thread's stack and CPU time beside the log, so a stuck UI thread shows what it
    /// waits in. Only stacks: the walkthrough artifact is public, and the whole memory would hold the runner's environment.</summary>
    internal static void DumpStacks(Walkthrough.Request request)
    {
        const int WithUnloadedModules = 0x20, WithThreadInfo = 0x1000;
        try
        {
            using var file = File.Create(Path.Combine(request.DataFolder, "stall.dmp"));
            using var self = System.Diagnostics.Process.GetCurrentProcess();
            var written = MiniDumpWriteDump(self.Handle, (uint)self.Id, file.SafeFileHandle, WithUnloadedModules | WithThreadInfo, 0, 0, 0);
            LaunchLog.Write(written ? "walkthrough stacks: stall.dmp" : $"walkthrough stacks: not saved (error {Marshal.GetLastPInvokeError():X})");
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { LaunchLog.Write($"walkthrough stacks: not saved ({error.Message})"); }
    }

    [LibraryImport("dbghelp.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool MiniDumpWriteDump(nint process, uint processId, Microsoft.Win32.SafeHandles.SafeFileHandle file, int type, nint exception, nint userStream, nint callback);

    /// <summary>Waits for a system call that has no time limit of its own; past ten seconds, throws naming it.</summary>
    private async Task Within(string what, Task work)
    {
        _at = $"step \"{_step.Name}\", waiting for {what}";
        if (await Task.WhenAny(work, Task.Delay(TimeSpan.FromSeconds(10))) != work) throw new TimeoutException($"{what} did not finish within 10 s");
        await work;
        _at = $"step \"{_step.Name}\", after {what}";
    }

    private async Task<T> Within<T>(string what, Task<T> work)
    {
        await Within(what, (Task)work);
        return await work;
    }

    internal void Begin(string name)
    {
        _dispatcher = window.DispatcherQueue;
        _at = $"step \"{name}\"";
        _step = new Step(name);
        _steps.Add(_step);
    }

    internal bool Assert(string name, bool passed, string? expected = null, string? actual = null)
    {
        _step.Checks.Add(new Check(name, passed, expected, actual));
        _at = $"step \"{_step.Name}\", after the check \"{name}\"";
        LaunchLog.Write($"walkthrough {request.Scene} [{_step.Name}] {(passed ? "pass" : "MISS")}: {name}{(passed ? "" : $" (expected {expected}, got {actual})")}");
        return passed;
    }

    internal bool Equal(string name, string? expected, string? actual) => Assert(name, expected == actual, expected, actual);

    internal bool Contains(string name, string expected, string? actual) =>
        Assert(name, actual?.Contains(expected, StringComparison.Ordinal) == true, "contains: " + expected, actual);

    internal void PlatformGap(string requirement, string detail) => _gaps.Add(new Gap(requirement, detail));

    internal void Note(string text) => _notes.Add(text);

    // ---- Waiting ----

    internal static Task Pause(int milliseconds = 250) => Task.Delay(milliseconds);

    /// <summary>Polls on the UI thread until the probe holds or the time runs out.</summary>
    internal static async Task<bool> Until(Func<bool> probe, int milliseconds = 8000)
    {
        var deadline = DateTimeOffset.UtcNow.AddMilliseconds(milliseconds);
        while (true)
        {
            try { if (probe()) return true; }
            catch (Exception error) when (error is InvalidOperationException or NullReferenceException or COMException) { }
            if (DateTimeOffset.UtcNow > deadline) return false;
            await Task.Delay(100);
        }
    }

    // ---- Window ----

    internal nint Handle => WinRT.Interop.WindowNative.GetWindowHandle(window);

    /// <summary>Resizes the window to at most the display's work area; returns the size it got.</summary>
    internal async Task<string> Resize(int width, int height)
    {
        var area = Microsoft.UI.Windowing.DisplayArea.GetFromWindowId(window.AppWindow.Id, Microsoft.UI.Windowing.DisplayAreaFallback.Primary).WorkArea;
        window.AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(area.X, area.Y, Math.Min(width, area.Width), Math.Min(height, area.Height)));
        await Pause(600);
        var size = window.AppWindow.Size;
        return $"{size.Width}x{size.Height} (asked {width}x{height}, work area {area.Width}x{area.Height})";
    }

    // ---- Keyboard: SendInput into the foreground window, as a person's keys arrive ----

    private const uint InputKeyboard = 1, KeyUp = 0x2, ExtendedKey = 0x1, Unicode = 0x4;

    [StructLayout(LayoutKind.Sequential)]
    private struct MouseInput { public int X; public int Y; public uint Data; public uint Flags; public uint Time; public nint Extra; }
    [StructLayout(LayoutKind.Sequential)]
    private struct KeyboardInput { public ushort Key; public ushort Scan; public uint Flags; public uint Time; public nint Extra; }
    [StructLayout(LayoutKind.Explicit)]
    private struct InputUnion { [FieldOffset(0)] public MouseInput Mouse; [FieldOffset(0)] public KeyboardInput Keyboard; }
    [StructLayout(LayoutKind.Sequential)]
    private struct InputRecord { public uint Type; public InputUnion Data; }

    [LibraryImport("user32.dll", SetLastError = true)]
    private static unsafe partial uint SendInput(uint count, InputRecord* inputs, int size);
    [LibraryImport("user32.dll")]
    private static partial nint GetForegroundWindow();
    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetForegroundWindow(nint window);

    private static InputRecord KeyEvent(ushort key, ushort scan, uint flags) =>
        new() { Type = InputKeyboard, Data = new InputUnion { Keyboard = new KeyboardInput { Key = key, Scan = scan, Flags = flags } } };

    private static bool IsExtended(VirtualKey key) => key is VirtualKey.Left or VirtualKey.Right or VirtualKey.Up or VirtualKey.Down
        or VirtualKey.Home or VirtualKey.End or VirtualKey.PageUp or VirtualKey.PageDown or VirtualKey.Insert or VirtualKey.Delete;

    private static unsafe bool Send(List<InputRecord> events)
    {
        var array = events.ToArray();
        fixed (InputRecord* pointer = array)
            return SendInput((uint)array.Length, pointer, sizeof(InputRecord)) == array.Length;
    }

    /// <summary>Brings the window to the front so SendInput reaches it. False when Windows keeps another window there.</summary>
    internal async Task<bool> EnsureForeground()
    {
        if (GetForegroundWindow() == Handle) return true;
        window.Activate();
        SetForegroundWindow(Handle);
        await Pause(300);
        if (GetForegroundWindow() == Handle) return true;
        // Windows lets the process that sent the last input take the foreground: a lone Alt press and release.
        Send([KeyEvent((ushort)VirtualKey.Menu, 0, 0), KeyEvent((ushort)VirtualKey.Menu, 0, KeyUp)]);
        SetForegroundWindow(Handle);
        await Pause(300);
        return GetForegroundWindow() == Handle;
    }

    /// <summary>Records how keys reach the app for this run: "SendInput" when the window is in front.</summary>
    internal async Task<bool> PrepareKeyboard()
    {
        var front = await EnsureForeground();
        _keyboard = front ? "SendInput" : "unavailable: window not in the foreground";
        return front;
    }

    /// <summary>Presses a key with modifiers, as the keyboard would, and lets the app handle it.</summary>
    internal async Task Press(VirtualKey key, params VirtualKey[] modifiers)
    {
        var label = string.Join("+", modifiers.Select(modifier => modifier.ToString()).Append(key.ToString()));
        _step.Input.Add(label);
        if (!await EnsureForeground())
        {
            Assert($"key {label} reaches the window", false, "window in the foreground", "another window holds the foreground");
            return;
        }
        var events = new List<InputRecord>();
        foreach (var modifier in modifiers) events.Add(KeyEvent((ushort)modifier, 0, 0));
        events.Add(KeyEvent((ushort)key, 0, IsExtended(key) ? ExtendedKey : 0));
        events.Add(KeyEvent((ushort)key, 0, KeyUp | (IsExtended(key) ? ExtendedKey : 0)));
        foreach (var modifier in modifiers.Reverse()) events.Add(KeyEvent((ushort)modifier, 0, KeyUp));
        if (!Send(events)) Assert($"key {label} sent", false, "SendInput accepted every event", $"error {Marshal.GetLastPInvokeError()}");
        await Pause(350);
    }

    /// <summary>Types lowercase letters and spaces with their own keys, one press at a time, as a keyboard sends them
    /// (<see cref="Type"/> sends characters that belong to no key).</summary>
    internal async Task TypeKeys(string text)
    {
        _step.Input.Add($"keys \"{text}\"");
        foreach (var character in text)
        {
            if (!await EnsureForeground())
            {
                Assert("typing reaches the window", false, "window in the foreground", "another window holds the foreground");
                return;
            }
            var key = (ushort)(character == ' ' ? VirtualKey.Space : VirtualKey.A + (character - 'a'));
            if (!Send([KeyEvent(key, 0, 0), KeyEvent(key, 0, KeyUp)])) Assert($"key {character} sent", false, "SendInput accepted every event", $"error {Marshal.GetLastPInvokeError()}");
            await Pause(40);
        }
        await Pause(400);
    }

    /// <summary>Types text as Unicode key presses.</summary>
    internal async Task Type(string text)
    {
        _step.Input.Add($"type \"{text}\"");
        if (!await EnsureForeground())
        {
            Assert("typing reaches the window", false, "window in the foreground", "another window holds the foreground");
            return;
        }
        var events = new List<InputRecord>();
        foreach (var character in text)
        {
            events.Add(KeyEvent(0, character, Unicode));
            events.Add(KeyEvent(0, character, Unicode | KeyUp));
        }
        Send(events);
        await Pause(400);
    }

    /// <summary>Programmatic invoke, for a control the keyboard cannot reach; recorded as such in the report.</summary>
    internal void Invoke(FrameworkElement element, string why)
    {
        _step.Input.Add($"invoke \"{Name(element)}\" ({why})");
        if (Peer(element)?.GetPattern(PatternInterface.Invoke) is IInvokeProvider invoke) invoke.Invoke();
        else Assert($"invoke {Name(element)}", false, "an invokable control", element.GetType().Name);
    }

    internal void Did(string action) => _step.Input.Add(action);

    // ---- The live XAML tree ----

    internal DependencyObject? Focused => FocusManager.GetFocusedElement(Root) as DependencyObject;

    /// <summary>Starts keyboard focus on an element, as a person who tabbed there would have it; recorded.</summary>
    internal async Task StartFocus(Control control, string why)
    {
        _step.Input.Add($"focus \"{Name(control)}\" ({why})");
        control.Focus(FocusState.Keyboard);
        await Pause(200);
    }

    private static AutomationPeer? Peer(UIElement element) =>
        FrameworkElementAutomationPeer.FromElement(element) ?? FrameworkElementAutomationPeer.CreatePeerForElement(element);

    /// <summary>The name a screen reader reads for the element.</summary>
    internal static string Name(DependencyObject? element) => element switch
    {
        null => "(nothing)",
        UIElement ui => Peer(ui)?.GetName() is { Length: > 0 } name ? name : $"({element.GetType().Name} without a name)",
        _ => $"({element.GetType().Name})",
    };

    /// <summary>The help text a screen reader reads after the name.</summary>
    internal static string HelpText(UIElement element) => Peer(element)?.GetHelpText() ?? "";

    internal static string ItemStatus(DependencyObject element) => AutomationProperties.GetItemStatus(element);

    private static bool Shown(DependencyObject node) =>
        node is not UIElement element || (element.Visibility == Visibility.Visible && element.Opacity > 0);

    /// <summary>Every shown element under the root, open popups (flyouts, menus) after the window's tree.</summary>
    internal IEnumerable<DependencyObject> All(DependencyObject? root = null)
    {
        var start = root ?? window.Content;
        foreach (var node in Walk(start)) yield return node;
        if (root is null)
            foreach (var popup in VisualTreeHelper.GetOpenPopupsForXamlRoot(Root))
                if (popup.Child is { } child)
                    foreach (var node in Walk(child)) yield return node;
    }

    private static IEnumerable<DependencyObject> Walk(DependencyObject root)
    {
        var stack = new Stack<DependencyObject>();
        stack.Push(root);
        while (stack.Count > 0)
        {
            var node = stack.Pop();
            if (!Shown(node)) continue;
            yield return node;
            var count = VisualTreeHelper.GetChildrenCount(node);
            for (var index = count - 1; index >= 0; index--) stack.Push(VisualTreeHelper.GetChild(node, index));
        }
    }

    internal static bool Inside(DependencyObject? node, DependencyObject container)
    {
        for (var current = node; current is not null; current = VisualTreeHelper.GetParent(current))
            if (ReferenceEquals(current, container)) return true;
        return false;
    }

    /// <summary>The content of each open popup: flyouts, menus.</summary>
    internal List<UIElement> Popups() => VisualTreeHelper.GetOpenPopupsForXamlRoot(Root).Select(popup => popup.Child).OfType<UIElement>().ToList();

    /// <summary>The outermost element with a size that holds the element inside an open popup, for captures; null
    /// when the element is in the window. A flyout's popup root can measure 0x0 around its presenter.</summary>
    internal UIElement? PopupOf(DependencyObject element)
    {
        if (Popups().FirstOrDefault(child => Inside(element, child)) is not { } root) return null;
        UIElement? sized = null;
        for (var current = element; current is not null; current = ReferenceEquals(current, root) ? null : VisualTreeHelper.GetParent(current))
            if (current is UIElement { ActualSize: { X: > 0, Y: > 0 } } candidate) sized = candidate;
        return sized;
    }

    /// <summary>Elements of a type inside open popups only.</summary>
    internal IEnumerable<T> InPopups<T>() where T : DependencyObject => Popups().SelectMany(child => Find<T>(child));

    internal IEnumerable<T> Find<T>(DependencyObject? root = null) where T : DependencyObject => All(root).OfType<T>();

    internal T? Named<T>(string name, DependencyObject? root = null) where T : UIElement =>
        Find<T>(root).FirstOrDefault(element => Name(element) == name);

    internal T? NameStartingWith<T>(string prefix, DependencyObject? root = null) where T : UIElement =>
        Find<T>(root).FirstOrDefault(element => Name(element).StartsWith(prefix, StringComparison.Ordinal));

    /// <summary>The text on screen under the root: every shown TextBlock and TextBox, in tree order.</summary>
    internal List<string> Texts(DependencyObject? root = null) =>
        All(root).Select(node => node switch { TextBlock block => block.Text, TextBox box => box.Text, _ => null })
            .Where(text => !string.IsNullOrEmpty(text)).Select(text => text!).ToList();

    internal string Text(DependencyObject? root = null) => string.Join("\n", Texts(root));

    /// <summary>Text blocks under the root that the layout cut short.</summary>
    internal List<string> Trimmed(DependencyObject root) =>
        Find<TextBlock>(root).Where(block => block.IsTextTrimmed).Select(block => block.Text).ToList();

    /// <summary>Tabs <paramref name="count"/> times and returns the name of each element focus lands on.</summary>
    internal async Task<List<string>> TabOrder(int count, bool backwards = false)
    {
        var names = new List<string>();
        for (var index = 0; index < count; index++)
        {
            if (backwards) await Press(VirtualKey.Tab, VirtualKey.Shift);
            else await Press(VirtualKey.Tab);
            names.Add(Name(Focused));
        }
        return names;
    }

    /// <summary>Tabs until focus is on an element that matches, at most <paramref name="limit"/> presses.</summary>
    internal async Task<bool> TabTo(Func<DependencyObject?, bool> match, int limit = 30, bool backwards = false)
    {
        for (var index = 0; index < limit; index++)
        {
            if (match(Focused)) return true;
            if (backwards) await Press(VirtualKey.Tab, VirtualKey.Shift);
            else await Press(VirtualKey.Tab);
        }
        return match(Focused);
    }

    internal Task<bool> TabToName(string name, int limit = 30, bool backwards = false) =>
        TabTo(element => Name(element) == name, limit, backwards);

    // ---- Captures ----

    /// <summary>Saves the window (or one element, such as an open flyout's content) as a PNG for this step.</summary>
    internal async Task Capture(string label, UIElement? element = null)
    {
        await Pause(400);
        var target = element ?? window.Content;
        var file = $"{++_captureIndex:00}-{Slug(_step.Name)}-{Slug(label)}.png";
        try
        {
            var bitmap = new RenderTargetBitmap();
            await Within($"RenderTargetBitmap.RenderAsync for {file}", bitmap.RenderAsync(target).AsTask());
            var (pixels, width, height, alpha) = ((await Within($"RenderTargetBitmap.GetPixelsAsync for {file}", bitmap.GetPixelsAsync().AsTask())).ToArray(), bitmap.PixelWidth, bitmap.PixelHeight, BitmapAlphaMode.Premultiplied);
            if (width == 0 && element is not null)
            {
                // A flyout draws in its own window, which RenderTargetBitmap cannot reach: copy the screen instead,
                // but only while nothing from another program covers the window.
                if (ScreenCopy(out var problem) is not { } copy)
                {
                    Assert($"capture {label}", false, "a screen copy of only this app", problem);
                    return;
                }
                (pixels, width, height, alpha) = (copy.Pixels, copy.Width, copy.Height, BitmapAlphaMode.Ignore);
                Note($"capture {file}: RenderTargetBitmap drew nothing for the popup, so this is a screen copy of the window's frame (GDI BitBlt) with no other program's window over it");
            }
            var colors = MemoryMarshal.Cast<byte, uint>(pixels.AsSpan());
            if (width == 0 || colors.IsEmpty || colors.IndexOfAnyExcept(colors[0]) < 0)
            {
                Assert($"capture {label} is not blank", false, "pixels that differ", $"{width}x{height} of one color");
                return;
            }
            using var stream = new InMemoryRandomAccessStream();
            var encoder = await Within($"BitmapEncoder.CreateAsync for {file}", BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream).AsTask());
            var dpi = 96 * Root.RasterizationScale;
            encoder.SetPixelData(BitmapPixelFormat.Bgra8, alpha, (uint)width, (uint)height, dpi, dpi, pixels);
            await Within($"BitmapEncoder.FlushAsync for {file}", encoder.FlushAsync().AsTask());
            stream.Seek(0);
            using (var input = stream.AsStreamForRead())
            using (var output = File.Create(Path.Combine(request.Folder, file)))
                await input.CopyToAsync(output);
            _step.Captures.Add(file);
        }
        catch (Exception error) when (error is COMException or ArgumentException or IOException or UnauthorizedAccessException or TimeoutException)
        {
            Assert($"capture {label}", false, "a PNG", error.Message);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapHeader
    {
        public uint Size; public int Width, Height; public ushort Planes, BitCount;
        public uint Compression, ImageSize; public int XPerMeter, YPerMeter; public uint ColorsUsed, ColorsImportant;
    }

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool GetWindowRect(nint window, out Rect rect);
    [LibraryImport("user32.dll")]
    private static partial nint GetWindow(nint window, uint relation);
    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool IsWindowVisible(nint window);
    [LibraryImport("user32.dll")]
    private static partial uint GetWindowThreadProcessId(nint window, out uint processId);
    [LibraryImport("dwmapi.dll")]
    private static unsafe partial int DwmGetWindowAttribute(nint window, uint attribute, void* value, uint size);

    /// <summary>The part of the screen the window covers, without its invisible resize borders.</summary>
    private static unsafe bool FrameBounds(nint window, out Rect rect)
    {
        const uint ExtendedFrameBounds = 9;
        Rect bounds;
        var found = DwmGetWindowAttribute(window, ExtendedFrameBounds, &bounds, (uint)sizeof(Rect)) == 0 || GetWindowRect(window, out bounds);
        rect = bounds;
        return found;
    }

    /// <summary>A visible window of another program that lies over the rectangle, by title-free description, or null.</summary>
    private static unsafe string? Covering(nint window, Rect area)
    {
        const uint Previous = 3, Cloaked = 14;
        for (var above = GetWindow(window, Previous); above != 0; above = GetWindow(above, Previous))
        {
            if (!IsWindowVisible(above)) continue;
            int cloaked = 0;
            if (DwmGetWindowAttribute(above, Cloaked, &cloaked, sizeof(int)) == 0 && cloaked != 0) continue;
            GetWindowThreadProcessId(above, out var owner);
            if (owner == (uint)Environment.ProcessId) continue;
            if (!FrameBounds(above, out var rect)) return $"a window of process {owner} has no known bounds";
            if (rect.Left < area.Right && area.Left < rect.Right && rect.Top < area.Bottom && area.Top < rect.Bottom)
                return $"a window of process {owner} covers ({rect.Left},{rect.Top})-({rect.Right},{rect.Bottom})";
        }
        return null;
    }
    [LibraryImport("user32.dll")]
    private static partial nint GetDC(nint window);
    [LibraryImport("user32.dll")]
    private static partial int ReleaseDC(nint window, nint dc);
    [LibraryImport("gdi32.dll")]
    private static partial nint CreateCompatibleDC(nint dc);
    [LibraryImport("gdi32.dll")]
    private static partial nint CreateCompatibleBitmap(nint dc, int width, int height);
    [LibraryImport("gdi32.dll")]
    private static partial nint SelectObject(nint dc, nint item);
    [LibraryImport("gdi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool BitBlt(nint target, int x, int y, int width, int height, nint source, int sourceX, int sourceY, uint operation);
    [LibraryImport("gdi32.dll")]
    private static unsafe partial int GetDIBits(nint dc, nint bitmap, uint start, uint lines, byte* bits, BitmapHeader* header, uint usage);
    [LibraryImport("gdi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool DeleteObject(nint item);
    [LibraryImport("gdi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool DeleteDC(nint dc);

    /// <summary>The window's frame on screen as top-down BGRA rows, this app's popups over it included. Null, with the
    /// reason, when the frame is unknown or another program's window lies over it, so no other pixels are copied.</summary>
    private unsafe (byte[] Pixels, int Width, int Height)? ScreenCopy(out string problem)
    {
        const uint SourceCopy = 0x00CC0020, CaptureLayered = 0x40000000;
        problem = "the window's frame is unknown";
        if (!FrameBounds(Handle, out var rect)) return null;
        int width = rect.Right - rect.Left, height = rect.Bottom - rect.Top;
        if (width <= 0 || height <= 0) return null;
        if (Covering(Handle, rect) is { } cover) { problem = cover; return null; }
        problem = "the screen could not be copied";
        nint screen = GetDC(0), memory = CreateCompatibleDC(screen), bitmap = CreateCompatibleBitmap(screen, width, height);
        try
        {
            var previous = SelectObject(memory, bitmap);
            var copied = BitBlt(memory, 0, 0, width, height, screen, rect.Left, rect.Top, SourceCopy | CaptureLayered);
            SelectObject(memory, previous);
            if (!copied) return null;
            // A window that appeared during the copy could be in it: check again and drop the copy if so.
            if (Covering(Handle, rect) is { } late) { problem = late; return null; }
            var pixels = new byte[width * height * 4];
            var header = new BitmapHeader { Size = (uint)sizeof(BitmapHeader), Width = width, Height = -height, Planes = 1, BitCount = 32 };
            fixed (byte* bits = pixels)
                if (GetDIBits(memory, bitmap, 0, (uint)height, bits, &header, 0) != height) return null;
            return (pixels, width, height);
        }
        finally
        {
            DeleteObject(bitmap);
            DeleteDC(memory);
            ReleaseDC(0, screen);
        }
    }

    private static string Slug(string text) => new(text.ToLowerInvariant().Select(c => char.IsAsciiLetterOrDigit(c) ? c : '-').ToArray());

    // ---- Report ----

    internal void WriteReport(Exception? crash)
    {
        var scale = new Windows.UI.ViewManagement.UISettings().TextScaleFactor;
        var report = new
        {
            scene = request.Scene,
            variant = request.Enlarged ? "enlarged" : "normal",
            build = BuildIdentity.Value,
            started_at = _started,
            finished_at = DateTimeOffset.UtcNow,
            keyboard = _keyboard,
            text_scale_factor = scale,
            rasterization_scale = window.Content?.XamlRoot?.RasterizationScale,
            passed = crash is null && Failures == 0,
            failures = Failures + (crash is null ? 0 : 1),
            crash = crash?.ToString(),
            steps = _steps.Select(step => new
            {
                name = step.Name, input = step.Input, captures = step.Captures,
                checks = step.Checks.Select(check => new { name = check.Name, passed = check.Passed, expected = check.Expected, actual = check.Actual }),
            }),
            platform_gaps = _gaps.Select(gap => new { requirement = gap.Requirement, detail = gap.Detail }),
            notes = _notes,
        };
        File.WriteAllText(Path.Combine(request.Folder, "report.json"), JsonSerializer.Serialize(report, new JsonSerializerOptions { WriteIndented = true }));
    }
}
