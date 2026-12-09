using Microsoft.UI.Input;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

/// <summary>The cursor a terminal shows for the shape its program asked for with OSC 22 (numbered by the core).</summary>
[TestClass]
public sealed class TerminalPointerTests
{
    [TestMethod]
    public void EachShapeTheCoreReportsHasAWindowsCursor()
    {
        Assert.AreEqual(InputSystemCursorShape.IBeam, TerminalView.CursorShape(0));
        Assert.AreEqual(InputSystemCursorShape.Arrow, TerminalView.CursorShape(1));
        Assert.AreEqual(InputSystemCursorShape.Hand, TerminalView.CursorShape(2));
        Assert.AreEqual(InputSystemCursorShape.SizeWestEast, TerminalView.CursorShape(9));
        Assert.AreEqual(InputSystemCursorShape.SizeNorthwestSoutheast, TerminalView.CursorShape(12));
        // A number a newer core adds falls back to the I-beam.
        Assert.AreEqual(InputSystemCursorShape.IBeam, TerminalView.CursorShape(99));
    }
}
