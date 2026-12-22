using System.Text;
using Microsoft.UI.Xaml;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics.Imaging;
using Windows.Storage;

namespace Programa;

/// <summary>Files, links and text dropped on a terminal, and files or an image on the clipboard, as
/// on macOS: a file becomes its quoted path, typed at the cursor; an image is saved to a PNG in the
/// temporary folder and its path typed. A dragged tab is left to the pane, which splits or joins.</summary>
public sealed partial class TerminalView
{
    private void InitializeDrop()
    {
        AllowDrop = true;
        DragOver += (_, args) =>
        {
            if (!Droppable(args.DataView)) return;
            args.AcceptedOperation = DataPackageOperation.Copy;
            if (args.DataView.Contains(StandardDataFormats.StorageItems)) args.DragUIOverride.Caption = Localizer.Get("TerminalDropCaption");
            args.Handled = true;
        };
        Drop += async (_, args) =>
        {
            if (!Droppable(args.DataView)) return;
            args.Handled = true;
            var deferral = args.GetDeferral();
            try { await InsertDroppedAsync(args.DataView); }
            catch (Exception error) { System.Diagnostics.Debug.WriteLine($"Terminal drop failed: {error}"); }
            finally { deferral.Complete(); }
        };
    }

    private static bool Droppable(DataPackageView data) =>
        !data.Properties.ContainsKey(MainWindow.TabDragDataKey)
        && (data.Contains(StandardDataFormats.StorageItems) || data.Contains(StandardDataFormats.WebLink)
            || data.Contains(StandardDataFormats.Text) || data.Contains(StandardDataFormats.Bitmap));

    /// <summary>A drop, in macOS's order: files (or an image saved as one), then a link, then text.</summary>
    private async Task InsertDroppedAsync(DataPackageView data)
    {
        if (await FilesTextAsync(data) is { } files) { TypeTransfer(files); return; }
        if (data.Contains(StandardDataFormats.Bitmap) && await SaveImageAsync(data) is { } image) { TypeTransfer(TerminalTransfer.Quote(image)); return; }
        if (data.Contains(StandardDataFormats.WebLink) && (await data.GetWebLinkAsync())?.AbsoluteUri is { Length: > 0 } link) { TypeTransfer(TerminalTransfer.Quote(link)); return; }
        if (data.Contains(StandardDataFormats.Text) && await data.GetTextAsync() is { Length: > 0 } text) await PasteTextAsync(text);
    }

    /// <summary>Copied files' paths, or null when the clipboard or drop holds none.</summary>
    private static async Task<string?> FilesTextAsync(DataPackageView data)
    {
        if (!data.Contains(StandardDataFormats.StorageItems)) return null;
        var items = await data.GetStorageItemsAsync();
        return TerminalTransfer.PathsText(items.Select(item => item.Path));
    }

    /// <summary>Saves the image as a PNG in the temporary folder; null when it cannot be read or is
    /// over 10 MB once saved (it is then deleted).</summary>
    private static async Task<string?> SaveImageAsync(DataPackageView data)
    {
        string? path = null;
        try
        {
            var reference = await data.GetBitmapAsync();
            using var source = await reference.OpenReadAsync();
            var decoder = await BitmapDecoder.CreateAsync(source);
            using var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Straight);
            path = TerminalTransfer.ImagePath(DateTimeOffset.Now, Guid.NewGuid());
            await File.WriteAllBytesAsync(path, []);
            var file = await StorageFile.GetFileFromPathAsync(path);
            using (var output = await file.OpenAsync(FileAccessMode.ReadWrite))
            {
                var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, output);
                encoder.SetSoftwareBitmap(bitmap);
                await encoder.FlushAsync();
            }
            if (new FileInfo(path).Length <= TerminalTransfer.MaxImageBytes) return path;
        }
        catch (Exception error)
        {
            System.Diagnostics.Debug.WriteLine($"Saving the pasted image failed: {error}");
        }
        if (path is not null) try { File.Delete(path); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        return null;
    }

    /// <summary>Types a dropped or pasted path at the cursor, without Return. It is the person's own
    /// input, so it counts as a draft, as on macOS.</summary>
    private void TypeTransfer(string text)
    {
        EnsureStarted();
        if (_session is not { } session) return;
        AgentResumeLaunchGate.Current?.Release(SurfaceId);
        _lastKeystroke = DateTimeOffset.Now;
        _draft = true;
        NativeTerminal.Write(session, Encoding.UTF8.GetBytes(text));
        FocusTerminal();
    }
}
