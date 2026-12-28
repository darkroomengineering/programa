namespace Programa;

/// <summary>What a person has typed in a terminal and not sent yet, from their keys here (never from what Programa or an
/// agent writes there). It lapses 60 seconds after their last key.</summary>
internal sealed class PersonDraft
{
    internal static readonly TimeSpan Lifetime = TimeSpan.FromSeconds(60);

    private bool _open;
    private DateTimeOffset _lastKey;
    private DateTimeOffset _lastTyped;

    /// <summary>Text went in.</summary>
    internal void Typed(DateTimeOffset now)
    {
        _open = true;
        _lastKey = _lastTyped = now;
    }

    /// <summary>A key that adds no text and sends nothing: an arrow, Backspace, Escape.</summary>
    internal void Moved(DateTimeOffset now) => _lastKey = now;

    /// <summary>Return, Ctrl+C or Ctrl+U: sent or cleared.</summary>
    internal void Ended() => _open = false;

    internal bool IsOpen(DateTimeOffset now) => _open && now - _lastKey < Lifetime;

    /// <summary>Whether the phone's answer to a prompt that came up at <paramref name="shownAt"/> must wait, as macOS's
    /// GlobalChatAnswerGate: Allow, Deny, a pick and the terminal's Allow (Enter) are keys, so they would land in what the
    /// person is typing at that prompt. Text typed before the prompt sits behind its menu and takes no keys.</summary>
    internal bool HoldsAnswer(DateTimeOffset shownAt, DateTimeOffset now) => IsOpen(now) && _lastTyped >= shownAt;
}
