using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>A toast can be read on the lock screen, so an approval's names no path; the panel keeps it.</summary>
[TestClass]
public sealed class ApprovalBannerTextTests
{
    [TestMethod]
    [DataRow("cat Sources/App.swift", "cat <path>")]
    [DataRow("./scripts/build.sh", "<path>")]
    [DataRow("curl https://example.com", "curl <path>")]
    [DataRow("cat ~/Developer/app/README.md > ~", "cat <path> > <path>")]
    [DataRow("FOO=/etc/hosts make", "<path> make")]
    [DataRow("open \"/Users/me/My Files/plan.pdf\" -g", "open <path> -g")]
    [DataRow("open '/Users/me/My Files/plan.pdf' -g", "open <path> -g")]
    [DataRow(@"open /Users/me/My\ Files/plan.pdf -g", "open <path> -g")]
    [DataRow("open \"/Users/me/My Files/cut…", "open <path>")]
    [DataRow(@"type C:\Users\me\plan.txt", "type <path>")]
    [DataRow(@"type ""C:\Users\me\My Files\plan.txt"" -Raw", "type <path> -Raw")]
    [DataRow(@".\scripts\build.ps1", "<path>")]
    [DataRow("git show HEAD~1", "git show HEAD~1")]
    [DataRow("dotnet build", "dotnet build")]
    public void ACommandNamesNoPath(string command, string shown) =>
        Assert.AreEqual($"Permission — Permission to run: {shown}", ApprovalBannerText.HidingPaths($"Permission — Permission to run: {command}"));

    [TestMethod]
    public void AFileApprovalNamesNoPath()
    {
        Assert.AreEqual("Permission to use Edit on App.cs", ApprovalBannerText.HidingPaths("Permission to use Edit on App.cs"));
        Assert.AreEqual("Permission to use Edit on <path>", ApprovalBannerText.HidingPaths(@"Permission to use Edit on Sources\Confidential Acquisition.pdf"));
        Assert.AreEqual("Review Bob's <path> Permission to run: cat <path>", ApprovalBannerText.HidingPaths("Review Bob's Sources/App.cs: Permission to run: cat a/b"));
        Assert.AreEqual("denied: <path>\nline two", ApprovalBannerText.HidingPathsInOutput("denied: \"C:\\My Files\\a.txt\"\nline two"));
    }

    [TestMethod]
    public void OnlyAnApprovalsRouteTextIsChanged()
    {
        var fields = new Dictionary<string, string> { ["body"] = "Permission to run: cat a/b", ["cwd"] = @"C:\repo" };
        var approval = ApprovalBannerText.RouteFields(new RouteEvent("agent/s1/needs_input/permission", fields, "w1", "s1"));
        Assert.AreEqual("Permission to run: cat <path>", approval["body"]);
        Assert.AreEqual(@"C:\repo", approval["cwd"]);
        var question = ApprovalBannerText.RouteFields(new RouteEvent("agent/s1/needs_input/question", fields, "w1", "s1"));
        Assert.AreEqual("Permission to run: cat a/b", question["body"]);
    }

    [TestMethod]
    public void ThePanelKeepsThePath()
    {
        var posted = new NotificationCenter().Post("w1", "s1", "Claude Code", "Permission to run: cat a/b", toast: true, approval: true);
        Assert.AreEqual("Permission to run: cat a/b", posted.Body);
    }
}
