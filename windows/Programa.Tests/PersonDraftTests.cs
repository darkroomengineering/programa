using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class PersonDraftTests
{
    private static readonly DateTimeOffset Shown = new(2026, 12, 23, 9, 0, 0, TimeSpan.Zero);

    private static DateTimeOffset At(double seconds) => Shown.AddSeconds(seconds);

    [TestMethod]
    public void TextTypedAtThePromptHoldsThePhonesAnswer()
    {
        var draft = new PersonDraft();
        Assert.IsFalse(draft.HoldsAnswer(Shown, At(0)));
        draft.Typed(At(1));
        Assert.IsTrue(draft.HoldsAnswer(Shown, At(2)));
        // Moving around in the text keeps it going past a minute from the last letter.
        draft.Moved(At(50));
        Assert.IsTrue(draft.HoldsAnswer(Shown, At(100)));
        draft.Ended();
        Assert.IsFalse(draft.HoldsAnswer(Shown, At(101)));
    }

    [TestMethod]
    public void TextTypedBeforeThePromptDoesNotHoldIt()
    {
        var draft = new PersonDraft();
        draft.Typed(At(-5));
        Assert.IsTrue(draft.IsOpen(At(1)));
        Assert.IsFalse(draft.HoldsAnswer(Shown, At(1)));
        // Arrows move the menu; they add nothing to the text behind it.
        draft.Moved(At(2));
        Assert.IsFalse(draft.HoldsAnswer(Shown, At(3)));
        draft.Typed(At(4));
        Assert.IsTrue(draft.HoldsAnswer(Shown, At(5)));
    }

    [TestMethod]
    public void AnAbandonedDraftLapsesAfterAMinute()
    {
        var draft = new PersonDraft();
        draft.Typed(At(1));
        Assert.IsTrue(draft.IsOpen(At(60)));
        Assert.IsFalse(draft.IsOpen(At(61)));
        Assert.IsFalse(draft.HoldsAnswer(Shown, At(61)));
        // A key that adds no text does not start one.
        var moved = new PersonDraft();
        moved.Moved(At(1));
        Assert.IsFalse(moved.IsOpen(At(1)));
    }
}
