namespace Programa;

/// <summary>What a person has typed in a terminal and not sent yet, from their keys here (never from what Programa or an
/// agent writes there). It lapses 60 seconds after their last key.</summary>
internal sealed class PersonDraft
{
    internal static readonly TimeSpan Lifetime = TimeSpan.FromSeconds(60);

    private bool _open;
    private DateTimeOffset _lastKey;
    private DateTimeOffset _lastTyped;
    private DateTimeOffset? _leftPrompt;

    /// <summary>Text went in.</summary>
    internal void Typed(DateTimeOffset now)
    {
        _open = true;
        _lastKey = _lastTyped = now;
    }

    /// <summary>A key that adds no text and sends nothing: an arrow, Backspace.</summary>
    internal void Moved(DateTimeOffset now) => _lastKey = now;

    /// <summary>Ctrl+U: cleared.</summary>
    internal void Ended() => _open = false;

    /// <summary>Return or Ctrl+C: sent, which also answers a prompt that shows.</summary>
    internal void Sent(DateTimeOffset now)
    {
        _open = false;
        _leftPrompt = now;
    }

    /// <summary>Escape: declines a prompt that shows, and clears no text.</summary>
    internal void Dismissed(DateTimeOffset now)
    {
        _lastKey = now;
        _leftPrompt = now;
    }

    internal bool IsOpen(DateTimeOffset now) => _open && now - _lastKey < Lifetime;

    /// <summary>Whether the phone's answer to a prompt that came up at <paramref name="shownAt"/> must wait, as macOS's
    /// GlobalChatAnswerGate: Allow, Deny, a pick and the terminal's Allow (Enter) are keys, so they would land in what the
    /// person is typing at that prompt. Text typed before the prompt sits behind its menu and takes no keys.</summary>
    internal bool HoldsAnswer(DateTimeOffset shownAt, DateTimeOffset now) => IsOpen(now) && _lastTyped >= shownAt;

    /// <summary>Whether the person answered or declined the prompt that came up at <paramref name="shownAt"/> here. The agent
    /// says so only at its next report, and until then the phone's answer would go to whatever runs now.</summary>
    internal bool ClosedPrompt(DateTimeOffset shownAt) => _leftPrompt >= shownAt;

    /// <summary>Whether the same prompt reported again is still the one from <paramref name="shownAt"/>, because the person is
    /// typing at it: as a new prompt it would count that text as typed before it, and take the phone's answer.</summary>
    internal bool KeepsPrompt(DateTimeOffset shownAt, DateTimeOffset now) => HoldsAnswer(shownAt, now) && !ClosedPrompt(shownAt);
}
