using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.UI.Dispatching;

namespace Programa;

/// <summary>The iPhone companion, as macOS's MobileChatCompanionModel and MobileChatHost: turning
/// iPhone access on starts an Iroh endpoint with this PC's own key; a pairing code (a QR code for
/// five minutes) enrolls one phone; the paired phone can then read the shared workspaces and the
/// Global chat when the owner turns those on. Removing access or turning it off forgets the phone.
/// Task access (the iPhone inbox's isolated tasks) is macOS only for now: the phone's task requests
/// get "unavailable", as on a Mac without a repository. Everything here runs on the UI thread.</summary>
internal static partial class Companion
{
    /// <summary>Unavailable: the session receipt could not be taken (another copy of Programa runs) or the
    /// settings changed under this session. ReviewRequired: the last run did not end cleanly, so the saved
    /// permissions wait for the owner. Terminated: Programa is quitting.</summary>
    internal enum State { Unavailable, ReviewRequired, Terminated, Stopped, Starting, Unpaired, Preparing, Inviting, Paired, Stopping }

    internal enum Problem { Start, Invitation, Revoke, Save }

    internal sealed record Invitation(string Url, string Token, int Width, bool[] Dark, DateTimeOffset Expires);

    /// <summary>configuration.json. Three grants: View Workspaces (read only), Control Workspaces (every change, and typing
    /// from the Global chat; needs View), and the Global chat (on its own). A file written before them keeps its
    /// choices: View is what Share Open Workspaces or Share Global Chat granted, Control what Allow Typing granted.</summary>
    internal sealed class Configuration : IJsonOnDeserialized
    {
        public bool Enabled { get; set; }
        public bool? ViewWorkspaces { get; set; }
        public bool? ControlWorkspaces { get; set; }
        public bool? ShareGlobalChat { get; set; }
        public WorkspaceScope? WorkspaceScope { get; set; }
        public string? PairingId { get; set; }
        /// <summary>The session that wrote this file; settings without one predate the crash review.</summary>
        public Guid? SessionId { get; set; }

        /// <summary>Read from older files only, then folded into the grants above and never written again.</summary>
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
        public bool? ShareOpenWorkspaces { get; set; }
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
        public bool? ShareTerminalControl { get; set; }
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
        public bool? ShareTaskRepositories { get; set; }

        void IJsonOnDeserialized.OnDeserialized() => Migrate();

        /// <summary>Folds the older grants into the three, once; a file that already has them keeps them as they are.</summary>
        internal void Migrate()
        {
            if (ViewWorkspaces is null && ControlWorkspaces is null && (ShareOpenWorkspaces is not null || ShareGlobalChat is not null || ShareTerminalControl is not null))
            {
                ViewWorkspaces = ShareOpenWorkspaces == true || ShareGlobalChat == true;
                ControlWorkspaces = ViewWorkspaces == true && ShareTerminalControl == true;
            }
            ShareOpenWorkspaces = ShareTerminalControl = ShareTaskRepositories = null;
            if (ViewWorkspaces != true && ControlWorkspaces == true) ControlWorkspaces = false;
        }

        internal void Bind(Peer? peer)
        {
            // A phone paired before enrollment ids keeps the choices made for it; any other phone starts with nothing.
            if (!(peer is { EnrollmentId: null } && PairingId is null) && (peer is null || peer.PairingId != PairingId))
                ViewWorkspaces = ControlWorkspaces = ShareGlobalChat = false;
            if (ViewWorkspaces != true) ControlWorkspaces = false;
            PairingId = peer?.PairingId;
        }
    }

    internal sealed class Peer
    {
        public string Id { get; set; } = "";
        public string Name { get; set; } = "";
        public Guid? EnrollmentId { get; set; }
        internal string PairingId => EnrollmentId?.ToString("D") ?? Id;
    }

    internal sealed class Identity
    {
        public byte[] Secret { get; set; } = [];
        public Peer? Peer { get; set; }
    }

    internal static readonly TimeSpan InvitationLifetime = TimeSpan.FromMinutes(5);
    private const int MaximumOpenWorkspaces = 64;

    private static DispatcherQueue? _dispatcher;
    private static Configuration _configuration = new();
    private static Identity? _identity;
    private static CompanionTransport? _transport;
    private static Invitation? _invitation;
    private static DispatcherQueueTimer? _expiry;
    private static volatile CancellationTokenSource _accessRevision = new();

    private static CompanionSession? _session;
    /// <summary>The settings file's bytes as this session last read or wrote them; null when there is none.</summary>
    private static byte[]? _saved;
    private static Guid _review;

    internal static State Current { get; private set; } = State.Unavailable;
    internal static Problem? Issue { get; private set; }
    internal static Invitation? Code => Current == State.Inviting ? _invitation : null;
    internal static string? PairedName => _identity?.Peer?.Name;
    internal static string? PairedId => _identity?.Peer?.PairingId;
    internal static bool IsOptedIn => _configuration.Enabled;
    internal static bool HasPairedPhone => Current == State.Paired;

    /// <summary>Raised on the UI thread whenever anything above changes.</summary>
    internal static event Action? Changed;

    internal static string Directory { get; } = Path.Combine(
        BuildIdentity.DataDirectory, $"iPhone Companion{BuildIdentity.DevSuffix}");
    private static string ConfigurationPath => Path.Combine(Directory, "configuration.json");
    private static string IdentityPath => Path.Combine(Directory, "identity.bin");

    /// <summary>View Workspaces: the phone reads workspaces, terminals and diffs. Turning it off turns Control off too.</summary>
    internal static bool ViewWorkspaces
    {
        get => _configuration.ViewWorkspaces == true && HasPairedPhone;
        set
        {
            if (!HasPairedPhone) return;
            _configuration.ViewWorkspaces = value;
            if (!value) _configuration.ControlWorkspaces = false;
            Save();
            Changed?.Invoke();
        }
    }

    /// <summary>Control Workspaces: every change the phone can make, and typing into terminals from the Global chat.
    /// Needs View Workspaces.</summary>
    internal static bool ControlWorkspaces
    {
        get => _configuration.ControlWorkspaces == true && ViewWorkspaces;
        set
        {
            if (!ViewWorkspaces) return;
            _configuration.ControlWorkspaces = value;
            Save();
            Changed?.Invoke();
        }
    }

    /// <summary>The Global chat (Ultron), independent of the workspace grants.</summary>
    internal static bool ShareGlobalChat
    {
        get => _configuration.ShareGlobalChat == true && HasPairedPhone;
        set
        {
            if (!HasPairedPhone) return;
            _configuration.ShareGlobalChat = value;
            Save();
            Changed?.Invoke();
        }
    }

    internal static WorkspaceScope Scope
    {
        get => _configuration.WorkspaceScope ?? WorkspaceScope.AllowedFolders;
        set
        {
            if (!HasPairedPhone || value == Scope) return;
            _configuration.WorkspaceScope = value;
            Save();
            Changed?.Invoke();
        }
    }

    /// <summary>What the paired phone may do right now.</summary>
    internal static CompanionGrant Grant => new(ViewWorkspaces, ControlWorkspaces, ShareGlobalChat, Scope);

    private static CompanionWorkspaceService? _workspaceService;

    /// <summary>The phone's workspace requests; made on the UI thread on first use.</summary>
    private static CompanionWorkspaceService WorkspaceService => _workspaceService ??= new(MainWindow.CompanionWorkspaceHost.Shared);

    private static void RepositoriesChanged() => Changed?.Invoke();

    /// <summary>At launch: reads the settings and starts the connection when it was on, unless the last
    /// run did not end cleanly (macOS INC-2598).</summary>
    internal static void ResumeIfEnabled(DispatcherQueue dispatcher)
    {
        _dispatcher = dispatcher;
        TaskAccess.Shared.Changed += RepositoriesChanged;
        TaskAccess.Shared.Removed += () =>
        {
            // A removed repository is out of the phone's reach at once, even mid-request.
            if (ControlWorkspaces) InvalidateAccess();
        };
        LoadSession();
    }

    /// <summary>Takes the session receipt and reads the settings: Stopped (then started when it was on),
    /// ReviewRequired, or Unavailable when another copy of Programa holds the receipt. Retry calls it again.</summary>
    internal static void LoadSession()
    {
        if (Current != State.Unavailable) return;
        if (CompanionSession.Open(SessionDirectory) is { } session)
        {
            var saved = ReadSaved(out var readable);
            Configuration? record = null;
            try { record = saved is null ? null : JsonSerializer.Deserialize<Configuration>(saved); }
            catch (JsonException) { }
            if (!readable || (saved is not null && record is null))
            {
                // Unreadable settings can't be vouched for: review them as an empty record, granting nothing.
                _configuration = new Configuration { PairingId = "" };
                Current = State.ReviewRequired;
            }
            else
            {
                _configuration = record ?? new Configuration();
                Current = NeedsReview(_configuration, saved, session) ? State.ReviewRequired : State.Stopped;
            }
            _session = session;
            _saved = saved;
            _review = Guid.NewGuid();
        }
        Changed?.Invoke();
        if (Current == State.Stopped && _configuration.Enabled) _ = EnableAsync();
    }

    /// <summary>Saved access that the last run did not vouch for at a clean quit waits for review.</summary>
    internal static bool NeedsReview(Configuration record, byte[]? saved, CompanionSession session) =>
        (record.Enabled || record.PairingId is not null) && (saved is null || !session.CanRestore(saved, record.SessionId is not null));

    /// <summary>The review card's id, so a stale button can't answer a newer review.</summary>
    internal static Guid Review => _review;

    /// <summary>The permissions Resume would restore, as resource keys, in the order Settings shows them.</summary>
    internal static IReadOnlyList<string> SavedPermissions(Configuration saved)
    {
        if (string.IsNullOrEmpty(saved.PairingId)) return [];
        var keys = new List<string>();
        if (saved.ViewWorkspaces == true)
        {
            keys.Add("CompanionViewWorkspaces");
            if (saved.ControlWorkspaces == true) keys.Add("CompanionControlWorkspaces");
            if (saved.WorkspaceScope == WorkspaceScope.DeveloperAndOpenWorkspaces) keys.Add("CompanionScopeDeveloper");
        }
        if (saved.ShareGlobalChat == true) keys.Add("CompanionGlobalChat");
        return keys;
    }

    internal static IReadOnlyList<string> SavedPermissionKeys => Current == State.ReviewRequired ? SavedPermissions(_configuration) : [];

    /// <summary>The Task Access folders Resume would put back in the phone's reach (with Control Workspaces).</summary>
    internal static IReadOnlyList<string> SavedTaskPaths =>
        SavedPermissionKeys.Contains("CompanionControlWorkspaces") ? TaskAccess.Shared.Repositories.Select(item => item.Checkout).ToList() : [];

    /// <summary>The owner's answer to the review: Resume keeps the saved choices for the same phone and
    /// reconnects; Clear turns every permission and the connection off. Either is written as this session's.</summary>
    internal static bool ReviewAccess(Guid review, bool resume)
    {
        if (Current != State.ReviewRequired || review != _review || _session is null) return false;
        var next = _configuration;
        if (!resume || string.IsNullOrEmpty(next.PairingId)) next.Bind(null);
        if (!resume) next.Enabled = false;
        if (!StillSaved() || !Persist(next))
        {
            Release();
            Changed?.Invoke();
            return false;
        }
        Current = State.Stopped;
        Changed?.Invoke();
        if (next.Enabled) _ = EnableAsync();
        return true;
    }

    /// <summary>A clean quit (the last window closed, or Quit): vouches for the settings on disk, unless a
    /// save failed, the connection was mid-change, or something else rewrote them.</summary>
    internal static void WillTerminate()
    {
        var previous = Current;
        Current = State.Terminated;
        InvalidateAccess();
        if (_session is not { } session || _saved is not { } saved || Issue is Problem.Save or Problem.Revoke) return;
        var clean = previous switch
        {
            State.Paired => _configuration.PairingId == PairedId,
            State.Unpaired or State.Preparing or State.Inviting => true,
            State.Stopped => Issue != Problem.Start,
            _ => false,
        };
        // Keep the receipt locked until the process ends.
        if (clean && StillSaved()) session.Finish(saved);
    }

    private static void Release()
    {
        _session?.Dispose();
        _session = null;
        Current = State.Unavailable;
    }

    internal static async Task EnableAsync()
    {
        if (Current != State.Stopped || _session is null) return;
        if (!StillSaved())
        {
            // Something else rewrote the settings: stop rather than start with permissions nobody reviewed.
            Release();
            Changed?.Invoke();
            return;
        }
        _dispatcher ??= DispatcherQueue.GetForCurrentThread();
        Current = State.Starting;
        Issue = null;
        Changed?.Invoke();
        try
        {
            var (identity, transport) = await Task.Run(() =>
            {
                var loaded = IdentityStore.LoadOrCreate(IdentityPath);
                return (loaded, CompanionTransport.Start(loaded.Secret, Received));
            });
            if (Current != State.Starting)
            {
                transport.Dispose();
                return;
            }
            _identity = identity;
            _transport = transport;
            transport.SetPolicy(identity.Peer?.Id, false);
            _configuration.Bind(identity.Peer);
            _configuration.Enabled = true;
            Save();
            Current = identity.Peer is null ? State.Unpaired : State.Paired;
        }
        catch (Exception error)
        {
            LaunchLog.Write($"iPhone companion did not start: {error.GetType().Name}");
            if (Current != State.Starting) return;
            Current = State.Stopped;
            Issue = Problem.Start;
        }
        Changed?.Invoke();
    }

    /// <summary>Turn Off: forgets the paired phone and closes the connection.</summary>
    internal static async Task DisableAsync()
    {
        if (Current is not (State.Stopped or State.Unpaired or State.Preparing or State.Inviting or State.Paired)
            || (Current == State.Stopped && !_configuration.Enabled)) return;
        Current = State.Stopping;
        _configuration.Bind(null);
        Save();
        Changed?.Invoke();
        var transport = _transport;
        _transport = null;
        EndInvitation();
        try
        {
            await Task.Run(() =>
            {
                transport?.SetPolicy(null, false);
                IdentityStore.Forget(IdentityPath);
                transport?.Dispose();
            });
            _identity = null;
            _configuration.Enabled = false;
            Save();
            Issue = null;
        }
        catch (Exception)
        {
            Issue = Problem.Revoke;
        }
        if (Current != State.Stopping) return;
        Current = State.Stopped;
        Changed?.Invoke();
    }

    /// <summary>Pair an iPhone: a pairing code that enrolls one phone within five minutes.</summary>
    internal static async Task PairAsync()
    {
        if (Current != State.Unpaired || _transport is not { } transport) return;
        Current = State.Preparing;
        Issue = null;
        Changed?.Invoke();
        var hostName = Utf8Text.Bounded(Environment.MachineName.Trim(), 240);
        if (hostName.Length == 0) hostName = Localizer.Get("CompanionThisPC");
        var token = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(32));
        var code = await Task.Run(() =>
        {
            if (transport.Ticket() is not { } ticket) return null;
            var url = CompanionWire.PairingUrl(ticket, token, hostName);
            return CompanionTransport.Qr(url) is (var width, var dark) ? new Invitation(url, token, width, dark, DateTimeOffset.Now + InvitationLifetime) : null;
        });
        if (Current != State.Preparing || _transport != transport) return;
        if (code is null)
        {
            Current = State.Unpaired;
            Issue = Problem.Invitation;
            Changed?.Invoke();
            return;
        }
        _invitation = code;
        transport.SetPolicy(null, true);
        Current = State.Inviting;
        _expiry = _dispatcher?.CreateTimer();
        if (_expiry is not null)
        {
            _expiry.Interval = InvitationLifetime;
            _expiry.IsRepeating = false;
            _expiry.Tick += (_, _) => CancelPairing();
            _expiry.Start();
        }
        Changed?.Invoke();
    }

    internal static void CancelPairing()
    {
        if (Current != State.Inviting) return;
        EndInvitation();
        _transport?.SetPolicy(null, false);
        Current = State.Unpaired;
        Changed?.Invoke();
    }

    private static void EndInvitation()
    {
        _invitation = null;
        _expiry?.Stop();
        _expiry = null;
    }

    /// <summary>Remove Access: forgets the paired phone; it must pair again.</summary>
    internal static async Task RevokeAsync()
    {
        if (Current != State.Paired || _identity is not { } identity) return;
        var previous = identity.Peer;
        Current = State.Stopping;
        _configuration.Bind(null);
        Save();
        Changed?.Invoke();
        try
        {
            var replacement = new Identity { Secret = identity.Secret };
            await Task.Run(() => IdentityStore.Save(IdentityPath, replacement));
            _identity = replacement;
            // Disconnects the phone, which hears that it has no access: only once that is saved. No request of its is
            // answered meanwhile, since the state is no longer Paired.
            _transport?.SetPolicy(null, false);
            if (Current != State.Stopping) return;
            Current = State.Unpaired;
            Issue = null;
        }
        catch (Exception)
        {
            if (Current != State.Stopping) return;
            _configuration.Bind(previous);
            Current = State.Paired;
            Issue = Problem.Revoke;
        }
        Changed?.Invoke();
    }

    /// <summary>A request from the network thread: answered on the UI thread, where the chat and the windows live.</summary>
    private static void Received(ulong request, string peer, byte[] bytes)
    {
        var transport = _transport;
        var identity = _identity;
        var revision = _accessRevision;
        bool SameConnection() => transport == _transport && identity == _identity;
        bool SamePairing() => SameConnection() && IsPairedPeer(peer);
        byte[]? Rejection() => SameConnection() && revision == _accessRevision
            ? null : AccessChanged(bytes, SamePairing(), ShareGlobalChat, ViewWorkspaces);
        if (_dispatcher?.TryEnqueue(async () =>
            {
                if (Rejection() is { } rejection)
                {
                    transport?.Respond(request, rejection);
                    return;
                }
                // A push or live terminal stream stays open, written by its own loop.
                if (OpenStream(transport, request, peer, bytes)) return;
                byte[] answer;
                try { answer = await AnswerAsync(peer, bytes, SamePairing); }
                catch (Exception) { answer = Rejection() ?? CompanionWire.Failed(CompanionWire.Failure.Unavailable); }
                transport?.Respond(request, answer);
            }) != true)
            transport?.Respond(request, CompanionWire.Failed(CompanionWire.Failure.Unavailable));
    }

    // Unauthorized drops the pairing on the phone. Disabled clears its entire Global conversation, or its workspace list.
    internal static byte[] AccessChanged(byte[] bytes, bool samePairing, bool shareGlobalChat, bool viewWorkspaces)
    {
        if (!samePairing) return UnauthorizedAnswer;
        return CompanionWire.Decode(bytes) switch
        {
            CompanionWire.Request.Global => CompanionWire.Global(new GlobalChatResponse.Failure(shareGlobalChat ? GlobalChatIssue.Unavailable : GlobalChatIssue.Disabled)),
            CompanionWire.Request.Workspace => CompanionWire.WorkspaceAnswer(new WorkspaceResponse.Failure(viewWorkspaces ? WorkspaceIssue.Unavailable : WorkspaceIssue.Disabled)),
            _ => CompanionWire.Failed(CompanionWire.Failure.Unavailable),
        };
    }

    /// <summary>The phone's diff and its review actions run git, and workspace requests may run git or gh, so they are
    /// answered once that is done, off the UI thread; everything else at once.</summary>
    private static async Task<byte[]> AnswerAsync(string peer, byte[] bytes, Func<bool> samePairing)
    {
        var decoded = samePairing() ? CompanionWire.Decode(bytes) : null;
        if (decoded is CompanionWire.Request.Workspace { Value: var workspace })
        {
            var revision = _accessRevision;
            var access = revision.Token;
            CompanionGrant Granted() => revision == _accessRevision && samePairing() ? Grant : CompanionGrant.None;
            var response = await WorkspaceService.HandleAsync(workspace, Granted, access);
            return revision == _accessRevision && samePairing() ? CompanionWire.WorkspaceAnswer(response)
                : AccessChanged(bytes, samePairing(), ShareGlobalChat, ViewWorkspaces);
        }
        if (decoded is CompanionWire.Request.Global { Value: var global } && MainWindow.IsDiffRequest(global))
        {
            var revision = _accessRevision;
            bool Authorized() => revision == _accessRevision && samePairing() && ShareGlobalChat;
            if (!Authorized()) return CompanionWire.Global(new GlobalChatResponse.Failure(GlobalChatIssue.Disabled));
            var response = await MainWindow.HandleDiffAsync(global, Authorized, () => Authorized() && ControlWorkspaces);
            return Authorized() ? CompanionWire.Global(response) : AccessChanged(bytes, samePairing(), ShareGlobalChat, ViewWorkspaces);
        }
        return Answer(peer, bytes);
    }

    private static byte[] Answer(string peer, byte[] bytes)
    {
        if (Current is not (State.Unpaired or State.Preparing or State.Inviting or State.Paired) || _identity is not { } identity)
            return CompanionWire.Failed(CompanionWire.Failure.Unavailable);
        var request = CompanionWire.Decode(bytes);
        if (request is CompanionWire.Request.Pair pair)
        {
            if (CompanionWire.ValidDeviceName(pair.DeviceName) is not { } name) return CompanionWire.Failed(CompanionWire.Failure.InvalidRequest);
            if (identity.Peer?.Id == peer) return CompanionWire.Paired();
            if (identity.Peer is not null || Current != State.Inviting || _invitation is not { } invitation
                || invitation.Expires <= DateTimeOffset.Now || !CompanionWire.SameToken(invitation.Token, pair.Code))
                return CompanionWire.Failed(CompanionWire.Failure.Unauthorized);
            var replacement = new Identity { Secret = identity.Secret, Peer = new Peer { Id = peer, Name = name, EnrollmentId = Guid.NewGuid() } };
            try { IdentityStore.Save(IdentityPath, replacement); }
            catch (Exception) { return CompanionWire.Failed(CompanionWire.Failure.Storage); }
            _identity = replacement;
            _configuration.Bind(replacement.Peer);
            Save();
            EndInvitation();
            _transport?.SetPolicy(peer, false);
            Current = State.Paired;
            Changed?.Invoke();
            return CompanionWire.Paired();
        }
        if (!IsPairedPeer(peer)) return CompanionWire.Failed(CompanionWire.Failure.Unauthorized);
        var revision = _accessRevision;
        return request switch
        {
            null => CompanionWire.Failed(CompanionWire.Failure.InvalidRequest),
            CompanionWire.Request.Global global => CompanionWire.Global(ShareGlobalChat
                // Tasks change this PC's workspaces, so they follow Control Workspaces.
                ? MainWindow.GlobalChat.Handle(global.Value, () => revision == _accessRevision && ShareGlobalChat && ControlWorkspaces,
                    globalAccess: revision.Token)
                : new GlobalChatResponse.Failure(GlobalChatIssue.Disabled)),
            CompanionWire.Request.List => CompanionWire.Snapshot(ViewWorkspaces ? OpenWorkspaces() : null,
                ControlWorkspaces ? TaskAccess.Shared.Repositories : null, AwakeKeeper.Status),
            _ => CompanionWire.Failed(CompanionWire.Failure.Unavailable),
        };
    }

    /// <summary>The workspaces the phone's inbox lists, with each one's busiest agent.</summary>
    private static CompanionWire.OpenWorkspaces OpenWorkspaces()
    {
        var workspaces = MainWindow.GlobalAccess.Shared.Snapshot();
        var items = workspaces.Take(MaximumOpenWorkspaces).Select(workspace => new CompanionWire.OpenWorkspace(
            workspace.Id, workspace.Title, WorkspaceActivity(workspace.Surfaces.Select(surface => surface.Activity)))).ToList();
        return new CompanionWire.OpenWorkspaces(items, workspaces.Count > MaximumOpenWorkspaces);
    }

    /// <summary>A workspace's activity as the macOS sidebar ranks it: blocked, then working, then idle.</summary>
    internal static GlobalChatActivity? WorkspaceActivity(IEnumerable<GlobalChatActivity?> activities)
    {
        var all = activities.OfType<GlobalChatActivity>().ToList();
        if (all.Contains(GlobalChatActivity.Blocked)) return GlobalChatActivity.Blocked;
        if (all.Contains(GlobalChatActivity.Working)) return GlobalChatActivity.Working;
        return all.Count > 0 ? GlobalChatActivity.Idle : null;
    }

    private static string SessionDirectory => Path.Combine(Directory, "access");

    /// <summary>The settings file's bytes, or null when there is none; <paramref name="readable"/> is false
    /// when it exists but can't be read.</summary>
    private static byte[]? ReadSaved(out bool readable)
    {
        readable = true;
        try { return File.Exists(ConfigurationPath) ? File.ReadAllBytes(ConfigurationPath) : null; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            readable = false;
            return null;
        }
    }

    /// <summary>Whether the settings on disk are still the ones this session last read or wrote.</summary>
    private static bool StillSaved()
    {
        var current = ReadSaved(out var readable);
        return readable && (current is null ? _saved is null : _saved is not null && current.AsSpan().SequenceEqual(_saved));
    }

    /// <summary>Writes <paramref name="value"/> stamped with this session, flushed to disk before it replaces the old file.</summary>
    private static bool Persist(Configuration value)
    {
        if (_session is not { } session) return false;
        value.SessionId = session.Id;
        // Written grants are never null, so the next read can tell this file from one that predates them (Migrate).
        value.ViewWorkspaces ??= false;
        value.ControlWorkspaces ??= false;
        var bytes = JsonSerializer.SerializeToUtf8Bytes(value);
        try
        {
            System.IO.Directory.CreateDirectory(Directory);
            var staged = ConfigurationPath + ".new";
            using (var file = new FileStream(staged, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                file.Write(bytes);
                file.Flush(flushToDisk: true);
            }
            File.Move(staged, ConfigurationPath, overwrite: true);
            _saved = bytes;
            return true;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    private static void InvalidateAccess()
    {
        var previous = _accessRevision;
        _accessRevision = new();
        previous.Cancel();
        previous.Dispose();
    }

    private static void Save()
    {
        InvalidateAccess();
        if (_session is null) return;
        if (Persist(_configuration))
        {
            if (Issue == Problem.Save) Issue = null;
            return;
        }
        // The file may still hold the earlier grants: a quit now leaves no receipt, so the next launch reviews.
        _configuration.Bind(null);
        _configuration.PairingId = PairedId;
        Issue = Problem.Save;
    }

    /// <summary>The endpoint's secret key and the paired phone, encrypted for this Windows user
    /// with DPAPI (macOS keeps them in the keychain).</summary>
    internal static class IdentityStore
    {
        internal static Identity LoadOrCreate(string path)
        {
            if (File.Exists(path))
            {
                var identity = JsonSerializer.Deserialize<Identity>(Unprotect(File.ReadAllBytes(path)))
                    ?? throw new InvalidDataException("The iPhone identity is empty.");
                if (identity.Secret.Length != 32) throw new InvalidDataException("The iPhone identity is damaged.");
                return identity;
            }
            var created = new Identity { Secret = RandomNumberGenerator.GetBytes(32) };
            Save(path, created);
            return created;
        }

        internal static void Save(string path, Identity identity)
        {
            System.IO.Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            var staged = path + ".new";
            File.WriteAllBytes(staged, Protect(JsonSerializer.SerializeToUtf8Bytes(identity)));
            File.Move(staged, path, overwrite: true);
        }

        /// <summary>Keeps the key and forgets the phone (macOS revokePersistedDevice).</summary>
        internal static void Forget(string path)
        {
            if (!File.Exists(path)) return;
            var identity = LoadOrCreate(path);
            Save(path, new Identity { Secret = identity.Secret });
        }

        private static byte[] Protect(byte[] data) => Crypt(data, protect: true);

        private static byte[] Unprotect(byte[] data) => Crypt(data, protect: false);

        private static unsafe byte[] Crypt(byte[] data, bool protect)
        {
            fixed (byte* input = data)
            {
                var inBlob = new DataBlob { Size = (uint)data.Length, Data = (nint)input };
                var ok = protect
                    ? CryptProtectData(ref inBlob, null, 0, 0, 0, UiForbidden, out var outBlob)
                    : CryptUnprotectData(ref inBlob, 0, 0, 0, 0, UiForbidden, out outBlob);
                if (!ok) throw new CryptographicException(Marshal.GetLastPInvokeError());
                try { return new ReadOnlySpan<byte>((void*)outBlob.Data, checked((int)outBlob.Size)).ToArray(); }
                finally { LocalFree(outBlob.Data); }
            }
        }

        private const uint UiForbidden = 0x1;

        [StructLayout(LayoutKind.Sequential)]
        private struct DataBlob
        {
            public uint Size;
            public nint Data;
        }

        [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CryptProtectData(ref DataBlob dataIn, string? description, nint entropy, nint reserved, nint prompt, uint flags, out DataBlob dataOut);

        [DllImport("crypt32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CryptUnprotectData(ref DataBlob dataIn, nint description, nint entropy, nint reserved, nint prompt, uint flags, out DataBlob dataOut);

        [DllImport("kernel32.dll")]
        private static extern nint LocalFree(nint memory);
    }
}
