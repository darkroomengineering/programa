import XCTest
import AppKit

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class MarkdownFindRegressionTests: XCTestCase {
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate(), Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(predicate(), "Find must update after debounce or a watched file replacement")
    }

    func testFindUsesDisplayedTextAndUTF16RangesAndWrapsIndividualHits() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        try "😀 **joined** phrase and joined *phrase*. [Visible](https://hidden.invalid/private)".write(to: url, atomically: true, encoding: .utf8)
        let panel = MarkdownPanel(workspaceId: UUID(), filePath: url.path)
        defer { panel.close(); try? FileManager.default.removeItem(at: url) }
        panel.startFind()
        let state = try XCTUnwrap(panel.searchState)
        state.needle = "joined phrase"
        try await waitUntil { state.matches.count == 2 }
        let first = try XCTUnwrap(state.selectedRange)
        XCTAssertEqual((state.searchText as NSString).substring(with: first), "joined phrase")
        XCTAssertEqual(first, (state.searchText as NSString).range(of: "joined phrase"))
        panel.findNext()
        let second = try XCTUnwrap(state.selectedRange)
        XCTAssertGreaterThan(second.location, first.location)
        XCTAssertEqual((state.searchText as NSString).substring(with: second), "joined phrase")
        panel.findNext()
        XCTAssertEqual(state.selectedRange, first)
        panel.findPrevious()
        XCTAssertEqual(state.selectedRange, second)
        state.needle = "hidden.invalid"
        try await waitUntil { state.matches.isEmpty }
        XCTAssertNil(state.selectedRange, "Link destinations are not displayed search text")
    }

    func testAtomicFileReplacementRefreshesFindAndCloseDiscardsSearch() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        try "original needle".write(to: url, atomically: true, encoding: .utf8)
        let panel = MarkdownPanel(workspaceId: UUID(), filePath: url.path)
        defer { panel.close(); try? FileManager.default.removeItem(at: url) }
        panel.startFind()
        let state = try XCTUnwrap(panel.searchState)
        state.needle = "needle"
        try await waitUntil { state.matches.count == 1 }
        try "replacement needle and needle".write(to: url, atomically: true, encoding: .utf8)
        try await waitUntil { state.searchText.contains("replacement") && state.matches.count == 2 }
        panel.close()
        XCTAssertNil(panel.searchState)
        XCTAssertTrue(state.matches.isEmpty)
        XCTAssertTrue(state.searchText.isEmpty)
        XCTAssertNil(state.selectedRange)
        panel.startFind()
        XCTAssertNil(panel.searchState, "A closed panel must not recreate search subscriptions")
    }

    func testNativeFindRevealsOffscreenMatchAndSelectsSeparateHitsInOneParagraph() throws {
        let view = MarkdownSearchTextView(frame: .zero)
        let text = String(repeating: "Filler paragraph.\n", count: 150) + "😀 needle and needle"
        let source = text as NSString
        let first = source.range(of: "needle")
        let second = source.range(of: "needle", options: .backwards)
        view.update(text: text, selectedRange: first)
        view.frame = NSRect(x: 0, y: 0, width: 360, height: 180)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.textView.selectedRange(), first)
        let manager = try XCTUnwrap(view.textView.layoutManager)
        let container = try XCTUnwrap(view.textView.textContainer)
        let glyphs = manager.glyphRange(forCharacterRange: first, actualCharacterRange: nil)
        let bounds = manager.boundingRect(forGlyphRange: glyphs, in: container)
            .offsetBy(dx: view.textView.textContainerOrigin.x, dy: view.textView.textContainerOrigin.y)
        XCTAssertGreaterThan(bounds.minY, view.contentSize.height, "The fixture must place the hit below the initial viewport")
        XCTAssertTrue(view.documentVisibleRect.intersects(bounds), "Find must scroll its selected hit into view")
        view.update(text: text, selectedRange: second)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.textView.selectedRange(), second)
        XCTAssertNotEqual(first, second)
        view.update(text: text, selectedRange: nil)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.textView.selectedRange().length, 0)
    }
}

final class SidebarMarkdownRendererTests: XCTestCase {
    func testRenderWorkspaceDescriptionPreservesLineBreaks() throws {
        let rendered = try XCTUnwrap(
            SidebarMarkdownRenderer.renderWorkspaceDescription("First line\nSecond line")
        )

        XCTAssertEqual(String(rendered.characters), "First line\nSecond line")
    }

    func testRenderWorkspaceDescriptionPreservesInlineMarkdownAttributes() throws {
        let rendered = try XCTUnwrap(
            SidebarMarkdownRenderer.renderWorkspaceDescription("**Bold**\n[Link](https://example.com)")
        )

        XCTAssertEqual(String(rendered.characters), "Bold\nLink")
        XCTAssertTrue(rendered.runs.contains { $0.inlinePresentationIntent != nil })
        XCTAssertTrue(
            rendered.runs.contains { $0.link == URL(string: "https://example.com") }
        )
    }
}

final class MermaidDiagramParserTests: XCTestCase {
    func testFlowchartParsesNodesEdgesAndDirectionWithoutScriptExecution() throws {
        let source = """
        graph TD
        A[Start] --> B{Decide}
        B -->|Yes| C(Done)
        """
        let diagram = try XCTUnwrap(MermaidDiagramParser.parse(source))
        guard case .flowchart(let chart) = diagram else {
            return XCTFail("Expected flowchart diagram")
        }
        XCTAssertEqual(chart.direction, .topDown)
        XCTAssertEqual(chart.nodes.map(\.id), ["A", "B", "C"])
        XCTAssertEqual(chart.nodes.map(\.label), ["Start", "Decide", "Done"])
        XCTAssertEqual(chart.edges.count, 2)
        XCTAssertEqual(chart.edges[1].label, "Yes")
    }

    func testSequenceDiagramParsesParticipantsAndMessages() throws {
        let source = """
        sequenceDiagram
        participant Client as App
        Client->>Server: Request
        Server-->>Client: Response
        """
        let diagram = try XCTUnwrap(MermaidDiagramParser.parse(source))
        guard case .sequence(let sequence) = diagram else {
            return XCTFail("Expected sequence diagram")
        }
        XCTAssertEqual(sequence.participants.map(\.label), ["App", "Server"])
        XCTAssertEqual(sequence.messages.count, 2)
        XCTAssertTrue(sequence.messages[1].isDashed)
    }

    func testUnsupportedDiagramReturnsNilForFallbackCodeRendering() {
        XCTAssertNil(MermaidDiagramParser.parse("gantt\ntitle Roadmap"))
    }
}

final class MarkdownAlertFenceTests: XCTestCase {
    private func assertLiteralMarkdown(_ source: String, file: StaticString = #filePath, line: UInt = #line) {
        let segments = MarkdownAlertParser.segments(from: source)
        XCTAssertEqual(segments.count, 1, file: file, line: line)
        guard let first = segments.first, case .markdown(let text) = first else {
            return XCTFail("Code examples must not become alerts or compare widgets", file: file, line: line)
        }
        XCTAssertEqual(text, source, file: file, line: line)
    }

    func testAlertAndCompareMarkersInsideBacktickAndTildeFencesRemainLiteral() {
        for fence in ["```", "~~~"] {
            assertLiteralMarkdown("\(fence)markdown\n> [!NOTE]\n> literal example\n:::compare\n::: \n\(fence)")
        }
    }

    func testShorterFenceCannotEndLongerCodeExample() {
        for (outer, inner) in [("````", "```"), ("~~~~", "~~~")] {
            assertLiteralMarkdown("\(outer)markdown\n\(inner)\n> [!WARNING]\n> still code\n:::compare\n:::\n\(outer)")
        }
    }

    func testUnclosedFenceProtectsMarkersThroughEndOfDocument() {
        for fence in ["```", "~~~", "````"] {
            assertLiteralMarkdown("\(fence)markdown\n> [!TIP]\n> unfinished example\n:::compare\n:::")
        }
    }

    func testOutsideAlertAndTripleBacktickCompareKeepTypedBodies() {
        let source = "> [!NOTE]\n> Real notice\n:::compare\n```swift before\nlet old = 1\n```\n```swift after\nlet new = 2\n```\n:::"
        let segments = MarkdownAlertParser.segments(from: source)
        XCTAssertEqual(segments.count, 2)
        guard segments.count == 2,
              case .alert(let kind, let body) = segments[0],
              case .compare(let language, let before, let after) = segments[1] else {
            return XCTFail("Outside markers must retain alert and compare rendering")
        }
        XCTAssertEqual(kind.rawValue, "NOTE")
        XCTAssertEqual(body, "Real notice")
        XCTAssertEqual(language, "swift")
        XCTAssertEqual(before, "let old = 1")
        XCTAssertEqual(after, "let new = 2")
    }

    func testLiteralCompareTerminatorInsideCodeDoesNotCloseCompareWidget() {
        let source = ":::compare\n```text before\nold\n:::\n> [!CAUTION]\n```\n```text after\nnew\n:::\n```\n:::"
        let segments = MarkdownAlertParser.segments(from: source)
        XCTAssertEqual(segments.count, 1)
        guard let first = segments.first, case .compare(let language, let before, let after) = first else {
            return XCTFail("Only the terminator outside both code fences may end the compare block")
        }
        XCTAssertEqual(language, "text")
        XCTAssertEqual(before, "old\n:::\n> [!CAUTION]")
        XCTAssertEqual(after, "new\n:::")
    }
}

final class NativeMarkdownParserAndCacheTests: XCTestCase {
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate(), Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(predicate(), "Timed out waiting for asynchronous Markdown parse")
    }

    func testParsedDocumentSearchTextMatchesMarkdownDocumentSearch() {
        let source = """
        Title Heading
        =============

        Paragraph with [Visible][ref] and note[^1].

        > [!NOTE]
        > Alert with [Docs][ref].

        :::compare
        ```swift before
        let old = 1
        ```
        ```swift after
        let new = 2
        ```
        :::

        [ref]: https://hidden.invalid/private
        [^1]: Footnote details
        """
        let baseURL = URL(fileURLWithPath: "/tmp/docs/README.md").deletingLastPathComponent()
        let parsed = ParsedMarkdownDocument.parse(source, baseURL: baseURL)

        XCTAssertEqual(parsed.searchText, MarkdownDocumentSearch.text(from: source))
        XCTAssertTrue(parsed.searchText.contains("Title Heading"))
        XCTAssertTrue(parsed.searchText.contains("Visible"))
        XCTAssertTrue(parsed.searchText.contains("[1] Footnote details"))
        XCTAssertFalse(parsed.searchText.contains("hidden.invalid"))
    }

    @MainActor
    func testMarkdownPanelPopulatesParsedDocumentAsynchronously() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        let source = """
        Async Heading
        =============

        Read [Guide][guide] for details[^n].

        [guide]: ./guide.md
        [^n]: Extra context
        """
        try source.write(to: url, atomically: true, encoding: .utf8)
        let panel = MarkdownPanel(workspaceId: UUID(), filePath: url.path)
        defer {
            panel.close()
            try? FileManager.default.removeItem(at: url)
        }

        try await waitUntil { !panel.parsedDocument.segments.isEmpty }

        XCTAssertEqual(panel.parsedDocument.searchText, MarkdownDocumentSearch.text(from: source))
        XCTAssertEqual(
            panel.parsedDocument.referenceLinks["guide"],
            url.deletingLastPathComponent().appendingPathComponent("guide.md").standardizedFileURL
        )
        XCTAssertEqual(panel.parsedDocument.footnotes["n"], "Extra context")
    }

    func testSetextHeadingsAndStandaloneThematicBreak() {
        let source = """
        Primary Title
        =============

        Secondary Title
        ---------------

        ---
        """
        let parsed = ParsedMarkdownDocument.parse(source, baseURL: nil)
        guard case .markdown(let blocks)? = parsed.segments.first else {
            return XCTFail("Expected single markdown segment")
        }
        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "Primary Title"),
            .heading(level: 2, text: "Secondary Title"),
            .thematicBreak
        ])
    }

    @MainActor
    func testReferenceLinksResolveVariantsHideURLInFindAndSkipCodeFences() throws {
        let source = """
        Full [Visible][REF], collapsed [Docs][], shortcut [Guide], and literal `[Guide]`.

        ```markdown
        [ignored]: https://code-fence.invalid/nope
        ```

        [ref]: https://hidden.invalid/private "Secret"
        [docs]: <https://example.com/docs/path>
        [guide]: ./guide.md
        """
        let baseURL = URL(fileURLWithPath: "/tmp/project/README.md").deletingLastPathComponent()
        let parsed = ParsedMarkdownDocument.parse(source, baseURL: baseURL)

        XCTAssertNil(parsed.referenceLinks["ignored"], "Definitions inside fenced code blocks must remain literal")
        XCTAssertEqual(parsed.referenceLinks["ref"], URL(string: "https://hidden.invalid/private"))
        XCTAssertEqual(parsed.referenceLinks["docs"], URL(string: "https://example.com/docs/path"))
        XCTAssertEqual(parsed.referenceLinks["guide"], URL(fileURLWithPath: "/tmp/project/guide.md"))

        XCTAssertTrue(parsed.searchText.contains("Visible"))
        XCTAssertTrue(parsed.searchText.contains("Docs"))
        XCTAssertTrue(parsed.searchText.contains("Guide"))
        XCTAssertFalse(parsed.searchText.contains("hidden.invalid"), "Reference link URLs must be hidden in Find")

        guard case .markdown(let blocks)? = parsed.segments.first,
              case .paragraph(let paragraphText)? = blocks.first else {
            return XCTFail("Expected leading paragraph")
        }
        let rendered = NativeMarkdownParser.inlineAttributedString(paragraphText, baseURL: baseURL)
        XCTAssertTrue(rendered.runs.contains { $0.link == URL(string: "https://hidden.invalid/private") })
        XCTAssertTrue(rendered.runs.contains { $0.link == URL(string: "https://example.com/docs/path") })
        XCTAssertTrue(rendered.runs.contains { $0.link == URL(fileURLWithPath: "/tmp/project/guide.md") })
    }

    @MainActor
    func testFootnotesExtractOutsideFencesAndFormatInlineMarkers() {
        let source = """
        A claim[^1] and inline code `[^1]` stays literal.

        ```markdown
        [^fenced]: Must stay inside code block
        ```

        [^1]: First footnote line
          continued on second line
        """
        let parsed = ParsedMarkdownDocument.parse(source, baseURL: nil)

        XCTAssertNil(parsed.footnotes["fenced"])
        XCTAssertEqual(parsed.footnotes["1"], "First footnote line continued on second line")
        XCTAssertEqual(parsed.footnoteOrder, ["1"])
        XCTAssertTrue(parsed.searchText.contains("A claim[1] and inline code [^1] stays literal."))
        XCTAssertTrue(parsed.searchText.contains("[1] First footnote line continued on second line"))

        let rendered = NativeMarkdownParser.inlineAttributedString(
            "A claim[^1] and inline code `[^1]` stays literal.",
            baseURL: nil,
            footnoteIDs: Set(parsed.footnotes.keys)
        )
        XCTAssertEqual(String(rendered.characters), "A claim[1] and inline code [^1] stays literal.")
    }

    func testNestedBlockquotesParseRecursively() {
        let source = """
        > Outer level
        > > Middle level
        > > > Inner level
        """
        let parsed = ParsedMarkdownDocument.parse(source, baseURL: nil)
        guard case .markdown(let blocks)? = parsed.segments.first else {
            return XCTFail("Expected markdown segment")
        }
        XCTAssertEqual(blocks, [
            .blockquote([
                .paragraph("Outer level"),
                .blockquote([
                    .paragraph("Middle level"),
                    .blockquote([
                        .paragraph("Inner level")
                    ])
                ])
            ])
        ])
    }

    func testNestedListsPreserveArbitraryDepthAndContinuations() {
        let source = """
        - Level zero
          continues zero
          - Level one
            continues one
            - Level two
              continues two
        - Back to zero
        """
        let parsed = ParsedMarkdownDocument.parse(source, baseURL: nil)
        guard case .markdown(let blocks)? = parsed.segments.first,
              case .list(let items)? = blocks.first else {
            return XCTFail("Expected list block")
        }
        XCTAssertEqual(items.map(\.indentLevel), [0, 1, 2, 0])
        XCTAssertEqual(items.map(\.text), [
            "Level zero continues zero",
            "Level one continues one",
            "Level two continues two",
            "Back to zero"
        ])

        let tabSource = "- Top\n\t- Child\n\t\t- Grandchild"
        let tabParsed = ParsedMarkdownDocument.parse(tabSource, baseURL: nil)
        guard case .markdown(let tabBlocks)? = tabParsed.segments.first,
              case .list(let tabItems)? = tabBlocks.first else {
            return XCTFail("Expected tab-indented list block")
        }
        XCTAssertEqual(tabItems.map(\.indentLevel), [0, 1, 2])
    }

    func testStandaloneImageParsingAndTargetResolution() {
        let source = """
        ![Diagram](images/arch.png)

        ![Photo](images/photo.jpg "Caption text")

        ![Spaced](<my folder/pic.png> "Spaced title")

        ![Logo][logo-ref]

        [logo-ref]: ./assets/logo.png
        """
        let baseURL = URL(fileURLWithPath: "/tmp/docs/README.md").deletingLastPathComponent()
        let parsed = ParsedMarkdownDocument.parse(source, baseURL: baseURL)

        guard case .markdown(let blocks)? = parsed.segments.first else {
            return XCTFail("Expected markdown segment")
        }
        XCTAssertEqual(blocks, [
            .image(alt: "Diagram", destination: "images/arch.png", title: nil),
            .image(alt: "Photo", destination: "images/photo.jpg", title: "Caption text"),
            .image(alt: "Spaced", destination: "my folder/pic.png", title: "Spaced title"),
            .image(alt: "Logo", destination: "file:///tmp/docs/assets/logo.png", title: nil)
        ])

        XCTAssertEqual(
            MarkdownImageTarget.resolve(destination: "images/arch.png", baseURL: baseURL),
            .localFile(URL(fileURLWithPath: "/tmp/docs/images/arch.png"))
        )
        XCTAssertEqual(
            MarkdownImageTarget.resolve(destination: "https://example.com/banner.png", baseURL: baseURL),
            .remote(URL(string: "https://example.com/banner.png")!)
        )
        XCTAssertEqual(
            MarkdownImageTarget.resolve(destination: "javascript:alert(1)", baseURL: baseURL),
            .invalid
        )
        XCTAssertEqual(
            MarkdownImageTarget.resolve(destination: "images/arch.png", baseURL: nil),
            .invalid
        )
    }
}
