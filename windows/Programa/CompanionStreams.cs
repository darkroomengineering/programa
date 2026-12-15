namespace Programa;

/// <summary>The phone's long-lived streams, as macOS's MobileChatPush.swift and MobileChatLiveTerminal.swift: a
/// subscription pushes the inbox and the Global chat snapshot when they change, and a live terminal pushes one
/// terminal's screen while the phone watches it. One of each at a time: a new one ends the one before. Both loops run
/// on the UI thread, where the answers are built, and end when the phone leaves, loses access, or the owner stops
/// sharing.</summary>
internal static partial class Companion
{
    /// <summary>How often a subscription compares both topics with what it last sent. SHORTCUT: macOS hears of most
    /// changes from hooks within 150 ms and sweeps the rest every 5 s; Windows has no change hooks, so it sweeps both
    /// every second while a phone is subscribed. ceiling: up to a second of lag and two snapshots built per second
    /// while the phone app is open. upgrade: note changes where the workspaces and the chat change.</summary>
    private static readonly TimeSpan PushSweep = TimeSpan.FromSeconds(1);
    private static readonly TimeSpan LiveTerminalTick = TimeSpan.FromMilliseconds(200);
    private static readonly byte[] ListRequest = "{\"list\":{}}"u8.ToArray();
    private static readonly byte[] GlobalSnapshotRequest = "{\"global\":{\"_0\":{\"snapshot\":{}}}}"u8.ToArray();
    private static readonly byte[] UnauthorizedAnswer = CompanionWire.Failed(CompanionWire.Failure.Unauthorized);

    private static readonly CompanionWire.Topic[] Topics = [CompanionWire.Topic.List, CompanionWire.Topic.Global, CompanionWire.Topic.Workspaces];

    /// <summary>Whether a subscription carries <paramref name="topic"/> now: the workspaces with View Workspaces, the
    /// Global chat with its own grant, the inbox always.</summary>
    internal static bool Carries(CompanionWire.Topic topic, CompanionGrant grant) => topic switch
    {
        CompanionWire.Topic.Workspaces => grant.ViewWorkspaces,
        CompanionWire.Topic.Global => grant.GlobalChat,
        _ => true,
    };

    /// <summary>What a poll of <paramref name="topic"/> would answer right now.</summary>
    private static byte[] TopicAnswer(string peer, CompanionWire.Topic topic) => topic switch
    {
        CompanionWire.Topic.List => Answer(peer, ListRequest),
        CompanionWire.Topic.Global => Answer(peer, GlobalSnapshotRequest),
        _ => !IsPairedPeer(peer) ? UnauthorizedAnswer
            : CompanionWire.WorkspaceAnswer(ViewWorkspaces
                ? new WorkspaceResponse.Snapshot(WorkspaceService.Snapshot(Grant))
                : new WorkspaceResponse.Failure(WorkspaceIssue.Disabled)),
    };

    private static (CompanionTransport Transport, ulong Request, PushStream Stream)? _subscriber;
    private static ulong? _liveTerminal;

    private static bool IsPairedPeer(string peer) => Current == State.Paired && _identity?.Peer?.Id == peer;

    /// <summary>Starts the stream <paramref name="bytes"/> opens, from the paired phone; false for any other request.</summary>
    private static bool OpenStream(CompanionTransport? transport, ulong request, string peer, byte[] bytes)
    {
        var decoded = CompanionWire.Decode(bytes);
        if (decoded is not (CompanionWire.Request.Subscribe or CompanionWire.Request.LiveTerminal)) return false;
        if (transport is null || !IsPairedPeer(peer))
        {
            transport?.Respond(request, UnauthorizedAnswer);
            return true;
        }
        if (decoded is CompanionWire.Request.LiveTerminal live) _ = ServeLiveTerminalAsync(transport, request, peer, live.WorkspaceId, live.SurfaceId);
        else _ = ServeSubscriptionAsync(transport, request, peer);
        return true;
    }

    private static async Task ServeSubscriptionAsync(CompanionTransport transport, ulong request, string peer)
    {
        if (_subscriber is { } previous) previous.Transport.Finish(previous.Request);
        var stream = new PushStream();
        _subscriber = (transport, request, stream);
        var identity = _identity;
        try
        {
            while (_subscriber?.Stream == stream && _transport == transport && _identity == identity && IsPairedPeer(peer))
            {
                var grant = Grant;
                foreach (var topic in Topics)
                {
                    // A topic the owner turned off sends its Disabled answer once, so the phone clears what it showed.
                    if (!Carries(topic, grant) && !stream.HasSent(topic)) continue;
                    var answer = TopicAnswer(peer, topic);
                    if (answer.AsSpan().SequenceEqual(UnauthorizedAnswer)) return;
                    if (stream.Change(topic, answer) is not { } frame) continue;
                    switch (transport.Push(request, frame))
                    {
                        case CompanionTransport.PushResult.Gone: return;
                        case CompanionTransport.PushResult.Sent: stream.Sent(topic, answer, DateTimeOffset.UtcNow); break;
                    }
                }
                if (stream.Heartbeat(DateTimeOffset.UtcNow) is { } beat)
                {
                    if (transport.Push(request, beat) == CompanionTransport.PushResult.Gone) return;
                    stream.Beat(DateTimeOffset.UtcNow);
                }
                await Task.Delay(PushSweep);
            }
        }
        catch (Exception)
        {
            // A failed answer ends the stream; the phone falls back to polling.
        }
        finally
        {
            if (_subscriber?.Stream == stream)
            {
                _subscriber = null;
                transport.Finish(request);
            }
        }
    }

    private static async Task ServeLiveTerminalAsync(CompanionTransport transport, ulong request, string peer, Guid workspaceId, Guid? surfaceId)
    {
        if (_liveTerminal is { } previous) transport.Finish(previous);
        _liveTerminal = request;
        var identity = _identity;
        var stream = new LiveTerminalStream(surfaceId);
        try
        {
            while (_liveTerminal == request && _transport == transport && _identity == identity && IsPairedPeer(peer))
            {
                // Watching a terminal is reading a workspace, so it follows View Workspaces, not the Global chat.
                var frame = ViewWorkspaces
                    ? MainWindow.GlobalAccess.Shared.LiveScreen(workspaceId, stream.SurfaceId)
                    : new LiveTerminalFrame.End(LiveTerminalEnd.Unavailable);
                if (stream.Next(frame, DateTimeOffset.UtcNow) is { } shown)
                {
                    var result = transport.Push(request, CompanionWire.Encode(CompanionWire.Frame(shown)));
                    if (result == CompanionTransport.PushResult.Gone || shown is LiveTerminalFrame.End) return;
                    if (result == CompanionTransport.PushResult.Busy) stream.Dropped();
                }
                await Task.Delay(LiveTerminalTick);
            }
        }
        catch (Exception)
        {
            // A failed read ends the stream; the phone shows the terminal as gone.
        }
        finally
        {
            if (_liveTerminal == request) _liveTerminal = null;
            transport.Finish(request);
        }
    }

}

/// <summary>What one subscription has sent: a topic's frame goes out only when its answer differs from the last one
/// sent, and a heartbeat after 10 quiet seconds (MobileChatWire.heartbeatSeconds).</summary>
internal sealed class PushStream(Guid epoch)
{
    // Sequence counters restart per subscription, so a reconnect needs its own epoch.
    internal PushStream() : this(Guid.NewGuid()) { }
    internal static readonly TimeSpan HeartbeatInterval = TimeSpan.FromSeconds(10);

    private readonly Dictionary<CompanionWire.Topic, byte[]> _sent = [];
    private long _sequence;
    private DateTimeOffset? _lastWrite;

    /// <summary>The frame for <paramref name="answer"/>, or null when the phone already has it, or it is over the
    /// frame limit (the phone's fallback poll fails the same way).</summary>
    internal byte[]? Change(CompanionWire.Topic topic, byte[] answer)
    {
        if (_sent.TryGetValue(topic, out var sent) && sent.AsSpan().SequenceEqual(answer)) return null;
        var frame = CompanionWire.Push(epoch, _sequence + 1, topic, answer);
        return frame.Length <= CompanionWire.MaximumResponseBytes ? frame : null;
    }

    internal bool HasSent(CompanionWire.Topic topic) => _sent.ContainsKey(topic);

    internal void Sent(CompanionWire.Topic topic, byte[] answer, DateTimeOffset now)
    {
        _sent[topic] = answer;
        _sequence++;
        _lastWrite = now;
    }

    /// <summary>A heartbeat when nothing was written for 10 seconds, or at the start; null otherwise.</summary>
    internal byte[]? Heartbeat(DateTimeOffset now) =>
        _lastWrite is { } last && now - last < HeartbeatInterval ? null : CompanionWire.Push(epoch, _sequence, null, null);

    internal void Beat(DateTimeOffset now) => _lastWrite = now;
}

/// <summary>What one live terminal stream has sent, as macOS's serveLiveTerminal: a screen only when it changed, a
/// heartbeat every 5 quiet seconds, and an end that closes the stream. The terminal resolves once, so a focus change
/// on this PC never moves what the phone types into.</summary>
internal sealed class LiveTerminalStream(Guid? surfaceId)
{
    internal static readonly TimeSpan HeartbeatInterval = TimeSpan.FromSeconds(5);

    private LiveTerminalScreen? _last;
    private DateTimeOffset? _lastWrite;

    internal Guid? SurfaceId { get; private set; } = surfaceId;

    /// <summary>The frame to write for <paramref name="frame"/>, or null when there is nothing new to say.</summary>
    internal LiveTerminalFrame? Next(LiveTerminalFrame frame, DateTimeOffset now)
    {
        if (frame is LiveTerminalFrame.Screen screen)
        {
            SurfaceId = screen.Value.SurfaceId;
            if (screen.Value == _last)
            {
                if (_lastWrite is { } last && now - last < HeartbeatInterval) return null;
                _lastWrite = now;
                return new LiveTerminalFrame.Heartbeat();
            }
            _last = screen.Value;
        }
        _lastWrite = now;
        return frame;
    }

    /// <summary>The last screen did not reach the network, so the next tick sends it again.</summary>
    internal void Dropped() => _last = null;
}
