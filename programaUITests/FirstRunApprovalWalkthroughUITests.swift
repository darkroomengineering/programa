import AppKit
import XCTest

/// Mac walkthrough for first-run help, agent errors and approval prompts: the setup assistant by
/// keyboard, the four agent states in the notifications popover, an approval request that opening
/// never answers, and command confirmations that leave a typed draft alone.
final class FirstRunApprovalWalkthroughUITests: WalkthroughUITestCase {
    private let signInBody = "Sign in to continue. Open the terminal for instructions."
    private let pausedBody = "Work paused. Open the terminal to see what’s needed."
    private let failedBody = "Action failed. Check the terminal for details before you retry."
    private let approvalBody = "Claude wants to run rm -rf build/"
    private let permissionBody = "Review the request in the terminal. Opening it grants no access."
    private let permissionBodyJapanese = "ターミナルでリクエストを確認してください。開くだけでは許可されません。"

    /// Help > Set Up Programa: Return moves through every step, labels name each control, and
    /// Escape or Done closes the assistant.
    func testSetupAssistantByKeyboard() throws {
        try launchApp()
        openSetupAssistant()
        let panel = require(element("programa.setupAssistant"), "setup assistant")
        requireText("Step 1 of 4")
        requireText("Choose a Look")
        for title in ["Skip Setup", "Skip", "Continue"] {
            XCTAssertTrue(panel.buttons[title].exists, "missing \(title)")
        }
        XCTAssertFalse(panel.buttons["Back"].exists, "the first step has nowhere to go back to")
        capture("setup-1-look", panel)

        app.typeKey(.return, modifierFlags: [])
        requireText("Step 2 of 4")
        requireText("Connect Your Agents")
        for agent in ["Claude Code", "Codex", "OpenCode"] {
            let install = panel.buttons["Install \(agent) integration"]
            XCTAssertTrue(install.exists || element(containing: agent).exists, "no row for \(agent)")
        }
        XCTAssertTrue(panel.buttons["Back"].exists)
        capture("setup-2-agents", panel)

        app.typeKey(.return, modifierFlags: [])
        requireText("Step 3 of 4")
        requireText("Notifications and CLI")
        requireText("Command-Line Tool")
        capture("setup-3-permissions", panel)

        app.typeKey(.return, modifierFlags: [])
        requireText("Step 4 of 4")
        requireText("All Set")
        requireText("A few shortcuts to get you started.")
        XCTAssertFalse(panel.buttons["Skip Setup"].exists, "the last step offers Done, not Skip Setup")
        XCTAssertTrue(panel.buttons["Done"].exists)
        capture("setup-4-finish", panel)

        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitUntil(5) { !panel.exists }, "Return on Done closes the assistant")

        openSetupAssistant()
        requireText("Step 1 of 4")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil(5) { !element("programa.setupAssistant").exists }, "Escape is Skip Setup")
    }

    /// Missing sign-in, paused work, a failed action and one approval request each read clearly;
    /// opening the request answers nothing, and the socket still refuses a suggested reply.
    func testAgentStatesAndApprovalRequest() throws {
        let work = fixture.url("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try launchApp()

        // Each program reports its state a few seconds later, after another workspace is in front,
        // as an agent in a background workspace would.
        for (title, report) in [("Sign-in walkthrough", "blocked:kind=auth"), ("Paused walkthrough", "blocked"),
                                ("Failed walkthrough", "error")] {
            let terminal = try openWorkspace(work, title: title)
            _ = try settledText(terminal)
            _ = try socket.call("surface.send_text", [
                "surface_id": terminal.surface,
                "text": "sleep 4; printf '\\033]7501;state=\(report)\\033\\\\'; sleep 600\n",
            ])
        }
        let approval = try openWorkspace(work, title: "Approval walkthrough")
        let approvalBefore = try settledText(approval)
        let home = try openWorkspace(work, title: "Home walkthrough")
        _ = try socket.call("agent.needs_input", [
            "workspace_id": approval.workspace, "surface_id": approval.surface, "kind": "permission",
            "provider": "claude", "session_id": "walkthrough-approval", "title": "Approval walkthrough",
            "body": approvalBody,
            "request": ["tool": "Bash", "command": "rm -rf build/", "path": work.appendingPathComponent("build").path],
        ])
        XCTAssertTrue(waitUntil(15) { notificationCount() >= 4 }, "four notifications were posted")
        let homeBefore = try settledText(home)

        app.typeKey("i", modifierFlags: .command)
        _ = require(notificationRowQuery().firstMatch, "notifications popover rows")
        var spokenRows = notificationRows().map(spoken)
        attach(spokenRows.joined(separator: "\n"), named: "notification rows as read")
        for body in [signInBody, pausedBody, failedBody, approvalBody] {
            XCTAssertTrue(spokenRows.contains { $0.contains(body) }, "no row reads “\(body)”")
        }
        capture("agent-states-popover")

        // Keyboard: Tab reaches the approval request; Space opens its workspace.
        let approvalRow = try XCTUnwrap(notificationRows().first { spoken($0).contains(approvalBody) })
        if requireKeyboardReach(approvalRow, "the approval request", maxPresses: 16) {
            app.typeKey(" ", modifierFlags: [])
        } else {
            approvalRow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        }
        XCTAssertTrue(waitUntil(5) {
            ((try? socket.call("workspace.current", [:]))?["workspace_id"] as? String) == approval.workspace
                || element("sidebarWorkspace.\(approval.workspace)").isSelected
        }, "opening the request shows its workspace")
        capture("approval-opened")
        XCTAssertEqual(try settledText(home), homeBefore, "keys pressed in the popover reached the terminal behind it")

        // Opening answered nothing, and a suggested reply over the socket is refused.
        XCTAssertEqual(try settledText(approval), approvalBefore, "opening the request typed into the terminal")
        do {
            _ = try socket.call("surface.send_text", ["surface_id": approval.surface, "text": "y\n"])
            XCTFail("a reply reached a terminal that is waiting on an approval prompt")
        } catch WalkthroughSocketError.rpc(let code, _) {
            XCTAssertEqual(code, "agent_awaiting_approval")
        }
        XCTAssertEqual(try settledText(approval), approvalBefore, "nothing reached the agent")
        try assertNoApprovalRecorded()

        // A narrow window keeps every state readable.
        try selectWorkspace(home)
        let window = app.windows.firstMatch
        let wide = window.frame.width
        addTeardownBlock { [self] in
            if app.state == .runningForeground { setMainWindowWidth(wide) }
        }
        dragMainWindow(toWidth: 560)
        attach("window width \(wide) -> \(window.frame.width)", named: "narrow window")
        XCTAssertLessThan(window.frame.width, wide, "the window did not narrow")
        app.typeKey("i", modifierFlags: .command)
        _ = require(notificationRowQuery().firstMatch, "popover in a narrow window")
        spokenRows = notificationRows().map(spoken)
        for body in [signInBody, pausedBody, failedBody] {
            XCTAssertTrue(spokenRows.contains { $0.contains(body) }, "narrow window lost “\(body)”")
        }
        for row in notificationRows() {
            XCTAssertTrue(row.isHittable, "row not reachable in a narrow window: \(spoken(row))")
        }
        capture("agent-states-narrow-window")
    }

    /// A project's command and recipe show exactly what they would run or type and where; Cancel
    /// leaves the person's draft as it was and nothing reaches the terminal while they decide.
    func testCommandConfirmationKeepsDraft() throws {
        let work = fixture.url("project")
        let marker = fixture.url("deploy-ran")
        let command = "touch \(marker.path)"
        try writeProjectConfig(command: command)
        try launchApp()
        let terminal = try openWorkspace(work, title: "Draft walkthrough")
        _ = try settledText(terminal)
        app.typeText("draft-keep-me")
        XCTAssertTrue(waitUntil(5) { (try? terminalText(terminal))?.contains("draft-keep-me") == true }, "draft typed")
        let draft = try settledText(terminal)

        runPaletteEntry("Walkthrough recipe")
        requireText("Insert types this prompt in the focused terminal. Press Return there to submit it. Cancel leaves your draft unchanged.")
        requireText("walkthrough recipe prompt")
        XCTAssertTrue(element(containing: "Insert").exists && element(containing: "Cancel").exists)
        XCTAssertEqual(try terminalText(terminal), draft, "the prompt reached the terminal before a decision")
        capture("recipe-confirmation")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil(5) { !element(containing: "Insert types this prompt").exists }, "Escape cancels")
        XCTAssertEqual(try settledText(terminal), draft, "Cancel must leave the draft unchanged")

        runPaletteEntry("Walkthrough deploy")
        requireText("Run starts this command now. Cancel leaves the terminal unchanged.")
        requireText(command)
        let trust = app.checkBoxes["Always trust commands from this folder"]
        if trust.exists {
            XCTAssertEqual(trust.value as? Int, 0, "trusting the folder must be an explicit choice")
        }
        XCTAssertEqual(try terminalText(terminal), draft, "the command reached the terminal before a decision")
        capture("command-confirmation")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil(5) { !element(containing: "Run starts this command now").exists }, "Escape cancels")
        XCTAssertEqual(try settledText(terminal), draft, "Cancel must leave the terminal unchanged")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "the command ran without approval")
        try assertNoApprovalRecorded()
    }

    /// Every step of the setup assistant fits its controls inside the panel, and Tab reaches each.
    func testSetupAssistantControlsFitAndTakeKeyboardFocus() throws {
        try launchApp()
        openSetupAssistant()
        // The panel has one fixed size, so this width is also its narrowest.
        XCTAssertEqual(element("programa.setupAssistant").frame.width, 580, accuracy: 1)
        walkSetupSteps([
            SetupStep(texts: ["Step 1 of 4", "Choose a Look"], footer: ["Skip Setup", "Skip", "Continue"]),
            SetupStep(texts: ["Step 2 of 4", "Connect Your Agents"], footer: ["Skip Setup", "Back", "Skip", "Continue"]),
            SetupStep(texts: ["Step 3 of 4", "Notifications and CLI"], footer: ["Skip Setup", "Back", "Skip", "Continue"]),
            SetupStep(texts: ["Step 4 of 4", "All Set"], footer: ["Back", "Done"]),
        ], byKeyboard: true)
    }

    /// The notice for a program waiting on permission says that opening it grants no access, and
    /// opening it types nothing and records no approval.
    func testPermissionNoticeGrantsNoAccess() throws {
        try launchApp()
        let (prompt, before) = try postPermissionNotice()
        let notice = try openNotice(reading: permissionBody)
        capture("permission-notice")
        if requireKeyboardReach(notice, "the permission notice") {
            app.typeKey(" ", modifierFlags: [])
        } else {
            notice.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        }
        XCTAssertTrue(waitUntil(5) {
            ((try? socket.call("workspace.current", [:]))?["workspace_id"] as? String) == prompt.workspace
        }, "opening the notice shows its workspace")
        XCTAssertEqual(try settledText(prompt), before, "opening the notice typed into the terminal")
        try assertNoApprovalRecorded()
    }

    /// A draft typed to a running program survives declining a prompt and a command, and a trip to
    /// another workspace. `cat` stands in for the agent and records every line submitted to it.
    func testDraftSurvivesDeclineAndWorkspaceSwitch() throws {
        let marker = fixture.url("deploy-ran")
        let received = fixture.url("agent-received")
        try writeProjectConfig(command: "touch \(marker.path)")
        try launchApp()
        let agent = try openWorkspace(fixture.url("project"), title: "Draft walkthrough")
        _ = try settledText(agent)
        _ = try socket.call("surface.send_text", ["surface_id": agent.surface, "text": "cat > '\(received.path)'\n"])
        XCTAssertTrue(waitUntil(10) { FileManager.default.fileExists(atPath: received.path) }, "the stand-in agent did not start")
        app.typeText("draft-keep-me")
        XCTAssertTrue(waitUntil(5) { (try? terminalText(agent))?.contains("draft-keep-me") == true }, "draft typed")
        let draft = try settledText(agent)

        for (entry, question) in [("Walkthrough recipe", "Insert types this prompt"),
                                  ("Walkthrough deploy", "Run starts this command now")] {
            runPaletteEntry(entry)
            requireText(question)
            require(button("Cancel"), "Cancel button").click()
            XCTAssertTrue(waitUntil(5) { !element(containing: question).exists }, "Cancel closes the request")
            XCTAssertEqual(try settledText(agent), draft, "declining \(entry) changed the terminal")
        }

        let other = try openWorkspace(fixture.root, title: "Other walkthrough")
        _ = try settledText(other)
        try selectWorkspace(agent)
        XCTAssertEqual(try settledText(agent), draft, "the draft changed while another workspace was in front")
        capture("draft-after-decline-and-switch")
        XCTAssertEqual(try String(contentsOf: received, encoding: .utf8), "", "the agent received a line nobody submitted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "the declined command ran")
        try assertNoApprovalRecorded()

        // Return now submits exactly the draft, so it was still the agent's input and not only text
        // left on screen, and the empty record above was able to show a submitted line.
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitUntil(5) { (try? String(contentsOf: received, encoding: .utf8)) == "draft-keep-me\n" },
                      "received: \((try? String(contentsOf: received, encoding: .utf8)) ?? "nothing")")
    }

    /// An agent killed under a live shell offers Resume and Dismiss; a pane whose own processes were
    /// killed offers Resume and Close. By keyboard, the command palette dismisses the first without
    /// typing anything and resumes the second in a new terminal.
    func testStoppedAgentNoticeByKeyboard() throws {
        let work = fixture.url("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try launchApp()

        // A background process stands in for the agent, so its death does not touch the prompt. Its
        // odd duration tells it apart from every other process.
        let standIn = "sleep 600.\(Int.random(in: 100_000...999_999))"
        let stopped = try openWorkspace(work, title: "Stopped agent walkthrough")
        let agentPid = try pid(from: "sh -c '\(standIn) >/dev/null 2>&1 & echo $! > \(fixture.url("agent.pid").path)'",
                               in: stopped, file: "agent.pid")
        let before = try settledText(stopped)
        try reportWorkingAgent(stopped, session: "walkthrough-stopped", pid: agentPid)

        let killed = try openWorkspace(work, title: "Killed pane walkthrough")
        // The pane records its own shell's start time, terminal and command, which no other process shares.
        let identity = "lstart=,tty=,command="
        let shell = fixture.url("shell.identity").path
        let shellPid = try pid(from: "ps -ww -o \(identity) -p $$ > '\(shell)'; echo $$ > '\(fixture.url("shell.pid").path)'",
                               in: killed, file: "shell.pid")
        _ = try settledText(killed)
        try reportWorkingAgent(killed, session: "walkthrough-killed", pid: nil)

        let home = try openWorkspace(work, title: "Home walkthrough")
        _ = try settledText(home)
        try killProcess(agentPid, from: home, ifPS: "command=", reads: "'\(standIn)'")
        try killProcess(shellPid, from: home, ifPS: identity, reads: "\"$(cat '\(shell)')\"")

        try selectWorkspace(stopped)
        requireText("Codex stopped unexpectedly.")
        let window = app.windows.firstMatch
        requireUnclipped([(require(button("Resume the Codex session"), "Resume button"), "Resume"),
                          (require(button("Dismiss this notice"), "Dismiss button"), "Dismiss")],
                         in: window, fontSize: NSFont.smallSystemFontSize)
        capture("stopped-agent-notice")
        XCTAssertEqual(try settledText(stopped), before, "the notice typed into the terminal")
        runPaletteEntry("Dismiss Stopped Agent Notice")
        XCTAssertTrue(waitUntil(5) { !element(containing: "Codex stopped unexpectedly.").exists }, "Dismiss closes the notice")
        XCTAssertEqual(try settledText(stopped), before, "Dismiss typed into the terminal")

        try selectWorkspace(killed)
        requireText("This pane's processes were killed.")
        requireUnclipped([(require(button("Resume the Codex session"), "Resume button"), "Resume"),
                          (require(button("Close this pane"), "Close button"), "Close")],
                         in: window, fontSize: NSFont.smallSystemFontSize)
        capture("killed-pane-notice")
        runPaletteEntry("Resume Agent Session")
        XCTAssertTrue(waitUntil(5) { !element(containing: "This pane's processes were killed.").exists }, "Resume closes the dead pane")
        let resumed = try XCTUnwrap(try surfaces(in: killed.workspace).first { $0 != killed.surface }, "Resume opened no terminal")
        // The app shell-quotes the session id, and a long prompt wraps the command onto a second line.
        let terminal = Terminal(workspace: killed.workspace, surface: resumed)
        XCTAssertTrue(waitUntil(10) {
            (try? terminalText(terminal))?.replacingOccurrences(of: "\n", with: "").contains("codex resume 'walkthrough-killed'") == true
        }, "the new terminal did not get the resume command: \((try? terminalText(terminal)) ?? "unreadable")")
        try assertNoApprovalRecorded()
    }

    /// In Japanese, the setup assistant and the permission notice show their Japanese text and no
    /// button is clipped.
    func testSetupAndPermissionNoticeInJapanese() throws {
        try launchApp(language: "ja")
        openSetupAssistant(menu: "ヘルプ", item: "Programa をセットアップ…")
        let all = ["セットアップをスキップ", "戻る", "スキップ", "続ける"]
        walkSetupSteps([
            SetupStep(texts: ["ステップ 1 / 4", "外観を選ぶ", "テーマとフォントを選んでください。あとで設定から変更できます。"],
                      footer: ["セットアップをスキップ", "スキップ", "続ける"]),
            SetupStep(texts: ["ステップ 2 / 4", "エージェントを接続"], footer: all),
            SetupStep(texts: ["ステップ 3 / 4", "通知と CLI", "デスクトップ通知", "コマンドラインツール"], footer: all),
            SetupStep(texts: ["ステップ 4 / 4", "準備が整いました"], footer: ["戻る", "完了"]),
        ], byKeyboard: false)

        _ = try postPermissionNotice()
        let notice = try openNotice(reading: permissionBodyJapanese)
        XCTAssertTrue(notice.isHittable, "the notice is not reachable: \(spoken(notice))")
        requireUnclipped([(element("notificationsPopover.jumpToLatest"), "最新に移動"),
                          (element("notificationsPopover.clearAll"), "すべて消去")], in: nil)
        capture("permission-notice-japanese")
        try assertNoApprovalRecorded()
    }

    // MARK: Steps

    private struct SetupStep {
        let texts: [String]
        /// Footer buttons in reading order; the last one moves on.
        let footer: [String]
    }

    private func openSetupAssistant(menu: String = "Help", item: String = "Set Up Programa…") {
        let help = app.menuBars.menuBarItems[menu]
        require(help, "\(menu) menu").click()
        require(app.menuItems[item], "\(item) menu item").click()
        _ = require(element("programa.setupAssistant"), "setup assistant")
    }

    /// Checks each step's text and controls, then moves on with the last footer button.
    private func walkSetupSteps(_ steps: [SetupStep], byKeyboard: Bool) {
        let panel = element("programa.setupAssistant")
        for (index, step) in steps.enumerated() {
            for text in step.texts { requireText(text) }
            for title in step.footer { _ = require(panel.buttons[title], "“\(title)” button") }
            requireUnclipped(step.footer.map { (panel.buttons[$0], $0) }, in: panel)
            requireUnclipped(controls(in: panel).map { ($0, shownTitle(of: $0)) }, in: panel)
            // Step content scrolls, so a control can be inside the panel and still be cut off.
            for scroller in panel.scrollViews.allElementsBoundByIndex {
                requireUnclipped(controls(in: scroller).map { ($0, shownTitle(of: $0)) }, in: scroller)
            }
            if byKeyboard {
                // In reading order, which is the focus order, so one pass of Tab visits them all.
                for control in readingOrder(controls(in: panel)) {
                    requireKeyboardReach(control, name(of: control), maxPresses: 30)
                }
            }
            capture("setup-fit-\(index + 1)", panel)
            panel.buttons[step.footer[step.footer.count - 1]].click()
        }
        XCTAssertTrue(waitUntil(5) { !panel.exists }, "the last step closes the assistant")
    }

    /// The product's buttons and pop-ups in `container`, without the system's title bar buttons and
    /// the unnamed arrow and page buttons inside scroll bars.
    private func controls(in container: XCUIElement) -> [XCUIElement] {
        let scrollBars = container.scrollBars.allElementsBoundByIndex.map(\.frame)
        return (container.buttons.allElementsBoundByIndex + container.popUpButtons.allElementsBoundByIndex).filter { control in
            if control.identifier.hasPrefix("_XCUI:") { return false }
            let frame = control.frame
            return !name(of: control).isEmpty || !(frame.isEmpty || scrollBars.contains { $0.contains(frame) })
        }
    }

    /// Top to bottom by row, then left to right in each row. A control belongs to a row when its
    /// middle is within eight points of the row's topmost one.
    private func readingOrder(_ controls: [XCUIElement]) -> [XCUIElement] {
        let placed: [(control: XCUIElement, frame: CGRect)] = controls.map { ($0, $0.frame) }
        var rows: [[(control: XCUIElement, frame: CGRect)]] = []
        for item in placed.sorted(by: { $0.frame.midY < $1.frame.midY }) {
            if let top = rows.last?.first, item.frame.midY - top.frame.midY <= 8 {
                rows[rows.count - 1].append(item)
            } else {
                rows.append([item])
            }
        }
        return rows.flatMap { row in row.sorted { $0.frame.minX < $1.frame.minX }.map(\.control) }
    }

    /// A button by its spoken name; an alert's buttons carry theirs as a title.
    private func button(_ name: String) -> XCUIElement {
        visible(app.buttons.matching(NSPredicate(format: "label == %@ OR title == %@", name, name)))
    }

    private func name(of control: XCUIElement) -> String {
        control.label.isEmpty ? control.title : control.label
    }

    /// The text a control shows, or nil when it shows only an icon and has no name. A pop-up shows its
    /// choice, and an agent's install button shows less than its spoken name says.
    private func shownTitle(of control: XCUIElement) -> String? {
        if control.elementType == .popUpButton, let choice = control.value as? String, !choice.isEmpty { return choice }
        let spokenName = name(of: control)
        for agent in ["Claude Code", "Codex", "OpenCode"] {
            if spokenName == "Install \(agent) integration" { return "Install…" }
            if spokenName == "\(agent) の連携をインストール" { return "インストール…" }
        }
        return spokenName.isEmpty ? nil : spokenName
    }

    /// Every control lies inside `container`, can be clicked and is at least as wide as its visible
    /// title. Looks again until that holds, because a step slides in while the previous one fades out.
    private func requireUnclipped(_ controls: @autoclosure () -> [(control: XCUIElement, title: String?)], in container: XCUIElement?,
                                  fontSize: CGFloat = NSFont.systemFontSize,
                                  file: StaticString = #filePath, line: UInt = #line) {
        var problems: [String] = []
        let fits = waitUntil(5) {
            let bounds = container?.frame.insetBy(dx: -1, dy: -1)
            problems = controls().compactMap { control, title in
                guard control.exists else { return "\(title ?? "a control") is missing" }
                let frame = control.frame
                if let bounds, !bounds.contains(frame) { return "\(name(of: control)) \(frame) leaves \(bounds)" }
                if !control.isHittable { return "\(name(of: control)) is covered" }
                let needed = ((title ?? "") as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: fontSize)]).width
                return needed <= frame.width + 1 ? nil : "\(name(of: control)) is \(frame.width) wide and needs \(needed)"
            }
            return problems.isEmpty
        }
        if !fits {
            attachHierarchy("clipped controls")
            XCTFail("Clipped controls: \(problems)", file: file, line: line)
        }
    }

    /// Posts the notice for a program that waits on permission in a background workspace. The program
    /// reports only once another workspace is in front, because a focused terminal posts no notice.
    private func postPermissionNotice() throws -> (prompt: Terminal, before: String) {
        let work = fixture.url("work")
        // Interactive Bash can print job-control diagnostics for a child between the two screen reads.
        try fixture.write(#"""
        set -e
        printf 'Waiting for permission\n'
        until [ -e ask ]; do /bin/sleep 0.2; done
        printf '\033]7501;state=blocked:kind=permission\033\\'
        exec /bin/sleep 600
        """#, to: "work/permission.sh")
        let prompt = try openWorkspace(work, title: "Permission walkthrough")
        _ = try settledText(prompt)
        _ = try socket.call("surface.send_text", [
            "surface_id": prompt.surface,
            "text": "exec /bin/sh ./permission.sh\n",
        ])
        guard waitUntil(10, { (try? terminalText(prompt).contains("Waiting for permission")) == true }) else {
            throw WalkthroughError("permission fixture did not start")
        }
        let before = try settledText(prompt)
        let home = try openWorkspace(work, title: "Home walkthrough")
        _ = try settledText(home)
        try fixture.write("", to: "work/ask")
        XCTAssertTrue(waitUntil(15) { notificationCount() >= 1 }, "no notice was posted")
        return (prompt, before)
    }

    /// Opens the notifications popover and returns the row that reads `body`.
    private func openNotice(reading body: String) throws -> XCUIElement {
        app.typeKey("i", modifierFlags: .command)
        _ = require(notificationRowQuery().firstMatch, "notifications popover rows")
        let rows = notificationRows()
        return try XCTUnwrap(rows.first { spoken($0).contains(body) }, "no row reads “\(body)”: \(rows.map(spoken))")
    }

    /// Runs `command`, which writes a process id to the fixture file `file`, and returns that id.
    /// 0, 1 and negative numbers fail the test: `kill` reads them as launchd or whole groups of processes.
    private func pid(from command: String, in terminal: Terminal, file: String) throws -> Int {
        _ = try settledText(terminal)
        _ = try socket.call("surface.send_text", ["surface_id": terminal.surface, "text": command + "\n"])
        var found: Int?
        XCTAssertTrue(waitUntil(10) {
            found = (try? String(contentsOf: fixture.url(file), encoding: .utf8))
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return found != nil
        }, "no process id in \(file)")
        let id = try XCTUnwrap(found)
        guard id > 1 else { throw WalkthroughError("\(file) holds \(id), which is not the id of one ordinary process") }
        return id
    }

    /// Kills process `pid` if `ps` prints exactly `expected` (a quoted shell word) for `columns`, and
    /// stops the test if not. One command checks and kills, so the id cannot pass to another process
    /// while the test waits in between. It runs in a terminal because the test runner's sandbox does
    /// not allow `ps`.
    private func killProcess(_ pid: Int, from terminal: Terminal, ifPS columns: String, reads expected: String) throws {
        let answer = fixture.url("killed-\(pid)")
        let ps = "$(ps -ww -o \(columns) -p \(pid))"
        _ = try socket.call("surface.send_text", [
            "surface_id": terminal.surface,
            "text": "want=\(expected); if [ -n \"$want\" ] && [ \"\(ps)\" = \"$want\" ] && kill -9 \(pid); then echo killed; "
                + "else echo \"wanted: $want, found: \(ps)\"; fi > '\(answer.path).part'; mv '\(answer.path).part' '\(answer.path)'\n",
        ])
        XCTAssertTrue(waitUntil(10) { FileManager.default.fileExists(atPath: answer.path) }, "no answer about process \(pid)")
        let result = try String(contentsOf: answer, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard result == "killed" else {
            throw WalkthroughError("process \(pid) is not the one this test started, or could not be killed: \(result)")
        }
    }

    private func surfaces(in workspace: String) throws -> [String] {
        let list = try socket.call("surface.list", ["workspace_id": workspace])
        return (list["surfaces"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    private func reportWorkingAgent(_ terminal: Terminal, session: String, pid: Int?) throws {
        var report: [String: Any] = ["workspace_id": terminal.workspace, "surface_id": terminal.surface,
                                     "state": "working", "provider": "codex", "session_id": session]
        report["pid"] = pid
        _ = try socket.call("surface.report_agent_state", report)
    }

    private func writeProjectConfig(command: String) throws {
        try fixture.write("""
        {
          "commands": [{ "name": "Walkthrough deploy", "description": "Synthetic command", "command": "\(command)" }],
          "recipes": [{ "name": "Walkthrough recipe", "description": "Synthetic recipe", "prompt": "walkthrough recipe prompt" }]
        }
        """, to: "project/programa.json")
    }

    private func runPaletteEntry(_ name: String) {
        app.typeKey("p", modifierFlags: [.command, .shift])
        app.typeText(name)
        let first = element("CommandPaletteResultRow.0")
        XCTAssertTrue(waitUntil(8) { first.exists && spoken(first).contains(name) },
                      "palette did not offer \(name): \(spoken(first))")
        app.typeKey(.return, modifierFlags: [])
    }

    private func notificationCount() -> Int {
        let list = try? socket.call("notification.list", [:])
        return (list?["notifications"] as? [Any])?.count ?? 0
    }

    private func notificationRowQuery() -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "NotificationPopoverRow."))
    }

    private func notificationRows() -> [XCUIElement] {
        notificationRowQuery().allElementsBoundByIndex
    }
}
