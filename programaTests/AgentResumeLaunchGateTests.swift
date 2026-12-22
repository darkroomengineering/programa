import AppKit
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// A resume line held at launch reaches its pane before anything else sent there, so another
/// writer's text can't join the line or run ahead of it. The panes here never start, so the
/// pending input queue shows the order they would receive.
@MainActor
final class AgentResumeLaunchGateTests: XCTestCase {
    private let resume = "codex resume 0199\r"
    private let resumeQueued = ["codex resume 0199", "<enter>"]

    private func heldPanel() -> TerminalPanel {
        let surface = TerminalSurface(
            tabId: UUID(), context: GHOSTTY_SURFACE_CONTEXT_SPLIT, configTemplate: nil, workingDirectory: nil
        )
        let panel = TerminalPanel(workspaceId: UUID(), surface: surface)
        AgentResumeLaunchGate.hold(resume, for: panel)
        addTeardownBlock { @MainActor in AgentResumeLaunchGate.cancel(panelId: panel.id) }
        return panel
    }

    func testAHeldLineIsNotSentByItself() {
        XCTAssertEqual(heldPanel().surface.debugPendingSocketInput(), [])
    }

    func testTextPasteKeysAndInputEachFollowTheHeldLine() {
        let writers: [(name: String, send: (TerminalSurface) -> Void, queued: [String])] = [
            ("text", { $0.sendText("ls") }, ["ls"]),
            ("paste", { $0.sendPaste("ls") }, ["ls"]),
            ("key", { $0.sendNamedKey("escape") }, ["<escape>"]),
            ("input", { $0.sendInput("ls\r") }, ["ls", "<enter>"]),
        ]
        for writer in writers {
            let surface = heldPanel().surface
            writer.send(surface)
            XCTAssertEqual(surface.debugPendingSocketInput(), resumeQueued + writer.queued, writer.name)
        }
    }

    func testTheHeldLineIsSentOnce() {
        let surface = heldPanel().surface
        surface.sendText("a")
        surface.sendText("b")
        XCTAssertEqual(surface.debugPendingSocketInput(), resumeQueued + ["a", "b"])
    }

    func testInputToOnePaneLeavesTheOthersHeld() {
        let other = heldPanel()
        heldPanel().surface.sendText("ls")
        XCTAssertEqual(other.surface.debugPendingSocketInput(), [])
    }

    func testAClosedPaneDropsItsHeldLine() {
        let panel = heldPanel()
        AgentResumeLaunchGate.cancel(panelId: panel.id)
        panel.surface.sendText("ls")
        XCTAssertEqual(panel.surface.debugPendingSocketInput(), ["ls"])
    }
}
