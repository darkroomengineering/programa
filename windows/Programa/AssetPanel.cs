using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics.Imaging;

namespace Programa;

public sealed partial class AssetPanel : Grid, IPanel
{
    internal string FilePath { get; }
    public string Title => Path.GetFileName(FilePath);
    public string? Tooltip => FilePath;
    public string Glyph => "\uEB9F";

    private readonly Image _image = new();
    private readonly ScrollViewer _viewer = new()
    {
        ZoomMode = ZoomMode.Enabled,
        MinZoomFactor = 0.001f,
        MaxZoomFactor = 32,
        HorizontalScrollMode = ScrollMode.Enabled,
        VerticalScrollMode = ScrollMode.Enabled,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
    };
    private readonly TextBlock _info = new() { TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _message = new() { TextWrapping = TextWrapping.Wrap };
    private readonly Button _toggle = new() { Content = Localizer.Get("AssetActualSize"), Visibility = Visibility.Collapsed };
    private readonly StackPanel _notice = new() { Margin = new Thickness(16), Spacing = 12, VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center };
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer _debounce;
    private readonly FileSystemWatcher? _watcher;
    private int _generation;
    private bool _actualSize;

    internal AssetPanel(string path, Func<Uri, Task> openExternal)
    {
        FilePath = path;
        AutomationProperties.SetName(_image, Title);
        RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _viewer.Content = _image;
        _viewer.SizeChanged += (_, _) => ResetZoom();
        _viewer.Loaded += (_, _) => ResetZoom();
        Children.Add(_viewer);

        var open = new Button { Content = Localizer.Get("AssetOpenExternal") };
        open.Click += async (_, _) =>
        {
            try { await openExternal(new Uri(FilePath)); }
            catch (Exception error) { LaunchLog.Write($"asset open external: {error.Message}"); }
        };
        _notice.Children.Add(_message);
        _notice.Children.Add(open);
        Children.Add(_notice);
        _notice.Visibility = Visibility.Collapsed;

        var footer = new Grid { Margin = new Thickness(8), ColumnSpacing = 8 };
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        footer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        _toggle.Click += (_, _) =>
        {
            _actualSize = !_actualSize;
            _toggle.Content = Localizer.Get(_actualSize ? "AssetFit" : "AssetActualSize");
            ResetZoom();
        };
        footer.Children.Add(_toggle);
        SetColumn(_info, 1);
        footer.Children.Add(_info);
        SetRow(footer, 1);
        Children.Add(footer);

        var queue = DispatcherQueue;
        _debounce = queue.CreateTimer();
        _debounce.Interval = TimeSpan.FromMilliseconds(150);
        _debounce.IsRepeating = false;
        _debounce.Tick += (_, _) => ReloadAsync();
        void Changed(object sender, FileSystemEventArgs args) => queue.TryEnqueue(() =>
        {
            if (_generation < 0) return;
            _debounce.Stop();
            _debounce.Start();
        });

        try
        {
            _watcher = new FileSystemWatcher(Path.GetDirectoryName(path)!, Title)
            {
                NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.Size | NotifyFilters.FileName,
            };
            _watcher.Changed += Changed;
            _watcher.Created += Changed;
            _watcher.Deleted += Changed;
            _watcher.Renamed += Changed;
            _watcher.EnableRaisingEvents = true;
        }
        catch (Exception error) when (error is IOException or ArgumentException or UnauthorizedAccessException or System.ComponentModel.Win32Exception)
        {
            LaunchLog.Write($"asset watcher: {error.Message}");
        }
        ReloadAsync();
    }

    private void ResetZoom()
    {
        if (_image.Source is null || _viewer.ActualWidth <= 0 || _viewer.ActualHeight <= 0) return;
        var scale = _actualSize ? 1 / (XamlRoot?.RasterizationScale ?? 1)
            : Math.Min(_viewer.ActualWidth / _image.Width, _viewer.ActualHeight / _image.Height);
        _viewer.ChangeView(0, 0, Math.Clamp((float)scale, _viewer.MinZoomFactor, _viewer.MaxZoomFactor), true);
    }

    private static async Task<(long Bytes, SoftwareBitmap? Bitmap, string? Message)> ReadAsync(string path)
    {
        // SHORTCUT: Windows only shows model metadata. Render models here when a native 3D renderer is available.
        if (FileRouter.Classify(path) == FileRoute.Model)
            return (new FileInfo(path).Length, null, "AssetModelUnavailable");

        using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
        var bytes = file.Length;
        if (bytes > 50 * 1024 * 1024) return (bytes, null, "AssetTooLarge");
        using var stream = file.AsRandomAccessStream();
        var decoder = await BitmapDecoder.CreateAsync(stream);
        // Bound the decoded BGRA buffer to 256 MiB even for highly compressed files.
        if ((ulong)decoder.PixelWidth * decoder.PixelHeight > 64 * 1024 * 1024)
            return (bytes, null, "AssetTooManyPixels");
        var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied);
        return (bytes, bitmap, null);
    }

    private async void ReloadAsync()
    {
        if (_generation < 0) return;
        var generation = ++_generation;
        var path = FilePath;
        var format = Path.GetExtension(path).TrimStart('.').ToUpperInvariant();
        try
        {
            var (bytes, result, message) = await Task.Run(() => ReadAsync(path));
            using var bitmap = result;
            if (_generation != generation) return;
            var details = string.Format(Localizer.Get("AssetDetails"), format, bytes);
            if (bitmap is null)
            {
                ShowNotice(message!, details);
                return;
            }

            var source = new SoftwareBitmapSource();
            await source.SetBitmapAsync(bitmap);
            if (_generation != generation)
            {
                source.Dispose();
                return;
            }
            _image.Width = bitmap.PixelWidth;
            _image.Height = bitmap.PixelHeight;
            ReplaceSource(source);
            _notice.Visibility = Visibility.Collapsed;
            _toggle.Visibility = _viewer.Visibility = Visibility.Visible;
            _info.Text = $"{bitmap.PixelWidth} × {bitmap.PixelHeight} px · {details}";
            ResetZoom();
        }
        catch (Exception error)
        {
            if (_generation != generation) return;
            var key = error is FileNotFoundException or DirectoryNotFoundException or UnauthorizedAccessException ? "MarkdownFileUnavailableTitle"
                : format is "HEIC" or "HEIF" ? "AssetHeifError" : "AssetDecodeError";
            ShowNotice(key, format);
        }
    }

    /// <summary>SoftwareBitmapSource holds a native surface, so the replaced one is disposed now rather than at finalization.</summary>
    private void ReplaceSource(SoftwareBitmapSource? source)
    {
        var previous = _image.Source as IDisposable;
        _image.Source = source;
        previous?.Dispose();
    }

    private void ShowNotice(string key, string details)
    {
        ReplaceSource(null);
        _viewer.Visibility = _toggle.Visibility = Visibility.Collapsed;
        _info.Text = details;
        _message.Text = $"{Title}\n{Localizer.Get(key)}";
        _notice.Visibility = Visibility.Visible;
    }

    public void Dispose()
    {
        _generation = -1;
        _debounce.Stop();
        _watcher?.Dispose();
        ReplaceSource(null);
    }
}
