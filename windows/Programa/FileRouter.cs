namespace Programa;

internal enum FileRoute { SystemApp, Markdown, Image, Model }

internal static class FileRouter
{
    internal static FileRoute Classify(string path, bool openInPanels = true) =>
        !openInPanels ? FileRoute.SystemApp : Path.GetExtension(path).ToLowerInvariant() switch
        {
            ".md" or ".markdown" => FileRoute.Markdown,
            ".png" or ".jpg" or ".jpeg" or ".gif" or ".bmp" or ".tiff" or ".tif" or ".webp" or ".heic" or ".heif"
                or ".avif" or ".jxl" or ".ico" or ".svg" => FileRoute.Image,
            ".glb" or ".gltf" or ".stl" or ".obj" or ".3mf" or ".usdz" => FileRoute.Model,
            _ => FileRoute.SystemApp,
        };
}
