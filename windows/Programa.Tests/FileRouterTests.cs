using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class FileRouterTests
{
    [TestMethod]
    public void RoutesOnlyTheFinalExtensionIgnoringCase()
    {
        foreach (var extension in new[] { "md", "MARKDOWN" })
            Assert.AreEqual(FileRoute.Markdown, FileRouter.Classify($"notes.jpg.{extension}"));
        foreach (var extension in new[] { "png", "Jpg", "jpeg", "gif", "bmp", "tif", "tiff", "webp", "HEIC", "heif" })
            Assert.AreEqual(FileRoute.Image, FileRouter.Classify($@"C:\my photos\shot.{extension}"));
        foreach (var extension in new[] { "glb", "GLTF", "stl", "obj", "3mf", "usdz" })
            Assert.AreEqual(FileRoute.Model, FileRouter.Classify($"models/object.{extension}"));
        foreach (var path in new[] { "image.png.exe", "readme", "model.obj/notes", "file.pdf" })
            Assert.AreEqual(FileRoute.SystemApp, FileRouter.Classify(path));
    }

    [TestMethod]
    public void PanelPreferenceDefaultsOnAndCanSendAllLinksToWindows()
    {
        Assert.IsTrue(AppSettings.Parse("{}").OpenFilesInPanels);
        var settings = AppSettings.Parse("""{"app":{"openFilesInPanels":false}}""");
        foreach (var path in new[] { "notes.md", "photo.png", "scene.glb" })
            Assert.AreEqual(FileRoute.SystemApp, FileRouter.Classify(path, settings.OpenFilesInPanels));
    }

    [TestMethod]
    public void TerminalIncludesQuotedSpacesAndExcludesSurroundingPunctuation()
    {
        Assert.AreEqual((4, 11, "shot.PNG"), TerminalView.UrlAt("see shot.PNG,", 7));
        Assert.AreEqual(@"C:\my files\a.obj", TerminalView.UrlAt("see \"C:\\my files\\a.obj\"", 10)?.Uri);
        Assert.AreEqual("../notes.md", TerminalView.UrlAt("see (../notes.md).", 8)?.Uri);
        Assert.AreEqual("file.pdf", TerminalView.UrlAt("see file.pdf", 5)?.Uri);
        Assert.IsNull(TerminalView.UrlAt("see shot.PNG,", 12));
        Assert.AreEqual("https://example.com/a.png", TerminalView.UrlAt("https://example.com/a.png", 20)?.Uri);
    }
}
