using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using System.Globalization;
using System.Xml;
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

    /// <summary>The result of reading a file off the UI thread: a decoded bitmap, an SVG to render on the UI thread, or a message key.</summary>
    private sealed record AssetRead(long Bytes, SoftwareBitmap? Bitmap = null, string? Message = null, byte[]? Svg = null, double SvgWidth = 0, double SvgHeight = 0);

    private static async Task<AssetRead> ReadAsync(string path)
    {
        // SHORTCUT: Windows only shows model metadata. Render models here when a native 3D renderer is available.
        if (FileRouter.Classify(path) == FileRoute.Model)
            return new AssetRead(new FileInfo(path).Length, Message: "AssetModelUnavailable");

        using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
        var bytes = file.Length;
        if (bytes > 50 * 1024 * 1024) return new AssetRead(bytes, Message: "AssetTooLarge");
        if (Path.GetExtension(path).Equals(".svg", StringComparison.OrdinalIgnoreCase))
        {
            var svg = new byte[bytes];
            await file.ReadExactlyAsync(svg);
            var (width, height) = SvgSize(svg);
            return new AssetRead(bytes, Svg: svg, SvgWidth: width, SvgHeight: height);
        }
        using var stream = file.AsRandomAccessStream();
        var decoder = await BitmapDecoder.CreateAsync(stream);
        // Bound the decoded BGRA buffer to 256 MiB even for highly compressed files.
        if ((ulong)decoder.PixelWidth * decoder.PixelHeight > 64 * 1024 * 1024)
            return new AssetRead(bytes, Message: "AssetTooManyPixels");
        var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied);
        return new AssetRead(bytes, bitmap);
    }

    /// <summary>
    /// The SVG's own size in CSS pixels: <c>width</c> and <c>height</c> when they are plain or
    /// <c>px</c> lengths, else the <c>viewBox</c> size, else the 300 × 150 browsers use, scaled
    /// down to fit 65536 on the long side.
    /// Throws <see cref="XmlException"/> when the root element is not <c>svg</c>.
    /// </summary>
    internal static (double Width, double Height) SvgSize(byte[] svg)
    {
        var settings = new XmlReaderSettings { DtdProcessing = DtdProcessing.Ignore, XmlResolver = null };
        using var reader = XmlReader.Create(new MemoryStream(svg, writable: false), settings);
        reader.MoveToContent();
        if (reader.LocalName != "svg") throw new XmlException("The root element is not svg.");
        double? Length(string name)
        {
            var value = reader.GetAttribute(name)?.Trim();
            if (value is null) return null;
            if (value.EndsWith("px", StringComparison.Ordinal)) value = value[..^2];
            return double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out var number) && number > 0 && double.IsFinite(number) ? number : null;
        }
        var width = Length("width");
        var height = Length("height");
        var box = reader.GetAttribute("viewBox")?.Split([' ', ',', '\t', '\n', '\r'], StringSplitOptions.RemoveEmptyEntries);
        double? boxWidth = null, boxHeight = null;
        if (box is { Length: 4 }
            && double.TryParse(box[2], NumberStyles.Float, CultureInfo.InvariantCulture, out var w) && w > 0 && double.IsFinite(w)
            && double.TryParse(box[3], NumberStyles.Float, CultureInfo.InvariantCulture, out var h) && h > 0 && double.IsFinite(h))
            (boxWidth, boxHeight) = (w, h);
        var size = width is { } bothWidth && height is { } bothHeight ? (bothWidth, bothHeight)
            : boxWidth is { } vw && boxHeight is { } vh
                ? width is { } onlyWidth ? (onlyWidth, onlyWidth * vh / vw)
                    : height is { } onlyHeight ? (onlyHeight * vw / vh, onlyHeight)
                    : (vw, vh)
                : (width ?? 300, height ?? 150);
        // Inferring one side from the viewBox can overflow or underflow on absurd values.
        if (!double.IsFinite(size.Item1) || !double.IsFinite(size.Item2) || size.Item1 <= 0 || size.Item2 <= 0)
            throw new XmlException("The SVG size is out of range.");
        // Keep the layout size bounded for SVGs that declare absurd sizes.
        var fit = Math.Min(1, MaxSvgSide / Math.Max(size.Item1, size.Item2));
        return (size.Item1 * fit, size.Item2 * fit);
    }

    private const double MaxSvgSide = 65536;

    private async void ReloadAsync()
    {
        if (_generation < 0) return;
        var generation = ++_generation;
        var path = FilePath;
        var format = Path.GetExtension(path).TrimStart('.').ToUpperInvariant();
        try
        {
            var read = await Task.Run(() => ReadAsync(path));
            using var bitmap = read.Bitmap;
            if (_generation != generation) return;
            var details = string.Format(Localizer.Get("AssetDetails"), format, read.Bytes);
            if (read.Svg is { } svg)
            {
                // Render at up to 4x the SVG's size (at least 2048 px on the long side, at most
                // 8192) so zooming in stays sharp, matching the macOS panel.
                var longSide = Math.Max(read.SvgWidth, read.SvgHeight);
                var scale = Math.Min(8192 / longSide, Math.Max(4, 2048 / longSide));
                var svgSource = new SvgImageSource
                {
                    RasterizePixelWidth = Math.Max(1, Math.Round(read.SvgWidth * scale)),
                    RasterizePixelHeight = Math.Max(1, Math.Round(read.SvgHeight * scale)),
                };
                using var svgStream = new MemoryStream(svg, writable: false).AsRandomAccessStream();
                var status = await svgSource.SetSourceAsync(svgStream);
                if (_generation != generation) return;
                if (status != SvgImageSourceLoadStatus.Success)
                {
                    ShowNotice("AssetDecodeError", details);
                    return;
                }
                ShowImage(svgSource, read.SvgWidth, read.SvgHeight, details);
                return;
            }
            if (bitmap is null)
            {
                ShowNotice(read.Message!, details);
                return;
            }

            var source = new SoftwareBitmapSource();
            await source.SetBitmapAsync(bitmap);
            if (_generation != generation)
            {
                source.Dispose();
                return;
            }
            ShowImage(source, bitmap.PixelWidth, bitmap.PixelHeight, details);
        }
        catch (Exception error)
        {
            if (_generation != generation) return;
            var key = error is FileNotFoundException or DirectoryNotFoundException or UnauthorizedAccessException ? "MarkdownFileUnavailableTitle"
                : format switch
                {
                    "HEIC" or "HEIF" => "AssetHeifError",
                    "AVIF" => "AssetAvifError",
                    "JXL" => "AssetJxlError",
                    _ => "AssetDecodeError",
                };
            ShowNotice(key, format);
        }
    }

    private void ShowImage(ImageSource source, double width, double height, string details)
    {
        _image.Width = width;
        _image.Height = height;
        ReplaceSource(source);
        _notice.Visibility = Visibility.Collapsed;
        _toggle.Visibility = _viewer.Visibility = Visibility.Visible;
        _info.Text = $"{Math.Round(width)} × {Math.Round(height)} px · {details}";
        ResetZoom();
    }

    /// <summary>SoftwareBitmapSource holds a native surface, so the replaced one is disposed now rather than at finalization.</summary>
    private void ReplaceSource(ImageSource? source)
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
