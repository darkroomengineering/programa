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
        Assert.AreEqual("Permission to use Edit on <path>", ApprovalBannerText.HidingPaths("Permission to use Edit on App.cs"));
        Assert.AreEqual("Permission to use Edit on <path>", ApprovalBannerText.HidingPaths("Permission to use Edit on Makefile"));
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
    public void ThePanelKeepsThePathsHiddenInTheToast()
    {
        var posted = new NotificationCenter().Post("w1", "s1", "team/private", "Permission to run: cat a/b", toast: true);
        var toast = posted.ForToast();
        Assert.AreEqual("<path>", toast.Title);
        Assert.AreEqual("Permission to run: cat <path>", toast.Body);
        Assert.AreEqual("team/private", posted.Title);
        Assert.AreEqual("Permission to run: cat a/b", posted.Body);
    }

    [TestMethod]
    [DataRow("Run TOKEN=hunter2")]
    [DataRow("Authorization: Bearer hunter2")]
    [DataRow("echo hunter2 | gh auth login --with-token")]
    [DataRow("echo hunter2 | sudo -kS id")]
    [DataRow("echo hunter2 | sudo\n--stdin id")]
    [DataRow("mysql app ^\r\n-phunter2")]
    [DataRow("mysql app `\n-phunter2")]
    [DataRow("mysql app \\\n-phunter2")]
    [DataRow("echo hunter2 | … (Yes, No)")]
    public void CredentialsStayOffTheLockScreen(string text)
    {
        var posted = new NotificationCenter().Post("w1", "s1", text, text, toast: true);
        Assert.IsFalse(posted.ForToast().Title.Contains("hunter2", StringComparison.Ordinal));
        Assert.IsFalse(posted.ForToast().Body.Contains("hunter2", StringComparison.Ordinal));
        Assert.AreEqual(text, posted.Body);
    }

    [TestMethod]
    [DataRow("Open Payroll.pdf or .env?", "Open <path> or <path>")]
    [DataRow(@"Built ""C:\My Files\Plan.txt"" today", "Built <path> today")]
    [DataRow("Bob's 'Secret Folder/Plan' is ready.", "Bob's <path> is ready.")]
    [DataRow("It's ready. Version 3.2", "It's ready. Version 3.2")]
    public void QuestionsAndCompletionsHideFiles(string body, string shown)
    {
        var posted = new NotificationCenter().Post("w1", "s1", "Payroll.pdf", body, toast: true);
        Assert.AreEqual("<path>", posted.ForToast().Title);
        Assert.AreEqual(shown, posted.ForToast().Body);
        Assert.AreEqual(body, posted.Body);
    }
}
