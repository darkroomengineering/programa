using System.Text;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>The iPhone companion's wire format, against the JSON Swift's default coders write and
/// read for MobileChat/CompanionWire.swift.</summary>
[TestClass]
public sealed class CompanionTests
{
    private static readonly Guid Workspace = Guid.Parse("6F9619FF-8B86-D011-B42D-00C04FC964FF");
    private static readonly Guid Surface = Guid.Parse("0A1B2C3D-4E5F-4061-8273-8495A6B7C8D9");

    private static CompanionWire.Request? Decode(string json) => CompanionWire.Decode(Encoding.UTF8.GetBytes(json));

    /// <summary>A Global chat request as the phone wraps it: <c>{"global":{"_0":…}}</c>.</summary>
    private static GlobalChatRequest? Global(string inner) => (Decode("{\"global\":{\"_0\":" + inner + "}}") as CompanionWire.Request.Global)?.Value;

    private static JsonObject Parse(byte[] bytes) => (JsonObject)JsonNode.Parse(bytes)!;

    [TestMethod]
    public void ExistingPhoneKeepsItsChoicesAndReplacementStartsWithNoAccess()
    {
        var existing = new Companion.Peer { Id = "key", Name = "Phone" };
        var saved = new Companion.Configuration { Enabled = true, ViewWorkspaces = true, ControlWorkspaces = true, ShareGlobalChat = false };
        saved.Bind(existing);
        Assert.IsTrue(saved.ViewWorkspaces == true);
        Assert.IsTrue(saved.ControlWorkspaces == true);
        Assert.IsTrue(saved.ShareGlobalChat == false);
        var replacement = new Companion.Peer { Id = existing.Id, Name = existing.Name, EnrollmentId = Guid.NewGuid() };
        saved.Bind(replacement);
        Assert.IsTrue(saved.Enabled);
        Assert.IsFalse(saved.ViewWorkspaces == true);
        Assert.IsFalse(saved.ControlWorkspaces == true);
        Assert.IsFalse(saved.ShareGlobalChat == true);
        // The same phone again keeps what was chosen for it since.
        saved.ViewWorkspaces = saved.ShareGlobalChat = true;
        saved.Bind(replacement);
        Assert.IsTrue(saved.ViewWorkspaces == true);
        Assert.IsTrue(saved.ShareGlobalChat == true);
        saved.Bind(null);
        Assert.IsFalse(saved.ViewWorkspaces == true);
        Assert.IsFalse(saved.ShareGlobalChat == true);
    }

    [TestMethod]
    public void ControlWorkspacesNeverOutlivesViewWorkspaces()
    {
        var saved = new Companion.Configuration { ViewWorkspaces = false, ControlWorkspaces = true, ShareGlobalChat = true, PairingId = "key" };
        saved.Bind(new Companion.Peer { Id = "key", Name = "Phone" });
        Assert.IsFalse(saved.ControlWorkspaces == true);
        // The Global chat stands on its own.
        Assert.IsTrue(saved.ShareGlobalChat == true);
    }

    [TestMethod]
    public void OlderSettingsFoldIntoTheThreeGrants()
    {
        static Companion.Configuration Read(string json) => System.Text.Json.JsonSerializer.Deserialize<Companion.Configuration>(json)!;
        // Share Global Chat alone used to show workspaces too, so it grants View.
        var chat = Read("""{"Enabled":true,"ShareOpenWorkspaces":false,"ShareGlobalChat":true,"ShareTerminalControl":true,"ShareTaskRepositories":true,"PairingId":"key"}""");
        Assert.IsTrue(chat.ViewWorkspaces == true);
        Assert.IsTrue(chat.ControlWorkspaces == true);
        Assert.IsTrue(chat.ShareGlobalChat == true);
        Assert.IsNull(chat.ShareOpenWorkspaces);
        Assert.IsNull(chat.ShareTerminalControl);
        Assert.IsNull(chat.ShareTaskRepositories);
        var view = Read("""{"ShareOpenWorkspaces":true,"ShareGlobalChat":false,"ShareTerminalControl":false}""");
        Assert.IsTrue(view.ViewWorkspaces == true);
        Assert.IsFalse(view.ControlWorkspaces == true);
        Assert.IsFalse(view.ShareGlobalChat == true);
        // Typing without anything to view grants nothing.
        var typing = Read("""{"ShareOpenWorkspaces":false,"ShareGlobalChat":false,"ShareTerminalControl":true}""");
        Assert.IsFalse(typing.ViewWorkspaces == true);
        Assert.IsFalse(typing.ControlWorkspaces == true);
        // A file that already has the grants keeps them as they are, whatever older keys it still holds.
        var current = Read("""{"ViewWorkspaces":false,"ControlWorkspaces":false,"ShareGlobalChat":true,"WorkspaceScope":"DeveloperAndOpenWorkspaces"}""");
        Assert.IsTrue(current.ViewWorkspaces == false);
        Assert.IsTrue(current.ShareGlobalChat == true);
        Assert.AreEqual(WorkspaceScope.DeveloperAndOpenWorkspaces, current.WorkspaceScope);
        // The older keys are never written back.
        var written = System.Text.Json.JsonSerializer.Serialize(chat);
        foreach (var older in new[] { "ShareOpenWorkspaces", "ShareTerminalControl", "ShareTaskRepositories" })
            Assert.IsFalse(written.Contains(older, StringComparison.Ordinal), older);
        StringAssert.Contains(written, "\"ViewWorkspaces\":true");
    }

    [TestMethod]
    public void UnboundSettingsCannotGrantAccessToAFreshEnrollment()
    {
        var saved = new Companion.Configuration { ViewWorkspaces = true, ControlWorkspaces = true, ShareGlobalChat = true };
        saved.Bind(new Companion.Peer { Id = "key", Name = "Phone", EnrollmentId = Guid.NewGuid() });
        Assert.IsFalse(saved.ViewWorkspaces == true);
        Assert.IsFalse(saved.ControlWorkspaces == true);
        Assert.IsFalse(saved.ShareGlobalChat == true);
    }

    [TestMethod]
    public void DecodesThePhoneRequests()
    {
        var pair = Decode("""{"pair":{"code":"abc","deviceName":"Clément’s iPhone"}}""") as CompanionWire.Request.Pair;
        Assert.AreEqual("abc", pair?.Code);
        Assert.AreEqual("Clément’s iPhone", pair?.DeviceName);
        Assert.IsInstanceOfType<CompanionWire.Request.List>(Decode("""{"list":{}}"""));
        Assert.IsInstanceOfType<CompanionWire.Request.Unsupported>(Decode("""{"start":{"jobID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","messageID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","prompt":"x"}}"""));
        Assert.IsNull(Decode("""{"list":{},"pair":{}}"""));
        Assert.IsNull(Decode("""{"unknown":{}}"""));
        Assert.IsNull(Decode("not json"));
        Assert.IsNull(CompanionWire.Decode(new byte[CompanionWire.MaximumRequestBytes + 1]));
    }

    [TestMethod]
    public void DecodesGlobalChatRequests()
    {
        var id = Guid.NewGuid();
        var revision = Guid.NewGuid();
        // $$$ raw strings: a JSON request ends in a run of closing braces, which a $$ string reads as a hole.
        var send = Global($$$"""{"send":{"id":"{{{CompanionWire.Uuid(id)}}}","text":"hi","providerRevision":"{{{CompanionWire.Uuid(revision)}}}"}}""");
        Assert.AreEqual(new GlobalChatRequest.Send(id, "hi", null, revision), send);
        var scoped = Global($$$"""{"send":{"id":"{{{id}}}","text":"hi","workspaceID":"{{{Workspace}}}","providerRevision":"{{{revision}}}"}}""");
        Assert.AreEqual(new GlobalChatRequest.Send(id, "hi", Workspace, revision), scoped);
        Assert.IsInstanceOfType<GlobalChatRequest.Snapshot>(Global("""{"snapshot":{}}"""));
        Assert.AreEqual(new GlobalChatRequest.SwitchProvider(id, GlobalChatProvider.Claude, "notes", revision),
            Global($$$"""{"switchProvider":{"id":"{{{id}}}","provider":"claude","handoff":"notes","providerRevision":"{{{revision}}}"}}"""));
        Assert.AreEqual(new GlobalChatRequest.MarkSeen(1_733_000_000_000_000), Global("""{"markSeen":{"through":1733000000000000}}"""));
        Assert.AreEqual(new GlobalChatRequest.Terminal(Workspace, Surface),
            Global($$$"""{"terminal":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}"}}"""));
        Assert.AreEqual(new GlobalChatRequest.Answer(id, true), Global($$$"""{"answer":{"promptID":"{{{id}}}","allow":true}}"""));
        Assert.AreEqual(new GlobalChatRequest.Dismiss(id), Global($$$"""{"dismiss":{"actionID":"{{{id}}}"}}"""));
        Assert.AreEqual(new GlobalChatRequest.Stop(id), Global($$$"""{"stop":{"turnID":"{{{id}}}"}}"""));
        Assert.AreEqual(new GlobalChatRequest.Clear(id), Global($$$"""{"clear":{"id":"{{{id}}}"}}"""));
        Assert.IsNull(Global("""{"stop":{"turnID":"nope"}}"""));
        // A Swift enum case with a value always wraps it in "_0"; a bare request is not one.
        Assert.IsNull(Decode("""{"global":{"snapshot":{}}}"""));
        Assert.IsNull(Global($$$"""{"send":{"id":"{{{id}}}","text":"hi","workspaceID":"nope","providerRevision":"{{{revision}}}"}}"""));
    }

    [TestMethod]
    public void DecodesTheRemoteControlRequests()
    {
        var id = Guid.NewGuid();
        var repository = Guid.NewGuid();
        Assert.AreEqual(new GlobalChatRequest.Pick(id, 2), Global($$$"""{"pick":{"promptID":"{{{id}}}","number":2}}"""));
        Assert.AreEqual(new GlobalChatRequest.Input(Workspace, Surface, "yes", "enter", id),
            Global($$$"""{"input":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}","text":"yes","key":"enter","promptID":"{{{id}}}"}}"""));
        // Text, key and prompt are each optional, as Swift's defaulted parameters leave them out.
        Assert.AreEqual(new GlobalChatRequest.Input(Workspace, Surface, null, "escape", null),
            Global($$$"""{"input":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}","key":"escape"}}"""));
        Assert.IsNull(Global($$$"""{"input":{"workspaceID":"{{{Workspace}}}","surfaceID":"{{{Surface}}}","key":7}}"""));
        Assert.AreEqual(new GlobalChatRequest.LaunchTask(id, repository, "Fix login", "Fix it.", GlobalChatProvider.Claude),
            Global($$$"""{"launchTask":{"id":"{{{id}}}","repositoryID":"{{{repository}}}","title":"Fix login","prompt":"Fix it.","provider":"claude"}}"""));
        Assert.AreEqual(new GlobalChatRequest.LaunchTask(id, repository, "", "Fix it.", null),
            Global($$$"""{"launchTask":{"id":"{{{id}}}","repositoryID":"{{{repository}}}","title":"","prompt":"Fix it."}}"""));
        Assert.IsNull(Global($$$"""{"launchTask":{"id":"{{{id}}}","repositoryID":"{{{repository}}}","title":"","prompt":"Fix it.","provider":"gemini"}}"""));
    }

    [TestMethod]
    public void TheInboxListsTaskAccessRepositoriesOnlyWhenGiven()
    {
        var repository = new TaskRepository(Guid.NewGuid(), "api", @"C:\code\api");
        var listed = Parse(CompanionWire.Snapshot(null, [repository]))["snapshot"]!["_0"]!["repositories"]!.AsArray();
        Assert.AreEqual(1, listed.Count);
        Assert.AreEqual(CompanionWire.Uuid(repository.Id), listed[0]!["id"]!.GetValue<string>());
        Assert.AreEqual("api", listed[0]!["name"]!.GetValue<string>());
        // The checkout path stays on the PC.
        Assert.IsFalse(listed[0]!.AsObject().ContainsKey("checkout"));
    }

    [TestMethod]
    public void AChangedPermissionKeepsThePhonePairedAndOtherGrantsIntact()
    {
        var global = """{"global":{"_0":{"snapshot":{}}}}"""u8.ToArray();
        var list = """{"list":{}}"""u8.ToArray();

        var workspace = """{"workspace":{"_0":{"snapshot":{}}}}"""u8.ToArray();

        Assert.AreEqual("""{"global":{"_0":{"failure":{"_0":"unavailable"}}}}""",
            Encoding.UTF8.GetString(Companion.AccessChanged(global, samePairing: true, shareGlobalChat: true, viewWorkspaces: false)));
        Assert.AreEqual("""{"global":{"_0":{"failure":{"_0":"disabled"}}}}""",
            Encoding.UTF8.GetString(Companion.AccessChanged(global, samePairing: true, shareGlobalChat: false, viewWorkspaces: true)));
        Assert.AreEqual("""{"failure":{"_0":"unavailable"}}""",
            Encoding.UTF8.GetString(Companion.AccessChanged(list, samePairing: true, shareGlobalChat: false, viewWorkspaces: false)));
        // Workspace answers follow View Workspaces, whatever the Global chat's grant.
        Assert.AreEqual("""{"workspace":{"_0":{"failure":{"_0":"unavailable"}}}}""",
            Encoding.UTF8.GetString(Companion.AccessChanged(workspace, samePairing: true, shareGlobalChat: false, viewWorkspaces: true)));
        Assert.AreEqual("""{"workspace":{"_0":{"failure":{"_0":"disabled"}}}}""",
            Encoding.UTF8.GetString(Companion.AccessChanged(workspace, samePairing: true, shareGlobalChat: true, viewWorkspaces: false)));
        foreach (var request in new[] { list, global, workspace })
            Assert.AreEqual("""{"failure":{"_0":"unauthorized"}}""",
                Encoding.UTF8.GetString(Companion.AccessChanged(request, samePairing: false, shareGlobalChat: true, viewWorkspaces: true)));
    }

    [TestMethod]
    public void EncodesAnswersInSwiftsShape()
    {
        Assert.AreEqual("""{"paired":{}}""", Encoding.UTF8.GetString(CompanionWire.Paired()));
        Assert.AreEqual("""{"failure":{"_0":"unauthorized"}}""", Encoding.UTF8.GetString(CompanionWire.Failed(CompanionWire.Failure.Unauthorized)));
        Assert.AreEqual("""{"failure":{"_0":"invalidRequest"}}""", Encoding.UTF8.GetString(CompanionWire.Failed(CompanionWire.Failure.InvalidRequest)));

        var hidden = Parse(CompanionWire.Snapshot(null))["snapshot"]!["_0"]!.AsObject();
        Assert.AreEqual(0, hidden["repositories"]!.AsArray().Count);
        Assert.AreEqual(0, hidden["jobs"]!.AsArray().Count);
        Assert.IsFalse(hidden.ContainsKey("openWorkspaces"));
        Assert.IsTrue(hidden["supportsGlobalChat"]!.GetValue<bool>());
        // Like an older Mac, a snapshot without a keep-awake state leaves the field out.
        Assert.IsFalse(hidden.ContainsKey("macAwakeStatus"));
        foreach (var (status, wire) in new[] { (AwakeStatus.KeepingAwake, "keepingAwake"), (AwakeStatus.CanSleep, "canSleep"), (AwakeStatus.Off, "off") })
            Assert.AreEqual(wire, Parse(CompanionWire.Snapshot(null, null, status))["snapshot"]!["_0"]!["macAwakeStatus"]!.GetValue<string>());

        var shared = Parse(CompanionWire.Snapshot(new([new(Workspace, "api", GlobalChatActivity.Blocked), new(Surface, "web", null)], true)))["snapshot"]!["_0"]!["openWorkspaces"]!;
        Assert.IsTrue(shared["hasMore"]!.GetValue<bool>());
        Assert.AreEqual("6F9619FF-8B86-D011-B42D-00C04FC964FF", shared["items"]![0]!["id"]!.GetValue<string>());
        Assert.AreEqual("blocked", shared["items"]![0]!["activity"]!.GetValue<string>());
        Assert.IsFalse(shared["items"]![1]!.AsObject().ContainsKey("activity"));
    }

    [TestMethod]
    public void EncodesTheGlobalSnapshot()
    {
        var date = new DateTimeOffset(2026, 12, 1, 15, 0, 0, TimeSpan.Zero);
        var prompt = new GlobalChatPrompt(Guid.NewGuid(), GlobalChatPromptKind.Permission, "Run tests?");
        var snapshot = new GlobalChatSnapshot(
            [new GlobalChatMessage(Guid.NewGuid(), GlobalChatRole.Assistant, "All quiet.", date, GlobalChatProvider.Codex, Workspace)],
            false,
            [new GlobalChatWorkspace(Workspace, "api", [new GlobalChatSurface(Surface, "claude", GlobalChatProvider.Claude, GlobalChatActivity.Blocked, prompt)])],
            [new GlobalChatEvent(42, GlobalChatEventKind.NeedsInput, date, Workspace, Surface, "api", "claude", null)],
            41, GlobalChatProvider.Codex, Guid.NewGuid(), GlobalChatPersona.Overseer, new GlobalChatIdentity("Ultra", "🤖"), false, null,
            GlobalChatIssue.SignInRequired);
        var value = Parse(CompanionWire.Global(new GlobalChatResponse.Snapshot(snapshot)))["global"]!["_0"]!["snapshot"]!["_0"]!;
        var message = value["messages"]![0]!;
        Assert.AreEqual("assistant", message["role"]!.GetValue<string>());
        Assert.AreEqual("codex", message["provider"]!.GetValue<string>());
        Assert.AreEqual(CompanionWire.Uuid(Workspace), message["workspaceID"]!.GetValue<string>());
        Assert.IsFalse(message.AsObject().ContainsKey("surfaceID"));
        Assert.AreEqual(CompanionWire.Date(date), message["date"]!.GetValue<double>());
        var surface = value["workspaces"]![0]!["surfaces"]![0]!;
        Assert.AreEqual("permission", surface["prompt"]!["kind"]!.GetValue<string>());
        Assert.AreEqual("blocked", surface["activity"]!.GetValue<string>());
        Assert.AreEqual("needsInput", value["events"]![0]!["kind"]!.GetValue<string>());
        Assert.AreEqual(42L, value["events"]![0]!["id"]!.GetValue<long>());
        Assert.AreEqual("signInRequired", value["issue"]!.GetValue<string>());
        Assert.AreEqual("overseer", value["persona"]!.GetValue<string>());
        Assert.AreEqual("Ultra", value["identity"]!["name"]!.GetValue<string>());
        Assert.IsFalse(value.AsObject().ContainsKey("pendingAction"));
        Assert.IsFalse(value.AsObject().ContainsKey("runningTurn"));
        Assert.IsFalse(value.AsObject().ContainsKey("clearedThrough"));
        Assert.IsTrue(value["supportsClear"]!.GetValue<bool>());
        Assert.IsTrue(value["supportsPick"]!.GetValue<bool>());
        Assert.IsTrue(value["supportsInput"]!.GetValue<bool>());
        Assert.IsTrue(value["supportsDirectTaskLaunch"]!.GetValue<bool>());
        Assert.IsFalse(value["allowsTerminalControl"]!.GetValue<bool>());
        Assert.IsFalse(value["workspaces"]![0]!.AsObject().ContainsKey("readyPullRequest"));

        var turn = Guid.NewGuid();
        var running = snapshot with
        {
            Workspaces = [new GlobalChatWorkspace(Workspace, "api", [], new GlobalChatPullRequest(12, "PR", Surface))],
            RunningTurn = turn, ClearedThrough = turn, AllowsTerminalControl = true,
        };
        var busy = Parse(CompanionWire.Global(new GlobalChatResponse.Snapshot(running)))["global"]!["_0"]!["snapshot"]!["_0"]!;
        Assert.AreEqual(CompanionWire.Uuid(turn), busy["runningTurn"]!.GetValue<string>());
        Assert.AreEqual(CompanionWire.Uuid(turn), busy["clearedThrough"]!.GetValue<string>());
        Assert.IsTrue(busy["allowsTerminalControl"]!.GetValue<bool>());
        var ready = busy["workspaces"]![0]!["readyPullRequest"]!;
        Assert.AreEqual((12, "PR", CompanionWire.Uuid(Surface)), (ready["number"]!.GetValue<int>(), ready["label"]!.GetValue<string>(), ready["surfaceID"]!.GetValue<string>()));

        Assert.AreEqual("""{"global":{"_0":{"failure":{"_0":"disabled"}}}}""",
            Encoding.UTF8.GetString(CompanionWire.Global(new GlobalChatResponse.Failure(GlobalChatIssue.Disabled))));
        var terminal = Parse(CompanionWire.Global(new GlobalChatResponse.Terminal(new GlobalChatTerminal(Workspace, Surface, "claude", "$ ok"))))["global"]!["_0"]!["terminal"]!["_0"]!;
        Assert.AreEqual(CompanionWire.Uuid(Surface), terminal["surfaceID"]!.GetValue<string>());
        // An answer over the 256 KB limit becomes a failure the phone can read.
        var huge = new GlobalChatTerminal(Workspace, Surface, "claude", new string('x', CompanionWire.MaximumResponseBytes));
        Assert.AreEqual("""{"failure":{"_0":"unavailable"}}""", Encoding.UTF8.GetString(CompanionWire.Global(new GlobalChatResponse.Terminal(huge))));
    }

    [TestMethod]
    public void DatesCountFromSwiftsReferenceDate()
    {
        Assert.AreEqual(0.0, CompanionWire.Date(new DateTimeOffset(2001, 1, 1, 0, 0, 0, TimeSpan.Zero)));
        Assert.AreEqual(86_400.5, CompanionWire.Date(new DateTimeOffset(2001, 1, 2, 2, 0, 0, 500, TimeSpan.FromHours(2))));
        var now = DateTimeOffset.UtcNow;
        Assert.IsTrue((CompanionWire.Date(CompanionWire.Date(now)) - now).Duration() < TimeSpan.FromMilliseconds(1));
    }

    [TestMethod]
    public void PairingUrlMatchesWhatThePhoneParses()
    {
        var token = new string('a', 64);
        var url = new Uri(CompanionWire.PairingUrl("endpointabc123", token, "DESKTOP 1"));
        Assert.AreEqual("programa-pair", url.Scheme);
        Assert.AreEqual("pair", url.Host);
        var items = url.Query.TrimStart('?').Split('&').Select(part => part.Split('=', 2)).ToDictionary(part => part[0], part => Uri.UnescapeDataString(part[1]));
        CollectionAssert.AreEquivalent(new[] { "v", "t", "k", "n" }, items.Keys.ToArray());
        Assert.AreEqual("1", items["v"]);
        Assert.AreEqual("endpointabc123", items["t"]);
        Assert.AreEqual(token, items["k"]);
        Assert.AreEqual("DESKTOP 1", items["n"]);
    }

    [TestMethod]
    public void PairingChecksTheNameAndToken()
    {
        Assert.AreEqual("Phone", CompanionWire.ValidDeviceName("  Phone \n"));
        Assert.IsNull(CompanionWire.ValidDeviceName("   "));
        Assert.IsNull(CompanionWire.ValidDeviceName("a\u0007b"));
        Assert.IsNull(CompanionWire.ValidDeviceName(new string('é', 129)));
        Assert.IsTrue(CompanionWire.SameToken("abcd", "abcd"));
        Assert.IsFalse(CompanionWire.SameToken("abcd", "abce"));
        Assert.IsFalse(CompanionWire.SameToken("abcd", "abc"));
    }

    [TestMethod]
    public void WorkspaceActivityIsTheBusiestAgent()
    {
        Assert.AreEqual(GlobalChatActivity.Blocked, Companion.WorkspaceActivity([GlobalChatActivity.Idle, GlobalChatActivity.Blocked, GlobalChatActivity.Working]));
        Assert.AreEqual(GlobalChatActivity.Working, Companion.WorkspaceActivity([null, GlobalChatActivity.Working, GlobalChatActivity.Idle]));
        Assert.AreEqual(GlobalChatActivity.Idle, Companion.WorkspaceActivity([null, GlobalChatActivity.Idle]));
        Assert.IsNull(Companion.WorkspaceActivity([null]));
    }

    [TestMethod]
    public void IdentityKeepsTheKeyWhenThePhoneIsForgotten()
    {
        var path = Path.Combine(Path.GetTempPath(), "programa-companion-" + Guid.NewGuid().ToString("N"), "identity.bin");
        try
        {
            var created = Companion.IdentityStore.LoadOrCreate(path);
            Assert.AreEqual(32, created.Secret.Length);
            Companion.IdentityStore.Save(path, new Companion.Identity { Secret = created.Secret, Peer = new Companion.Peer { Id = "phone", Name = "Phone" } });
            // Encrypted for this user: the key is not in the file as written.
            CollectionAssert.AreNotEqual(created.Secret, File.ReadAllBytes(path).Take(32).ToArray());
            Assert.AreEqual("phone", Companion.IdentityStore.LoadOrCreate(path).Peer?.Id);
            Companion.IdentityStore.Forget(path);
            var forgotten = Companion.IdentityStore.LoadOrCreate(path);
            Assert.IsNull(forgotten.Peer);
            CollectionAssert.AreEqual(created.Secret, forgotten.Secret);
        }
        finally { Directory.Delete(Path.GetDirectoryName(path)!, true); }
    }

    [TestMethod]
    public void QrCodeHasSquareModules()
    {
        var (width, dark) = CompanionTransport.Qr(CompanionWire.PairingUrl("endpoint" + new string('a', 120), new string('b', 64), "PC"))
            ?? throw new AssertFailedException("no QR code");
        Assert.IsTrue(width >= 21);
        Assert.AreEqual(width * width, dark.Length);
        // The finder pattern's corner module is dark.
        Assert.IsTrue(dark[0]);
    }
}
