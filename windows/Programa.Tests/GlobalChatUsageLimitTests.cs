using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>Resuming an agent stopped at its usage limit: reading the notice the agents print, when a card is offered,
/// and what a scheduled resume checks before it types "continue".</summary>
[TestClass]
public sealed class GlobalChatUsageLimitTests
{
    private static readonly TimeZoneInfo Lisbon = TimeZoneInfo.FindSystemTimeZoneById("Europe/Lisbon");
    private static readonly TimeZoneInfo Chicago = TimeZoneInfo.FindSystemTimeZoneById("America/Chicago");
    private static readonly Guid Workspace = Guid.NewGuid(), Surface = Guid.NewGuid();

    private static DateTimeOffset At(int year, int month, int day, int hour, int minute, TimeZoneInfo zone) =>
        new(TimeZoneInfo.ConvertTimeToUtc(new DateTime(year, month, day, hour, minute, 0, DateTimeKind.Unspecified), zone), TimeSpan.Zero);

    /// <summary>2026-12-01 10:30 in Lisbon (UTC+0 in winter).</summary>
    private static readonly DateTimeOffset Now = At(2026, 12, 1, 10, 30, Lisbon);

    private static DateTimeOffset? Parse(string text) => UsageLimitNotice.Parse(text, Now, Lisbon);

    [TestMethod]
    public void ReadsTheResetTimeEachAgentPrints()
    {
        Assert.AreEqual(At(2026, 12, 1, 15, 0, Lisbon), Parse("You've hit your limit · resets 3pm (Europe/Lisbon)"));
        Assert.AreEqual(At(2026, 12, 2, 4, 0, Lisbon), Parse("5-hour limit reached ∙ resets 4am"));
        Assert.AreEqual(At(2026, 12, 1, 15, 0, Chicago), Parse("Claude usage limit reached. Your limit will reset at 3pm (America/Chicago)."));
        Assert.AreEqual(At(2026, 12, 3, 16, 30, Lisbon), Parse("You've hit your weekly limit · resets Dec 3, 4:30pm (Europe/Lisbon)"));
        Assert.AreEqual(DateTimeOffset.FromUnixTimeSeconds(1_764_601_200), Parse("Claude AI usage limit reached|1764601200"));
        Assert.AreEqual(At(2026, 12, 1, 16, 12, Lisbon), Parse("You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro) or try again at 4:12 PM."));
        Assert.AreEqual(At(2026, 12, 2, 16, 12, Lisbon), Parse("You’ve hit your usage limit. Try again at Dec 2nd, 2026 4:12 PM."));
        Assert.AreEqual(Now + TimeSpan.FromMinutes(2 * 60 + 13), Parse("You've hit your usage limit. Try again in 2 hours 13 minutes."));
        Assert.AreEqual(At(2026, 12, 2, 0, 0, Lisbon), Parse("resets 12am"));
        Assert.AreEqual(At(2026, 12, 1, 12, 0, Lisbon), Parse("resets 12pm"));
    }

    [TestMethod]
    public void WordingItDoesNotKnowOrAResetTooFarAheadGivesNoTime()
    {
        Assert.IsNull(Parse("You've hit your weekly limit · resets Mon 9am"));
        Assert.IsNull(Parse("You've hit your limit · resets soon"));
        Assert.IsNull(Parse("You've hit your limit"));
        Assert.IsNull(Parse("You've hit your usage limit. Try again in 9 days."));
        Assert.IsNull(Parse("Claude AI usage limit reached|9999999999"));
        Assert.IsNull(Parse("Claude AI usage limit reached|17646012001"));
        Assert.IsNull(Parse("You’ve hit your usage limit. Try again at Dec 2nd, 2027 4:12 PM."));
        Assert.IsNotNull(Parse("You've hit your usage limit. Try again in 7 days 23 hours."));
    }

    [TestMethod]
    public void FindsOnlyANoticeTheAgentPrintedNearTheEnd()
    {
        var text = "⏺ Running the tests now.\n\n  ⎿  You've hit your limit · resets 3pm (Europe/Lisbon)\n\n╭──────╮\n│ >    │\n╰──────╯";
        var notice = UsageLimitNotice.Find(text, Now, Lisbon)!;
        Assert.AreEqual("You've hit your limit · resets 3pm (Europe/Lisbon)", notice.Line);
        Assert.AreEqual(At(2026, 12, 1, 15, 0, Lisbon), notice.ResetsAt);
        // A narrow terminal wraps the time onto the next line.
        Assert.AreEqual(At(2026, 12, 1, 16, 12, Lisbon),
            UsageLimitNotice.Find("■ You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro) or try\nagain at 4:12 PM.", Now, Lisbon)!.ResetsAt);
        Assert.IsNull(UsageLimitNotice.Find("■ You’ve hit your usage limit.", Now, Lisbon)!.ResetsAt);
        Assert.IsNull(UsageLimitNotice.Find("The agent said you've hit your limit · resets 3pm, so I waited.", Now, Lisbon));
        Assert.IsNull(UsageLimitNotice.Find("Context limit reached", Now, Lisbon));
        Assert.IsNull(UsageLimitNotice.Find("> You've hit your limit · resets 3pm", Now, Lisbon));
        var scrolledAway = string.Join('\n', new[] { "You've hit your limit · resets 3pm" }.Concat(Enumerable.Range(1, 20).Select(index => $"line {index}")));
        Assert.IsNull(UsageLimitNotice.Find(scrolledAway, Now, Lisbon));
    }

    [TestMethod]
    public void AMenuOrAnAutomaticContinueBlocksTyping()
    {
        const string Notice = "  ⎿  You've hit your limit · resets 3pm (Europe/Lisbon)";
        Assert.IsTrue(UsageLimitNotice.BlocksTyping(Notice + "\n What do you want to do?\n ❯ 1. Stop and wait for limit to reset\n   2. Upgrade your plan"));
        Assert.IsTrue(UsageLimitNotice.BlocksTyping("■ You’ve hit your usage limit.\n› 1. Switch model\n  2. Keep waiting"));
        Assert.IsTrue(UsageLimitNotice.BlocksTyping(Notice + "\n1. Wait\n2. Upgrade"));
        Assert.IsFalse(UsageLimitNotice.BlocksTyping("1. First I ran the tests\n2. Then I fixed it\n" + Notice));
    }

    private sealed class Access : IGlobalUsageAccess
    {
        internal GlobalUsagePlace? At = new("api", "claude", false);
        internal GlobalUsageAgent? Running = new(GlobalChatProvider.Codex, "codex:s1", 42);
        internal string? Text = "■ You’ve hit your usage limit. Try again in 2 hours.";
        internal readonly List<string> Typed = [];
        internal bool Waiting = true;

        public GlobalUsagePlace? Place(Guid workspaceId, Guid surfaceId) => At;
        public GlobalUsageAgent? Agent(Guid workspaceId, Guid surfaceId) => Running;
        public string? Screen(Guid workspaceId, Guid surfaceId) => Text;
        public GlobalChatAction? Prepare(Guid workspaceId, Guid surfaceId, string text) =>
            Waiting ? new GlobalChatAction(Guid.NewGuid(), workspaceId, surfaceId, "api", "claude", text) : null;
        public bool Deliver(GlobalChatAction action)
        {
            Typed.Add(action.Text);
            return true;
        }
    }

    private sealed class Scheduler : IGlobalChatScheduler
    {
        internal readonly List<(TimeSpan Delay, Action Action, Cancel Handle)> Pending = [];

        internal sealed class Cancel : IDisposable
        {
            internal bool Cancelled;
            public void Dispose() => Cancelled = true;
        }

        public IDisposable After(TimeSpan delay, Action action)
        {
            var handle = new Cancel();
            Pending.Add((delay, action, handle));
            return handle;
        }

        /// <summary>Runs everything due, as the clock reaches it.</summary>
        internal void RunAll()
        {
            while (Pending.Count > 0)
            {
                var (_, action, handle) = Pending[0];
                Pending.RemoveAt(0);
                if (!handle.Cancelled) action();
            }
        }
    }

    private DateTimeOffset _now = Now;
    private readonly List<string> _said = [];

    private GlobalChatUsageLimits Limits(Access access, Scheduler scheduler)
    {
        var limits = new GlobalChatUsageLimits(access, scheduler, () => _now, Lisbon);
        limits.Outcome += (text, _, _) => _said.Add(text);
        return limits;
    }

    private static void TurnEnded(GlobalChatUsageLimits limits, string? eventType = "turn.completed", string? stopReason = null) =>
        limits.NoteHook(Workspace, Surface, eventType, stopReason, "idle", "working");

    [TestMethod]
    public void ATurnEndingAtTheLimitOffersAResumeAndItTypesContinueAfterTheReset()
    {
        var access = new Access();
        var scheduler = new Scheduler();
        var limits = Limits(access, scheduler);
        TurnEnded(limits);
        Assert.AreEqual(0, limits.Actions.Count, "the screen is read a moment later");
        scheduler.RunAll();
        var offer = limits.Actions.Single();
        Assert.AreEqual("continue", offer.Text);
        Assert.AreEqual(Now + TimeSpan.FromHours(2), offer.UsageLimit!.ResetsAt);
        Assert.AreEqual(GlobalChatProvider.Codex, offer.UsageLimit.Provider);

        // The same notice still on screen after another turn end is not offered again.
        TurnEnded(limits);
        scheduler.RunAll();
        Assert.AreEqual(offer.Id, limits.Actions.Single().Id);

        Assert.AreEqual(true, limits.Resume(offer.Id));
        Assert.AreEqual(Now + TimeSpan.FromHours(2) + TimeSpan.FromMinutes(1), limits.Actions.Single().UsageLimit!.ResumeAt);
        Assert.IsNull(limits.Resume(Guid.NewGuid()));
        _now += TimeSpan.FromHours(3);
        scheduler.RunAll();
        CollectionAssert.AreEqual(new[] { "continue" }, access.Typed);
        CollectionAssert.AreEqual(new[] { "Its usage limit reset, so I told claude in api to continue." }, _said);
        Assert.AreEqual(0, limits.Actions.Count);
    }

    [TestMethod]
    public void AResumeNoteDoesNotReplaceAConversationThatCouldNotBeRead()
    {
        var directory = Path.Combine(Path.GetTempPath(), "programa-global-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        try
        {
            var file = Path.Combine(directory, "history.json");
            File.WriteAllText(file, "{ not readable");
            var scheduler = new Scheduler();
            var limits = Limits(new Access(), scheduler);
            _ = new GlobalChatController(directory, new GlobalChatTests.FakeWorkspaces(), new GlobalChatTests.FakeRunner(),
                () => (GlobalChatPersona.Neutral, new GlobalChatIdentity("Ultra", null)), action => action(), limits: limits);
            TurnEnded(limits);
            scheduler.RunAll();
            Assert.AreEqual(true, limits.Resume(limits.Actions.Single().Id));
            _now += TimeSpan.FromHours(3);
            scheduler.RunAll();
            Assert.AreEqual(1, _said.Count);
            Assert.AreEqual("{ not readable", File.ReadAllText(file));
        }
        finally { Directory.Delete(directory, true); }
    }

    [TestMethod]
    public void ClaudeCodeCountsOnlyWhenItsHookReportedTheLimit()
    {
        var access = new Access { Running = new(GlobalChatProvider.Claude, "claude-code:s1", 7), Text = "⎿  You've hit your limit · resets 3pm (Europe/Lisbon)" };
        var scheduler = new Scheduler();
        var limits = Limits(access, scheduler);
        TurnEnded(limits);
        scheduler.RunAll();
        Assert.AreEqual(0, limits.Actions.Count);
        TurnEnded(limits, "turn.aborted", "usage_limit");
        scheduler.RunAll();
        Assert.AreEqual(At(2026, 12, 1, 15, 0, Lisbon), limits.Actions.Single().UsageLimit!.ResetsAt);
    }

    [TestMethod]
    public void AResumeChecksEverythingAgainBeforeItTypes()
    {
        string Fire(Access access, Action<GlobalChatUsageLimits>? between = null)
        {
            _now = Now;
            _said.Clear();
            var scheduler = new Scheduler();
            var limits = Limits(access, scheduler);
            TurnEnded(limits);
            scheduler.RunAll();
            limits.Resume(limits.Actions.Single().Id);
            between?.Invoke(limits);
            _now += TimeSpan.FromHours(3);
            scheduler.RunAll();
            return _said.Single();
        }

        var agent = new Access();
        Assert.AreEqual("I didn’t resume claude in api: a different agent is running there now.",
            Fire(agent, _ => agent.Running = new(GlobalChatProvider.Codex, "codex:s2", 43)));
        var worked = new Access();
        Assert.AreEqual("claude in api was already working again, so I didn’t resume it.",
            Fire(worked, limits => limits.NoteHook(Workspace, Surface, null, null, "working", "idle")));
        var gone = new Access();
        Assert.AreEqual("I didn’t resume claude in api: its limit notice is gone.", Fire(gone, _ => gone.Text = "› "));
        var menu = new Access();
        Assert.AreEqual("I didn’t resume claude in api: it wasn’t waiting for a message.",
            Fire(menu, _ => menu.Text += "\n› 1. Switch model\n  2. Keep waiting"));
        var closed = new Access();
        Assert.AreEqual("I didn’t resume claude in api: its terminal is closed.", Fire(closed, _ => closed.At = null));
        Assert.AreEqual(0, agent.Typed.Count + worked.Typed.Count + gone.Typed.Count + menu.Typed.Count + closed.Typed.Count);
    }

    [TestMethod]
    public void DismissCancelsTheResumeAndThePhoneSeesTheOffer()
    {
        var access = new Access();
        var scheduler = new Scheduler();
        var limits = Limits(access, scheduler);
        TurnEnded(limits);
        scheduler.RunAll();
        var offer = limits.Actions.Single();
        limits.Resume(offer.Id);

        var snapshot = new GlobalChatSnapshot([], false, [], [], 0, GlobalChatProvider.Codex, Guid.NewGuid(), GlobalChatPersona.Neutral,
            new GlobalChatIdentity("Ultra", null), false, null, null) { UsageLimits = limits.Actions };
        var node = JsonNode.Parse(CompanionWire.Global(new GlobalChatResponse.Snapshot(snapshot)))!["global"]!["_0"]!["snapshot"]!["_0"]!["usageLimits"]![0]!;
        Assert.AreEqual(CompanionWire.Uuid(offer.Id), (string?)node["id"]);
        Assert.AreEqual("codex", (string?)node["usageLimit"]!["provider"]);
        Assert.AreEqual((double?)CompanionWire.Date(Now + TimeSpan.FromHours(2)), (double?)node["usageLimit"]!["resetsAt"]);
        Assert.IsNotNull(node["usageLimit"]!["resumeAt"]);

        limits.Dismiss(offer.Id);
        _now += TimeSpan.FromHours(3);
        scheduler.RunAll();
        Assert.AreEqual(0, access.Typed.Count);
        Assert.AreEqual(0, _said.Count);
    }
}
