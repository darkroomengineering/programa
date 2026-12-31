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
    public void AnAgentReportingTheSamePromptAgainKeepsTheHold()
    {
        var draft = new PersonDraft();
        draft.Typed(At(1));
        Assert.IsTrue(draft.KeepsPrompt(Shown, At(2)), "the first key is still in the menu");
        Assert.IsTrue(draft.HoldsAnswer(Shown, At(2)));
        // Cleared with Ctrl+U: the prompt takes an answer again, and a repeat is a new report.
        draft.Ended();
        Assert.IsFalse(draft.HoldsAnswer(Shown, At(3)));
        Assert.IsFalse(draft.ClosedPrompt(Shown));
        Assert.IsFalse(draft.KeepsPrompt(Shown, At(3)));
        // Text behind the menu does not tie a repeat to the first report.
        var before = new PersonDraft();
        before.Typed(At(-1));
        Assert.IsFalse(before.KeepsPrompt(Shown, At(1)));
    }

    [TestMethod]
    public void ReturnAndEscapeCloseThePromptTheyWerePressedAt()
    {
        var sent = new PersonDraft();
        sent.Sent(At(-1));
        Assert.IsFalse(sent.ClosedPrompt(Shown), "the Return that started the turn came before the prompt");
        sent.Typed(At(1));
        sent.Sent(At(2));
        Assert.IsFalse(sent.IsOpen(At(3)));
        Assert.IsTrue(sent.ClosedPrompt(Shown));
        Assert.IsFalse(sent.KeepsPrompt(Shown, At(3)));
        Assert.IsFalse(sent.ClosedPrompt(At(4)), "the next prompt is open");

        var dismissed = new PersonDraft();
        dismissed.Typed(At(1));
        dismissed.Dismissed(At(2));
        Assert.IsTrue(dismissed.ClosedPrompt(Shown));
        Assert.IsFalse(dismissed.KeepsPrompt(Shown, At(3)));
        // Escape clears no text, so other typing in this terminal still waits for it.
        Assert.IsTrue(dismissed.IsOpen(At(3)));
        Assert.IsFalse(dismissed.HoldsAnswer(At(4), At(5)));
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
