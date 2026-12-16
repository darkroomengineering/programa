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
        foreach (var extension in new[] { "png", "Jpg", "jpeg", "gif", "bmp", "tif", "tiff", "webp", "HEIC", "heif", "AVIF", "jxl", "ico", "svg" })
            Assert.AreEqual(FileRoute.Image, FileRouter.Classify($@"C:\my photos\shot.{extension}"));
        foreach (var extension in new[] { "glb", "GLTF", "stl", "obj", "3mf", "usdz" })
            Assert.AreEqual(FileRoute.Model, FileRouter.Classify($"models/object.{extension}"));
        foreach (var path in new[] { "image.png.exe", "readme", "model.obj/notes", "file.pdf" })
            Assert.AreEqual(FileRoute.SystemApp, FileRouter.Classify(path));
    }

    [TestMethod]
    public void SvgSizeReadsPixelLengthsThenViewBoxThenBrowserDefault()
    {
        static (double, double) Size(string svg) => AssetPanel.SvgSize(System.Text.Encoding.UTF8.GetBytes(svg));
        Assert.AreEqual((120d, 80d), Size("""<svg xmlns="http://www.w3.org/2000/svg" width="120px" height="80"/>"""));
        Assert.AreEqual((24d, 12d), Size("""<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24,12"/>"""));
        Assert.AreEqual((100d, 50d), Size("""<svg xmlns="http://www.w3.org/2000/svg" width="10cm" height="100%" viewBox="0 0 100 50"/>"""));
        Assert.AreEqual((40d, 20d), Size("""<svg xmlns="http://www.w3.org/2000/svg" width="40" viewBox="0 0 100 50"/>"""));
        Assert.AreEqual((300d, 150d), Size("""<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd"><svg xmlns="http://www.w3.org/2000/svg"/>"""));
        var (hugeWidth, hugeHeight) = Size("""<svg xmlns="http://www.w3.org/2000/svg" width="1e9" height="5e8"/>""");
        Assert.AreEqual(65536, hugeWidth, 1e-6);
        Assert.AreEqual(32768, hugeHeight, 1e-6);
        Assert.ThrowsExactly<System.Xml.XmlException>(() => Size("""<svg xmlns="http://www.w3.org/2000/svg" width="1e300" viewBox="0 0 1e-300 1"/>"""));
        Assert.ThrowsExactly<System.Xml.XmlException>(() => Size("<html/>"));
        Assert.ThrowsExactly<System.Xml.XmlException>(() => Size("not svg <svg"));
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
