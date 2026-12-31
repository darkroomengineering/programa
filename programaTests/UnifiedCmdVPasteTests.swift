import XCTest
import AppKit
import UniformTypeIdentifiers

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class UnifiedCmdVPasteTests: XCTestCase {
    private func makePasteboard() -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        return pasteboard
    }

    private func make1x1PNG(color: NSColor = .red) throws -> Data {
        let image = NSImage(size: NSSize(width: 1, height: 1))
        image.lockFocus()
        color.setFill()
        NSRect(x: 0, y: 0, width: 1, height: 1).fill()
        image.unlockFocus()
        let tiffData = try XCTUnwrap(image.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiffData))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    // MARK: - Line-Ending Normalization

    func testNormalizeLineEndingsHandlesAllLineSeparators() {
        XCTAssertEqual(GhosttyPasteboardHelper.normalizeLineEndings(""), "")
        XCTAssertEqual(GhosttyPasteboardHelper.normalizeLineEndings("line1\nline2\n"), "line1\nline2\n")
        XCTAssertEqual(GhosttyPasteboardHelper.normalizeLineEndings("line1\r\nline2\r\n"), "line1\nline2\n")
        XCTAssertEqual(GhosttyPasteboardHelper.normalizeLineEndings("line1\rline2\r"), "line1\nline2\n")
        XCTAssertEqual(GhosttyPasteboardHelper.normalizeLineEndings("a\u{2028}b\u{2029}c"), "a\nb\nc")
        XCTAssertEqual(
            GhosttyPasteboardHelper.normalizeLineEndings("one\r\ntwo\nthree\rfour\u{2028}five\u{2029}six"),
            "one\ntwo\nthree\nfour\nfive\nsix"
        )
    }

    func testNormalizeLineEndingsPreservesBlankLinesAndControlBytes() {
        let input = String(repeating: "\r\r\n\n\0\t\u{1B}[m\r", count: 2048)
        let expected = String(repeating: "\n\n\n\0\t\u{1B}[m\n", count: 2048)
        XCTAssertTrue(GhosttyPasteboardHelper.normalizeLineEndings(input).utf8.elementsEqual(expected.utf8))
    }

    func testNormalizeLineEndingsPreservesUnicodeSequences() {
        let input = "a\u{0301}\r\n👩🏽‍💻\r\r\n🇦🇷\u{2028}⛳️\u{2029}"
        let expected = "a\u{0301}\n👩🏽‍💻\n\n🇦🇷\n⛳️\n"
        XCTAssertTrue(GhosttyPasteboardHelper.normalizeLineEndings(input).utf8.elementsEqual(expected.utf8))
        let variation = "start\r\u{FE0F}end"
        XCTAssertEqual(
            GhosttyPasteboardHelper.normalizeLineEndings(variation),
            variation.replacingOccurrences(of: "\r", with: "\n")
        )
    }

    // MARK: - Plain-Text Fast Path & Image-Only Detection

    func testPlainTextFastPathNormalizesAndPrefersPlainTextOverHTML() {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }

        pasteboard.setString("first\r\nsecond\u{2028}third", forType: .string)
        pasteboard.setString("<p>Different HTML Content</p>", forType: .html)

        XCTAssertEqual(
            GhosttyPasteboardHelper.stringContents(from: pasteboard),
            "first\nsecond\nthird"
        )
        XCTAssertFalse(GhosttyPasteboardHelper.isImageOnlyPasteboard(pasteboard))

        XCTAssertEqual(
            TerminalPasteboardPlanner.plan(pasteboard: pasteboard, mode: .paste),
            .insertText("first\nsecond\nthird")
        )
        XCTAssertEqual(
            TerminalPasteboardPlanner.plan(pasteboard: pasteboard, mode: .drop),
            .insertText("first\nsecond\nthird")
        )
    }

    func testImageOnlyPasteboardDetection() throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }

        let pngData = try make1x1PNG()
        pasteboard.setData(pngData, forType: .png)

        XCTAssertNil(GhosttyPasteboardHelper.stringContents(from: pasteboard))
        XCTAssertTrue(GhosttyPasteboardHelper.isImageOnlyPasteboard(pasteboard))
    }

    func testFileURLPasteboardReturnsEscapedPathsAndIsNotImageOnly() {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }

        let fileURL = URL(fileURLWithPath: "/tmp/Screen Shot.png")
        pasteboard.writeObjects([fileURL as NSURL])

        XCTAssertEqual(
            GhosttyPasteboardHelper.stringContents(from: pasteboard),
            "/tmp/Screen\\ Shot.png"
        )
        XCTAssertFalse(GhosttyPasteboardHelper.isImageOnlyPasteboard(pasteboard))
    }

    // MARK: - Multi-MIME & Mode 5522 Clipboard Reads

    func testPasteboardTypeForMimeMapping() {
        XCTAssertEqual(GhosttyPasteboardHelper.pasteboardType(forMime: "text/plain"), .string)
        XCTAssertEqual(GhosttyPasteboardHelper.pasteboardType(forMime: "image/png"), .png)
        XCTAssertEqual(GhosttyPasteboardHelper.pasteboardType(forMime: "text/html"), .html)
        XCTAssertEqual(
            GhosttyPasteboardHelper.pasteboardType(forMime: "application/x-programa-custom"),
            NSPasteboard.PasteboardType("application/x-programa-custom")
        )
        XCTAssertNil(GhosttyPasteboardHelper.pasteboardType(forMime: ""))
    }

    func testAvailableMimesReportsTextHTMLPNGAndURIList() throws {
        let textAndHTML = makePasteboard()
        defer { textAndHTML.releaseGlobally() }
        textAndHTML.setString("hello", forType: .string)
        textAndHTML.setString("<p>hello</p>", forType: .html)
        let textHTMLMimes = GhosttyPasteboardHelper.availableMimes(in: textAndHTML)
        XCTAssertTrue(textHTMLMimes.contains("text/plain"))
        XCTAssertTrue(textHTMLMimes.contains("text/html"))
        XCTAssertEqual(textHTMLMimes.filter { $0 == "text/plain" }.count, 1)

        let pngOnly = makePasteboard()
        defer { pngOnly.releaseGlobally() }
        pngOnly.setData(try make1x1PNG(), forType: .png)
        let pngMimes = GhosttyPasteboardHelper.availableMimes(in: pngOnly)
        XCTAssertTrue(pngMimes.contains("image/png"))
        XCTAssertFalse(pngMimes.contains("text/plain"))

        let files = makePasteboard()
        defer { files.releaseGlobally() }
        files.writeObjects([URL(fileURLWithPath: "/tmp/a.txt") as NSURL])
        let fileMimes = GhosttyPasteboardHelper.availableMimes(in: files)
        XCTAssertTrue(fileMimes.contains("text/plain"))
        XCTAssertTrue(fileMimes.contains("text/uri-list"))

        let custom = makePasteboard()
        defer { custom.releaseGlobally() }
        let customPayload = Data("{\"ok\":true}".utf8)
        custom.setData(customPayload, forType: NSPasteboard.PasteboardType("application/x-programa-custom"))
        let customResult = GhosttyPasteboardHelper.readClipboardRepresentations(
            from: custom,
            requestedMimes: ["application/x-programa-custom"],
            list: true
        )
        XCTAssertTrue(customResult.available.contains("application/x-programa-custom"))
        XCTAssertEqual(customResult.contents.map(\.mime), ["application/x-programa-custom"])
        XCTAssertEqual(customResult.contents[0].data, customPayload)
    }

    func testReadClipboardRepresentationsServesMultiMIMEAndDeduplicates() throws {
        let textPasteboard = makePasteboard()
        defer { textPasteboard.releaseGlobally() }

        let htmlPayload = "<p>alpha</p>"
        textPasteboard.setString("alpha\r\nbeta", forType: .string)
        textPasteboard.setString(htmlPayload, forType: .html)

        let textResult = GhosttyPasteboardHelper.readClipboardRepresentations(
            from: textPasteboard,
            requestedMimes: ["text/plain", "text/html", "text/plain", "image/jpeg"],
            list: true
        )

        XCTAssertEqual(textResult.contents.map(\.mime), ["text/plain", "text/html"])
        XCTAssertEqual(String(data: textResult.contents[0].data, encoding: .utf8), "alpha\nbeta")
        XCTAssertEqual(String(data: textResult.contents[1].data, encoding: .utf8), htmlPayload)
        XCTAssertTrue(textResult.available.contains("text/plain"))
        XCTAssertTrue(textResult.available.contains("text/html"))

        let imagePasteboard = makePasteboard()
        defer { imagePasteboard.releaseGlobally() }

        let pngData = try make1x1PNG(color: .blue)
        imagePasteboard.setData(pngData, forType: .png)

        let imageResult = GhosttyPasteboardHelper.readClipboardRepresentations(
            from: imagePasteboard,
            requestedMimes: ["text/plain", "image/png", "image/png", "image/jpeg"],
            list: true
        )

        XCTAssertEqual(imageResult.contents.map(\.mime), ["image/png"])
        XCTAssertEqual(imageResult.contents[0].data, pngData)
        XCTAssertTrue(imageResult.available.contains("image/png"))
        XCTAssertFalse(imageResult.available.contains("text/plain"))

        // Plain single-MIME text paste preserves the temp-PNG file-path fallback for shells/editors.
        let shellPasteFallback = GhosttyPasteboardHelper.readClipboardRepresentations(
            from: imagePasteboard,
            requestedMimes: ["text/plain"],
            list: false
        )
        XCTAssertEqual(shellPasteFallback.contents.map(\.mime), ["text/plain"])
        let tempPath = try XCTUnwrap(String(data: shellPasteFallback.contents[0].data, encoding: .utf8))
            .replacingOccurrences(of: "\\", with: "")
        defer { try? FileManager.default.removeItem(atPath: tempPath) }
        XCTAssertTrue(tempPath.hasSuffix(".png"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempPath))
    }

    func testReadClipboardRepresentationsMode5522ListOnlyAndURIList() {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }

        let url1 = URL(fileURLWithPath: "/tmp/first file.png")
        let url2 = URL(fileURLWithPath: "/tmp/second.txt")
        pasteboard.writeObjects([url1 as NSURL, url2 as NSURL])

        let listOnly = GhosttyPasteboardHelper.readClipboardRepresentations(
            from: pasteboard,
            requestedMimes: [],
            list: true
        )
        XCTAssertTrue(listOnly.contents.isEmpty)
        XCTAssertTrue(listOnly.available.contains("text/plain"))
        XCTAssertTrue(listOnly.available.contains("text/uri-list"))

        let uriList = GhosttyPasteboardHelper.readClipboardRepresentations(
            from: pasteboard,
            requestedMimes: ["text/uri-list"],
            list: false
        )
        XCTAssertTrue(uriList.available.isEmpty)
        XCTAssertEqual(uriList.contents.count, 1)
        XCTAssertEqual(uriList.contents[0].mime, "text/uri-list")
        XCTAssertEqual(
            String(data: uriList.contents[0].data, encoding: .utf8),
            "\(url1.absoluteString)\r\n\(url2.absoluteString)\r\n"
        )
    }

    // MARK: - Unified Image-Only Cmd+V Router

    private func makeManifest(agent: String, processNames: [String]) -> AgentManifest {
        AgentManifest(
            version: 1,
            agent: agent,
            displayName: agent,
            recognize: AgentManifest.Recognizer(processNames: processNames, screenPatterns: []),
            states: []
        )
    }

    func testImagePasteRouterRoutesNativeCtrlVAgents() {
        for agent in ["claude", "claude-code", "claude_code", "Claude-Code", "codex", "antigravity", "agy"] {
            XCTAssertTrue(
                TerminalImagePasteRouter.shouldSendCtrlVForImagePaste(
                    isImageOnly: true,
                    activeAgent: agent,
                    foregroundCommands: [],
                    manifests: []
                ),
                "Expected activeAgent=\(agent) to route image paste as Ctrl+V"
            )
        }

        for command in ["claude", "codex", "antigravity", "agy"] {
            XCTAssertTrue(
                TerminalImagePasteRouter.shouldSendCtrlVForImagePaste(
                    isImageOnly: true,
                    activeAgent: nil,
                    foregroundCommands: [command],
                    manifests: []
                ),
                "Expected foreground command=\(command) to route image paste as Ctrl+V"
            )
        }

        let manifests = [
            makeManifest(agent: "claude-code", processNames: ["claude-bin"]),
            makeManifest(agent: "codex", processNames: ["codex-cli"]),
            makeManifest(agent: "antigravity", processNames: ["agy-bin"]),
            makeManifest(agent: "aider", processNames: ["aider"]),
        ]
        XCTAssertTrue(
            TerminalImagePasteRouter.shouldSendCtrlVForImagePaste(
                isImageOnly: true,
                activeAgent: nil,
                foregroundCommands: ["claude-bin"],
                manifests: manifests
            )
        )
        XCTAssertTrue(
            TerminalImagePasteRouter.shouldSendCtrlVForImagePaste(
                isImageOnly: true,
                activeAgent: nil,
                foregroundCommands: ["codex-cli"],
                manifests: manifests
            )
        )
        XCTAssertTrue(
            TerminalImagePasteRouter.shouldSendCtrlVForImagePaste(
                isImageOnly: true,
                activeAgent: nil,
                foregroundCommands: ["agy-bin"],
                manifests: manifests
            )
        )
        XCTAssertFalse(
            TerminalImagePasteRouter.shouldSendCtrlVForImagePaste(
                isImageOnly: true,
                activeAgent: nil,
                foregroundCommands: ["aider"],
                manifests: manifests
            )
        )
    }

    func testImagePasteRouterPreservesFallbackForShellsEditorsAndNonImagePastes() {
        for command in ["zsh", "bash", "fish", "vim", "nvim", "less"] {
            XCTAssertFalse(
                TerminalImagePasteRouter.shouldSendCtrlVForImagePaste(
                    isImageOnly: true,
                    activeAgent: nil,
                    foregroundCommands: [command],
                    manifests: []
                ),
                "Expected \(command) to keep temp-PNG file-path fallback"
            )
            // Even if cached panel presence still names an agent, a live shell/editor
            // in the foreground must take priority and keep the temp-PNG fallback.
            XCTAssertFalse(
                TerminalImagePasteRouter.shouldSendCtrlVForImagePaste(
                    isImageOnly: true,
                    activeAgent: "codex",
                    foregroundCommands: [command],
                    manifests: []
                ),
                "Expected foreground \(command) to override stale activeAgent=codex"
            )
        }

        // Generic runtime hosts (e.g. npm/bun-installed agent running under node) still honor activeAgent.
        XCTAssertTrue(
            TerminalImagePasteRouter.shouldSendCtrlVForImagePaste(
                isImageOnly: true,
                activeAgent: "claude-code",
                foregroundCommands: ["node"],
                manifests: []
            )
        )

        XCTAssertFalse(
            TerminalImagePasteRouter.shouldSendCtrlVForImagePaste(
                isImageOnly: true,
                activeAgent: nil,
                foregroundCommands: [],
                manifests: []
            )
        )

        XCTAssertFalse(
            TerminalImagePasteRouter.shouldSendCtrlVForImagePaste(
                isImageOnly: false,
                activeAgent: "claude-code",
                foregroundCommands: ["claude"],
                manifests: [makeManifest(agent: "claude-code", processNames: ["claude"])]
            )
        )
    }
}
