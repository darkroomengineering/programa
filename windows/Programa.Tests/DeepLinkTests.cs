using System.Text;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class DeepLinkTests
{
    private static string? Opens(string link, bool development = false)
    {
        Assert.IsTrue(DeepLinks.TryParseSettings(link, development, out var target), link);
        return target;
    }

    private static void Ignores(string link, bool development = false) =>
        Assert.IsFalse(DeepLinks.TryParseSettings(link, development, out _), link);

    [TestMethod]
    public void SettingsLinksOpenTheirSectionAsOnMacOS()
    {
        Assert.IsNull(Opens("programa://settings"));
        Assert.IsNull(Opens("programa://settings/"));
        Assert.AreEqual("terminal", Opens("programa://settings/terminal"));
        Assert.AreEqual("automation", Opens("PROGRAMA://Settings/Automation"));
        Assert.AreEqual("app.reviewPanel", Opens("programa://settings/app.reviewPanel"));
        Assert.AreEqual("automation.socketControlMode", Opens("programa://settings/automation.socketControlMode"));
        Assert.AreEqual("storage", Opens("programa://settings/worktrees"));
        Assert.AreEqual("keyboardShortcuts", Opens("programa://settings/keyboardShortcuts"));
        Assert.AreEqual("keyboardShortcuts", Opens("programa://settings/keyboard-shortcuts"));
        Assert.AreEqual("keyboardShortcuts", Opens("programa://settings/KEYBOARDSHORTCUTS"));
        Assert.AreEqual(SettingsCatalog.ShortcutRow("split_vertical"), Opens("programa://settings/shortcuts.bindings.split_vertical"));
        Assert.AreEqual("notifications", Opens("programa://settings/notifications?from=web#top"));
        Assert.AreEqual("general", Opens("programa://settings/%67eneral"));
    }

    [TestMethod]
    public void OtherLinksDoNothing()
    {
        Ignores("programa://settings/not-a-section");
        Ignores("programa://settings/terminal/extra");
        Ignores("programa://workspace/7f0c9a0e-2b0a-4b54-9a51-1d3c1c0d2a11");
        Ignores("https://settings/terminal");
        Ignores("programa:settings");
        Ignores("not a link");
        Ignores("programa://settings/" + new string('a', DeepLinks.MaxLinkLength));
    }

    [TestMethod]
    public void OnlyDevelopmentBuildsTakeTheDevelopmentScheme()
    {
        Ignores("programa-dev://settings/terminal");
        Assert.AreEqual("terminal", Opens("programa-dev://settings/terminal", development: true));
        Assert.AreEqual("terminal", Opens("programa://settings/terminal", development: true));
    }

    [TestMethod]
    public void TheLinkIsFoundAmongTheLaunchArguments()
    {
        Assert.AreEqual("programa://settings/agents", DeepLinks.FromArguments(["--flag", "programa://settings/agents"], false));
        Assert.IsNull(DeepLinks.FromArguments(["programa-dev://settings"], false));
        Assert.AreEqual("programa-dev://settings", DeepLinks.FromArguments(["programa-dev://settings"], true));
        Assert.IsNull(DeepLinks.FromArguments(["--version", "C:\\Users\\me\\programa"], true));
        Assert.IsNull(DeepLinks.FromArguments([], false));
    }

    [TestMethod]
    public void WindowsRunsThisExecutableWithTheLinkAsItsOneArgument() =>
        Assert.AreEqual("\"C:\\Program Files\\Programa\\programa.exe\" \"%1\"", DeepLinks.OpenCommand(@"C:\Program Files\Programa\programa.exe"));

    [TestMethod]
    public async Task ThePipeReadsOneLineAndRefusesOversizedOnes()
    {
        static Task<string?> Read(string text) =>
            DeepLinks.ReadLinkAsync(new MemoryStream(Encoding.UTF8.GetBytes(text)), CancellationToken.None);

        Assert.AreEqual("programa://settings/terminal", await Read("programa://settings/terminal\r\nignored"));
        Assert.AreEqual("programa://settings", await Read("programa://settings"));
        Assert.IsNull(await Read(""));
        Assert.IsNull(await Read("\n"));
        Assert.IsNull(await Read(new string('a', DeepLinks.MaxLinkLength + 10)));
        Assert.AreEqual(new string('a', DeepLinks.MaxLinkLength), await Read(new string('a', DeepLinks.MaxLinkLength) + "\n"));
    }
}
