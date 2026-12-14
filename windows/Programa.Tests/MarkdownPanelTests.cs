using System.Text;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Programa.Tests;

[TestClass]
public sealed class MarkdownPanelTests
{
    private static readonly MarkdownLabels Labels = new("Before", "After", "Too big", "File unavailable", "Moved or deleted");

    private static MarkdownDocumentModel Build(string markdown) => MarkdownPanel.BuildDocument(markdown, Labels);

    [TestMethod]
    public void GitHubFlavoredMarkdownParsesHeadingsTablesTaskListsAndImages()
    {
        var doc = Build("# Plan\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n- [x] done\n- [ ] todo\n\n![shot](images/shot.png)\n");

        var heading = doc.Blocks.OfType<MarkdownHeadingNode>().Single();
        Assert.AreEqual(1, heading.Level);
        Assert.AreEqual("Plan", heading.PlainText);

        var table = doc.Blocks.OfType<MarkdownTableNode>().Single();
        Assert.AreEqual(2, table.Rows.Count);
        Assert.IsTrue(table.Rows[0].IsHeader);
        Assert.AreEqual("a", table.Rows[0].Cells[0].PlainText);
        Assert.AreEqual("2", table.Rows[1].Cells[1].PlainText);

        var list = doc.Blocks.OfType<MarkdownListNode>().Single();
        Assert.IsFalse(list.IsOrdered);
        Assert.AreEqual(2, list.Items.Count);
        Assert.AreEqual(true, list.Items[0].IsChecked);
        Assert.AreEqual(false, list.Items[1].IsChecked);

        var image = doc.Blocks.OfType<MarkdownParagraphNode>()
            .SelectMany(paragraph => paragraph.Inlines)
            .OfType<MarkdownImageInline>()
            .Single();
        Assert.AreEqual("images/shot.png", image.Target);
        Assert.AreEqual("shot", image.Alt);
    }

    [TestMethod]
    public void MermaidFencesInAnyCaseParseSupportedDiagramsAndFallBackCleanly()
    {
        var flowDoc = Build("Intro\n\n```Mermaid\ngraph TD; A[Start]-->B{Check}\nB-->|yes|C(Done)\n```\n");
        Assert.IsTrue(flowDoc.HasMermaid);
        var flowBlock = flowDoc.Blocks.OfType<MarkdownMermaidNode>().Single();
        Assert.IsNotNull(flowBlock.Diagram);
        Assert.IsInstanceOfType<MermaidFlowchartDiagram>(flowBlock.Diagram);
        var flow = (MermaidFlowchartDiagram)flowBlock.Diagram;
        Assert.AreEqual("TD", flow.Direction);
        Assert.AreEqual(3, flow.Nodes.Count);
        Assert.AreEqual("Start", flow.Nodes[0].Label);
        Assert.AreEqual("diamond", flow.Nodes[1].Shape);
        Assert.AreEqual("rounded", flow.Nodes[2].Shape);
        Assert.AreEqual(2, flow.Edges.Count);
        Assert.AreEqual("yes", flow.Edges[1].Label);

        var seqDoc = Build("```mermaid\nsequenceDiagram\nparticipant U as User\nU->>App: Open\nApp-->>U: Ready\n```\n");
        Assert.IsTrue(seqDoc.HasMermaid);
        var seqBlock = seqDoc.Blocks.OfType<MarkdownMermaidNode>().Single();
        Assert.IsNotNull(seqBlock.Diagram);
        Assert.IsInstanceOfType<MermaidSequenceDiagram>(seqBlock.Diagram);
        var seq = (MermaidSequenceDiagram)seqBlock.Diagram;
        Assert.AreEqual(2, seq.Participants.Count);
        Assert.AreEqual("User", seq.Participants[0]);
        Assert.AreEqual("App", seq.Participants[1]);
        Assert.AreEqual(2, seq.Messages.Count);
        Assert.IsFalse(seq.Messages[0].Dashed);
        Assert.IsTrue(seq.Messages[1].Dashed);
        Assert.AreEqual("Ready", seq.Messages[1].Label);

        var unsupported = Build("```mermaid\npie\n\"A\" : 50\n\"B\" : 50\n```\n");
        Assert.IsTrue(unsupported.HasMermaid);
        Assert.IsNull(unsupported.Blocks.OfType<MarkdownMermaidNode>().Single().Diagram);

        var code = Build("```js\nconst a = 1;\n```\n");
        Assert.IsFalse(code.HasMermaid);
        var codeBlock = code.Blocks.OfType<MarkdownCodeNode>().Single();
        Assert.AreEqual("js", codeBlock.Language);
        Assert.AreEqual("const a = 1;", codeBlock.Code.Trim());
        Assert.IsFalse(Build("Just `mermaid` text.").HasMermaid);
    }

    [TestMethod]
    public void CompareBlocksTakeTheirSidesFromLabelsThenOrder()
    {
        var labeled = Build(":::compare\n```swift after\nlet a = 2\n```\nignored text\n```swift before\nlet a = 1\n```\n:::\n");
        var node = labeled.Blocks.OfType<MarkdownCompareNode>().Single();
        Assert.AreEqual("Before", node.BeforeLabel);
        Assert.AreEqual("After", node.AfterLabel);
        Assert.AreEqual("swift", node.Compare.Language);
        Assert.AreEqual("let a = 1", node.Compare.Before);
        Assert.AreEqual("let a = 2", node.Compare.After);
        Assert.IsFalse(labeled.PlainText.Contains("ignored text", StringComparison.Ordinal));

        var ordered = Build(":::Compare\n```\n<old>\n```\n```py\nnew\n```\n:::\n");
        var orderedNode = ordered.Blocks.OfType<MarkdownCompareNode>().Single();
        Assert.AreEqual("py", orderedNode.Compare.Language);
        Assert.AreEqual("<old>", orderedNode.Compare.Before);
        Assert.AreEqual("new", orderedNode.Compare.After);
    }

    [TestMethod]
    public void MalformedCompareBlocksRenderAsOrdinaryMarkdown()
    {
        var unclosed = Build(":::compare\n```a\n1\n```\n```b\n2\n```\n");
        Assert.AreEqual(0, unclosed.Blocks.OfType<MarkdownCompareNode>().Count());
        Assert.IsTrue(unclosed.Blocks.OfType<MarkdownCodeNode>().Any(block => block.Language == "a"));

        var three = Build(":::compare\n```a\n1\n```\n```a\n2\n```\n```a\n3\n```\n:::\n");
        Assert.AreEqual(0, three.Blocks.OfType<MarkdownCompareNode>().Count());

        // Mermaid inside a compare block is code to compare, not a diagram.
        var mermaidCompare = Build(":::compare\n```mermaid\ngraph TD; A-->B\n```\n```mermaid\ngraph TD; A-->C\n```\n:::\n");
        Assert.IsFalse(mermaidCompare.HasMermaid);
        Assert.AreEqual(1, mermaidCompare.Blocks.OfType<MarkdownCompareNode>().Count());
    }

    [TestMethod]
    public void GitHubAlertsBecomeCallouts()
    {
        var doc = Build("> [!WARNING]\n> Mind the *gap*\n");
        var alert = doc.Blocks.OfType<MarkdownAlertNode>().Single();
        Assert.AreEqual("WARNING", alert.Kind);
        var paragraph = alert.Children.OfType<MarkdownParagraphNode>().Single();
        Assert.AreEqual("Mind the gap", paragraph.PlainText);
        var italic = paragraph.Inlines.OfType<MarkdownEmphasisInline>().Single();
        Assert.IsTrue(italic.IsItalic);
        Assert.AreEqual("gap", italic.Children.OfType<MarkdownTextInline>().Single().Text);
    }

    [TestMethod]
    public void ResolveLinkResolvesRelativeFilesAndRejectsUnsafeSchemes()
    {
        var file = @"C:\repo\my docs\plan.md";

        var parent = MarkdownPanel.ResolveLink(file, "../README.md#usage");
        Assert.IsNotNull(parent);
        Assert.IsTrue(parent.IsFile);
        Assert.AreEqual(@"C:\repo\README.md", parent.LocalPath);

        var nested = MarkdownPanel.ResolveLink(file, "sub%20dir/a.md");
        Assert.IsNotNull(nested);
        Assert.IsTrue(nested.IsFile);
        Assert.AreEqual(@"C:\repo\my docs\sub dir\a.md", nested.LocalPath);

        var web = MarkdownPanel.ResolveLink(file, "https://example.com/a.md");
        Assert.IsNotNull(web);
        Assert.AreEqual("https", web.Scheme);
        Assert.AreEqual("https://example.com/a.md", web.AbsoluteUri);

        var mail = MarkdownPanel.ResolveLink(file, "mailto:hi@example.com");
        Assert.IsNotNull(mail);
        Assert.AreEqual("mailto", mail.Scheme);

        Assert.IsNull(MarkdownPanel.ResolveLink(file, "javascript:alert(1)"));
        Assert.IsNull(MarkdownPanel.ResolveLink(file, "data:text/html,hi"));
        Assert.IsNull(MarkdownPanel.ResolveLink(file, "about:blank"));
        Assert.IsNull(MarkdownPanel.ResolveLink(file, "#anchor-only"));
    }

    [TestMethod]
    public void FilesReadAsMacOSReadsThem()
    {
        var folder = Directory.CreateTempSubdirectory("programa-markdown-").FullName;
        try
        {
            string Write(string name, byte[] bytes) { var path = Path.Combine(folder, name); File.WriteAllBytes(path, bytes); return path; }

            // A cut inside "é" (C3 A9) drops the partial character instead of falling back to Latin-1.
            var cut = MarkdownPanel.Read(Write("cut.md", Encoding.UTF8.GetBytes("abcé")), maxBytes: 4);
            Assert.AreEqual(("abc", true), cut);
            Assert.AreEqual(("caf" + (char)0xE9, false), MarkdownPanel.Read(Write("latin.md", [0x63, 0x61, 0x66, 0xE9])));
            Assert.AreEqual(("# Title", false), MarkdownPanel.Read(Write("bom.md", [0xEF, 0xBB, 0xBF, .. Encoding.UTF8.GetBytes("# Title")])));
            Assert.AreEqual(("# 見出し", false), MarkdownPanel.Read(Write("utf16.md", [0xFF, 0xFE, .. Encoding.Unicode.GetBytes("# 見出し")])));
            Assert.IsNull(MarkdownPanel.Read(Path.Combine(folder, "missing.md")));
        }
        finally { Directory.Delete(folder, recursive: true); }
    }

    [TestMethod]
    public void LoadDocumentReportsTruncationAndUnavailableFiles()
    {
        var folder = Directory.CreateTempSubdirectory("programa-markdown-").FullName;
        try
        {
            var path = Path.Combine(folder, "big.md");
            File.WriteAllText(path, "# Big\n" + new string('x', MarkdownPanel.MaxDisplayBytes));
            var big = MarkdownPanel.LoadDocument(path, Labels);
            Assert.AreEqual(path, big.FilePath);
            Assert.IsFalse(big.IsUnavailable);
            Assert.IsTrue(big.IsTruncated);
            StringAssert.Contains(big.PlainText, "Too big");
            Assert.AreEqual("Big", big.Blocks.OfType<MarkdownHeadingNode>().Single().PlainText);

            File.Delete(path);
            var gone = MarkdownPanel.LoadDocument(path, Labels);
            Assert.AreEqual(path, gone.FilePath);
            Assert.IsTrue(gone.IsUnavailable);
            Assert.AreEqual(0, gone.Blocks.Count);
            StringAssert.Contains(gone.PlainText, "File unavailable");
            StringAssert.Contains(gone.PlainText, "Moved or deleted");
            StringAssert.Contains(gone.PlainText, path);
        }
        finally { Directory.Delete(folder, recursive: true); }
    }

    [TestMethod]
    public void FindMatchesFindsCaseInsensitiveOccurrencesAcrossBlocks()
    {
        var doc = Build("# Plan Overview\n\nThis plan has two plan items.\n\n```\nPLAN_MODE=1\n```\n");
        var matches = MarkdownPanel.FindMatches(doc, "plan");
        Assert.AreEqual(4, matches.Count);
        Assert.AreEqual(0, matches[0].BlockIndex);
        Assert.AreEqual(1, matches[1].BlockIndex);
        Assert.AreEqual(1, matches[2].BlockIndex);
        Assert.AreEqual(2, matches[3].BlockIndex);
        Assert.AreEqual(0, MarkdownPanel.FindMatches(doc, string.Empty).Count);
        Assert.AreEqual(0, MarkdownPanel.FindMatches(doc, "nonexistent").Count);
    }
}
