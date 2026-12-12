using System.Text;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class SettingsCatalogTests
{
    [TestMethod]
    public void TheSidebarListsEveryCategoryOnceInTheMacOrder()
    {
        var order = SettingsCatalog.Groups.SelectMany(group => group.Categories).Select(SettingsCatalog.Id).ToArray();
        CollectionAssert.AreEqual(new[] { "general", "appearance", "terminal", "shortcuts", "agents", "integrations", "notifications", "storage", "automation" }, order);
        CollectionAssert.AreEquivalent(Enum.GetValues<SettingsCategory>(), SettingsCatalog.Groups.SelectMany(group => group.Categories).ToArray());
    }

    [TestMethod]
    public void SettingsOpenTargetsResolveToTheirCategoryAndRow()
    {
        static void Opens(string? target, SettingsCategory category, string? row)
        {
            var resolved = SettingsCatalog.Resolve(target);
            var name = target ?? "(none)";
            Assert.IsNotNull(resolved, name);
            Assert.AreEqual(category, resolved.Value.Category, name);
            Assert.AreEqual(row, resolved.Value.Row, name);
        }
        Opens(null, SettingsCategory.General, null);
        Opens("keyboardShortcuts", SettingsCategory.Shortcuts, null);
        Opens("storage", SettingsCategory.Storage, null);
        Opens("integrations", SettingsCategory.Integrations, null);
        foreach (var id in new[] { "integrations.darkroomApps", "integrations.taskAccess", "integrations.iphoneConnection" })
            Opens(id, SettingsCategory.Integrations, id);
        Opens("app.reviewPanel", SettingsCategory.General, "app.reviewPanel");
        Opens("automation.socketControlMode", SettingsCategory.Automation, "automation.socketControlMode");
        Opens(SettingsCatalog.ShortcutRow("split_vertical"), SettingsCategory.Shortcuts, "shortcuts.bindings.split_vertical");
        Assert.IsNull(SettingsCatalog.Resolve("shortcuts.bindings.not_an_action"));
        Assert.IsNull(SettingsCatalog.Resolve("sidebarTint"));
    }

    [TestMethod]
    public void ShortcutsAreGroupedAsOnMacOS()
    {
        Assert.AreEqual(ShortcutGroup.AppAndWindow, SettingsCatalog.GroupOf("quit"));
        Assert.AreEqual(ShortcutGroup.Interface, SettingsCatalog.GroupOf("command_palette"));
        Assert.AreEqual(ShortcutGroup.Navigation, SettingsCatalog.GroupOf("select_workspace_3"));
        Assert.AreEqual(ShortcutGroup.Navigation, SettingsCatalog.GroupOf("new_tab"));
        Assert.AreEqual(ShortcutGroup.Panes, SettingsCatalog.GroupOf("split_horizontal"));
        Assert.AreEqual(ShortcutGroup.Panels, SettingsCatalog.GroupOf("open_review"));
        Assert.AreEqual(ShortcutGroup.Terminal, SettingsCatalog.GroupOf("font_bigger"));
        // Every group the window shows has actions in it.
        var used = ShortcutSettings.Defaults.Keys.Select(SettingsCatalog.GroupOf).ToHashSet();
        CollectionAssert.AreEquivalent(Enum.GetValues<ShortcutGroup>(), used.ToArray());
    }

    [TestMethod]
    public void SearchMatchesEveryWordInAnyOrderAndCase()
    {
        Assert.IsTrue(SettingsCatalog.Matches("", "Warn before quitting"));
        Assert.IsTrue(SettingsCatalog.Matches("QUIT warn", "Warn before quitting"));
        Assert.IsTrue(SettingsCatalog.Matches("ctrl+shift", "Split right Ctrl+Shift+D"));
        Assert.IsFalse(SettingsCatalog.Matches("warn sound", "Warn before quitting"));
    }

    [TestMethod]
    public void IntegrationSearchFindsAppsBeforeDiscoveryAndKeepsMobileAccessSeparate()
    {
        foreach (var query in new[] { "Darkroom Apps", "Darkroom アプリ", "Browsee", "Mesinyer", "NoteTaker", "Connected apps", "Refresh apps", "Website" })
        {
            Assert.IsTrue(SettingsCatalog.Matches(query, "Apps Integrations", "integrations.darkroomApps"), query);
            Assert.IsFalse(SettingsCatalog.Matches(query, "Mobile Access Integrations", "integrations.iphoneConnection"), query);
        }
        foreach (var query in new[] { "iPhone Companion", "iPhone Connection", "Mobile Companion", "Pair a phone" })
        {
            Assert.IsTrue(SettingsCatalog.Matches(query, "Mobile Access Integrations", "integrations.iphoneConnection"), query);
            Assert.IsFalse(SettingsCatalog.Matches(query, "Apps Integrations", "integrations.darkroomApps"), query);
        }
    }

    [TestMethod]
    public void OnlyMissingPeersOfferTheirOwnWebsite()
    {
        var missing = new Darkroom.AppLink.Windows.CompanionDiscovery.Peer(
            "browsee", "Browsee", false, false, false, "not_installed", "unknown", null, null, []);
        Assert.AreEqual("https://browsee.app/", SettingsCatalog.Website(missing)?.AbsoluteUri);
        Assert.AreEqual("https://mesinyer.darkroom.engineering/", SettingsCatalog.Website(missing with { App = "mesinyer" })?.AbsoluteUri);
        Assert.AreEqual("https://notetaker.darkroom.engineering/", SettingsCatalog.Website(missing with { App = "notetaker" })?.AbsoluteUri);
        Assert.IsNull(SettingsCatalog.Website(missing with { App = "https://example.com/" }));
        Assert.IsNull(SettingsCatalog.Website(missing with { Present = true }));
        Assert.IsNull(SettingsCatalog.Website(missing with { Running = null }));
        Assert.IsNull(SettingsCatalog.Website(missing with { Verified = true }));
        Assert.IsNull(SettingsCatalog.Website(missing with { State = "identity_unverified" }));
        Assert.IsNull(SettingsCatalog.Website(missing with { Access = "enabled" }));
        Assert.IsNull(SettingsCatalog.Website(missing with { Distribution = "store" }));
        Assert.IsNull(SettingsCatalog.Website(missing with { Version = "1.0" }));
        Assert.IsNull(SettingsCatalog.Website(missing with { Capabilities = ["settings"] }));
    }

    [TestMethod]
    public void ReviewPanelIsOnDemandUnlessSetToAnotherValue()
    {
        Assert.AreEqual(ReviewPanelOpens.OnDemand, AppSettings.Parse("{}").ReviewPanel);
        Assert.AreEqual(ReviewPanelOpens.Never, AppSettings.Parse("""{ "app": { "reviewPanel": "never" } }""").ReviewPanel);
        Assert.AreEqual(ReviewPanelOpens.AgentsToo, AppSettings.Parse("""{ "app": { "reviewPanel": "agentsToo" } }""").ReviewPanel);
        Assert.AreEqual(ReviewPanelOpens.OnDemand, AppSettings.Parse("""{ "app": { "reviewPanel": "always" } }""").ReviewPanel);
    }

    [TestMethod]
    public void OnlyAgentsTooLetsAgentsOpenTheReviewPanel()
    {
        Assert.IsTrue(ReviewPanelOpens.OnDemand.AllowsUserOpen());
        Assert.IsFalse(ReviewPanelOpens.OnDemand.AllowsAgentOpen());
        Assert.IsFalse(ReviewPanelOpens.Never.AllowsUserOpen());
        Assert.IsFalse(ReviewPanelOpens.Never.AllowsAgentOpen());
        Assert.IsTrue(ReviewPanelOpens.AgentsToo.AllowsUserOpen());
        Assert.IsTrue(ReviewPanelOpens.AgentsToo.AllowsAgentOpen());
        var refusal = ReviewPanelPolicy.Disabled(ReviewPanelOpens.Never);
        Assert.AreEqual("disabled", refusal.Code);
        StringAssert.Contains(System.Text.Json.JsonSerializer.Serialize(refusal.Data), "\"value\":\"never\"");
    }

    [TestMethod]
    public void ConfigCheckReportsAnUnknownReviewPanelValue()
    {
        var problems = SettingsCheck.Problems(Encoding.UTF8.GetBytes("""
            {
              "app": {
                "reviewPanel": "always"
              }
            }
            """));
        Assert.AreEqual("settings.json:3: app.reviewPanel: expected one of \"onDemand\", \"never\", \"agentsToo\"", problems.Single().Format("settings.json"));
        Assert.AreEqual(0, SettingsCheck.Problems(Encoding.UTF8.GetBytes("""{ "app": { "reviewPanel": "agentsToo" } }""")).Count);
    }
}
