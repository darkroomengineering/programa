using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;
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
    internal enum State { Stopped, Starting, Unpaired, Preparing, Inviting, Paired, Stopping }

    internal enum Problem { Start, Invitation, Revoke, Save }

    internal sealed record Invitation(string Url, string Token, int Width, bool[] Dark, DateTimeOffset Expires);

    internal sealed class Configuration
    {
        public bool Enabled { get; set; }
        public bool? ShareOpenWorkspaces { get; set; }
        public bool? ShareGlobalChat { get; set; }
        public bool? ShareTerminalControl { get; set; }
        public bool? ShareTaskRepositories { get; set; }
        public string? PairingId { get; set; }

        internal void Bind(Peer? peer, bool hasRepositories)
        {
            if (peer is { EnrollmentId: null } && PairingId is null && ShareTaskRepositories is null)
            {
                // On Windows, the paired phone's repository list follows its terminal control permission.
                ShareTaskRepositories = ShareGlobalChat == true && ShareTerminalControl == true && hasRepositories;
            }
            else if (peer is null || peer.PairingId != PairingId)
            {
                ShareOpenWorkspaces = ShareGlobalChat = ShareTerminalControl = ShareTaskRepositories = false;
            }
            if (!hasRepositories) ShareTaskRepositories = false;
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

    internal static State Current { get; private set; } = State.Stopped;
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

    internal static bool ShareOpenWorkspaces
    {
        get => _configuration.ShareOpenWorkspaces == true && HasPairedPhone;
        set
        {
            if (!HasPairedPhone) return;
            _configuration.ShareOpenWorkspaces = value;
            Save();
            Changed?.Invoke();
        }
    }

    internal static bool ShareGlobalChat
    {
        get => _configuration.ShareGlobalChat == true && HasPairedPhone;
        set
        {
            if (!HasPairedPhone) return;
            if (!value || !ShareGlobalChat) _configuration.ShareTerminalControl = false;
            _configuration.ShareGlobalChat = value;
            Save();
            Changed?.Invoke();
        }
    }

    internal static bool ShareTerminalControl
    {
        get => _configuration.ShareTerminalControl == true && ShareGlobalChat;
        set
        {
            if (!ShareGlobalChat) return;
            _configuration.ShareTerminalControl = value;
            Save();
            Changed?.Invoke();
        }
    }

    internal static bool ShareTaskRepositories
    {
        get => HasPairedPhone && _configuration.ShareTaskRepositories == true && TaskAccess.Shared.Repositories.Count > 0;
        set
        {
            if (!HasPairedPhone || (value && TaskAccess.Shared.Repositories.Count == 0)) return;
            _configuration.ShareTaskRepositories = value;
            Save();
            Changed?.Invoke();
        }
    }

    private static void RepositoriesChanged()
    {
        if (TaskAccess.Shared.Repositories.Count == 0 && _configuration.ShareTaskRepositories == true)
        {
            _configuration.ShareTaskRepositories = false;
            Save();
        }
        Changed?.Invoke();
    }

    /// <summary>At launch: reads the settings and starts the connection when it was on.</summary>
    internal static void ResumeIfEnabled(DispatcherQueue dispatcher)
    {
        _dispatcher = dispatcher;
        _configuration = Load() ?? new Configuration();
        TaskAccess.Shared.Changed += RepositoriesChanged;
        TaskAccess.Shared.Removed += () =>
        {
            if (ShareTaskRepositories) InvalidateAccess();
        };
        if (_configuration.Enabled) _ = EnableAsync();
    }

    internal static async Task EnableAsync()
    {
        if (Current != State.Stopped) return;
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
            _identity = identity;
            _transport = transport;
            transport.SetPolicy(identity.Peer?.Id, false);
            _configuration.Bind(identity.Peer, TaskAccess.Shared.Repositories.Count > 0);
            _configuration.Enabled = true;
            Save();
            Current = identity.Peer is null ? State.Unpaired : State.Paired;
        }
        catch (Exception error)
        {
            LaunchLog.Write($"iPhone companion did not start: {error.GetType().Name}");
            Current = State.Stopped;
            Issue = Problem.Start;
        }
        Changed?.Invoke();
    }

    /// <summary>Turn Off: forgets the paired phone and closes the connection.</summary>
    internal static async Task DisableAsync()
    {
        if (Current is State.Starting or State.Stopping || (Current == State.Stopped && !_configuration.Enabled)) return;
        Current = State.Stopping;
        _configuration.Bind(null, hasRepositories: false);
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
        _configuration.Bind(null, hasRepositories: false);
        Save();
        Changed?.Invoke();
        _transport?.SetPolicy(null, false);
        try
        {
            var replacement = new Identity { Secret = identity.Secret };
            await Task.Run(() => IdentityStore.Save(IdentityPath, replacement));
            _identity = replacement;
            Current = State.Unpaired;
            Issue = null;
        }
        catch (Exception)
        {
            _transport?.SetPolicy(previous?.Id, false);
            _configuration.Bind(previous, TaskAccess.Shared.Repositories.Count > 0);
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
            ? null : AccessChanged(bytes, SamePairing(), ShareGlobalChat);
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

    // Unauthorized drops the pairing on the phone. Disabled clears its entire Global conversation.
    internal static byte[] AccessChanged(byte[] bytes, bool samePairing, bool shareGlobalChat)
    {
        if (!samePairing) return UnauthorizedAnswer;
        return CompanionWire.Decode(bytes) is CompanionWire.Request.Global
            ? CompanionWire.Global(new GlobalChatResponse.Failure(shareGlobalChat ? GlobalChatIssue.Unavailable : GlobalChatIssue.Disabled))
            : CompanionWire.Failed(CompanionWire.Failure.Unavailable);
    }

    /// <summary>The phone's diff and its review actions run git, so they are answered once it is done, off the UI
    /// thread; everything else at once.</summary>
    private static async Task<byte[]> AnswerAsync(string peer, byte[] bytes, Func<bool> samePairing)
    {
        if (samePairing() && CompanionWire.Decode(bytes) is CompanionWire.Request.Global { Value: var global }
            && MainWindow.IsDiffRequest(global))
        {
            var revision = _accessRevision;
            bool Authorized() => revision == _accessRevision && samePairing() && ShareGlobalChat;
            if (!Authorized()) return CompanionWire.Global(new GlobalChatResponse.Failure(GlobalChatIssue.Disabled));
            var response = await MainWindow.HandleDiffAsync(global, Authorized, () => Authorized() && ShareTerminalControl);
            return Authorized() ? CompanionWire.Global(response) : AccessChanged(bytes, samePairing(), ShareGlobalChat);
        }
        return Answer(peer, bytes);
    }

    private static byte[] Answer(string peer, byte[] bytes)
    {
        if (Current is State.Stopped or State.Stopping or State.Starting || _identity is not { } identity) return CompanionWire.Failed(CompanionWire.Failure.Unavailable);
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
            _configuration.Bind(replacement.Peer, TaskAccess.Shared.Repositories.Count > 0);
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
                ? MainWindow.GlobalChat.Handle(global.Value, () => revision == _accessRevision && ShareGlobalChat && ShareTaskRepositories,
                    globalAccess: revision.Token)
                : new GlobalChatResponse.Failure(GlobalChatIssue.Disabled)),
            CompanionWire.Request.List => CompanionWire.Snapshot(ShareOpenWorkspaces ? OpenWorkspaces() : null,
                ShareTaskRepositories ? TaskAccess.Shared.Repositories : null),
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

    private static Configuration? Load()
    {
        try { return File.Exists(ConfigurationPath) ? JsonSerializer.Deserialize<Configuration>(File.ReadAllBytes(ConfigurationPath)) : null; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { return null; }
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
        try
        {
            System.IO.Directory.CreateDirectory(Directory);
            var staged = ConfigurationPath + ".new";
            File.WriteAllBytes(staged, JsonSerializer.SerializeToUtf8Bytes(_configuration));
            File.Move(staged, ConfigurationPath, overwrite: true);
            if (Issue == Problem.Save) Issue = null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            _configuration.Bind(null, hasRepositories: false);
            _configuration.PairingId = PairedId;
            Issue = Problem.Save;
        }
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
