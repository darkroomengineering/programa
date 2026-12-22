import XCTest

/// Mobile Access after Programa was cut off, and full open access to the control socket: what each
/// screen asks, and that saying no, or not answering, leaves nothing granted.
///
/// No test here asks for a pairing code, so none is ever on screen: XCTest keeps its own screenshots of
/// a failing test, and a code is a live credential.
final class AccessReviewWalkthroughUITests: WalkthroughUITestCase {
    /// Set by scripts/run-phone-harness.sh after it paired a phone with this Mac.
    private static let pairedPhoneVariable = "PROGRAMA_PHONE_HARNESS_PAIRED"
    private let paused = "Mobile Access is paused."
    private let turnOn = "Turn On Mobile Access"
    private let clear = "Clear Permissions and Stay Offline"
    private let resume = "Resume Mobile Access"
    private let permissions = ["View Workspaces", "Control Workspaces", "Share Global Chat", "Allow Browsee Control"]

    // MARK: Interrupted review

    /// Programa is killed while a phone holds every permission. The next launch lists them and connects
    /// nothing. Killed again before an answer, and then quit without one, it still asks. Clearing leaves
    /// no permission in the saved settings and Mobile Access off after another launch.
    func testInterruptedReviewStaysPendingUntilDenied() throws {
        try requireDisposableRunner()
        try launchWithInterruptedAccess()
        var window = try openMobileAccess()
        requireReview(in: window)
        capture("review-after-crash", window)

        try crash()
        try relaunch()
        window = try openMobileAccess()
        requireReview(in: window)
        capture("review-after-second-crash", window)

        quit()
        try relaunch()
        window = try openMobileAccess()
        requireReview(in: window)
        XCTAssertEqual(try savedAccess()["controlWorkspaces"] as? Bool, true, "a review nobody answered changed the saved permissions")

        require(window.buttons[clear], clear).click()
        requireOff(window)
        capture("review-denied", window)
        try requireNothingGranted(enabled: false)

        quit()
        try relaunch()
        window = try openMobileAccess()
        requireOff(window)
        capture("still-off-after-relaunch", window)
        try requireNothingGranted(enabled: false)
    }

    /// Resuming turns the connection back on, but this Mac no longer knows the phone in the saved
    /// settings, so its permissions do not come back. Turning Mobile Access off asks first, does nothing
    /// on Cancel, and lasts.
    func testResumingAReviewGrantsNothingToAnUnknownPhone() throws {
        try requireDisposableRunner()
        try launchWithInterruptedAccess()
        var window = try openMobileAccess()
        requireReview(in: window)
        require(window.buttons[resume], resume).click()
        _ = require(window.buttons["Pair a Phone…"], "Pair a Phone…", timeout: 60)
        requireNoPhone(in: window)
        capture("review-resumed", window)
        try requireNothingGranted(enabled: true)

        window.buttons["Turn Off"].click()
        answer("Turn off mobile access on this Mac?", with: "Cancel", in: window)
        XCTAssertTrue(window.buttons["Pair a Phone…"].exists, "Cancel turned Mobile Access off")
        window.buttons["Turn Off"].click()
        answer("Turn off mobile access on this Mac?", with: "Turn Off", in: window)
        requireOff(window, timeout: 30)
        capture("turned-off", window)

        quit()
        try relaunch()
        window = try openMobileAccess()
        requireOff(window)
        try requireNothingGranted(enabled: false)
    }

    /// Removes the phone that scripts/run-phone-harness.sh paired. Cancel keeps it; Remove Access takes
    /// it and its permissions off the list, and neither is back after a relaunch.
    func testRemovedPhoneStaysGone() throws {
        try requireDisposableRunner()
        try XCTSkipUnless(ProcessInfo.processInfo.environment[Self.pairedPhoneVariable] == "1",
                          "Needs a paired phone; scripts/run-phone-harness.sh pairs one")
        try relaunch()
        var window = try openMobileAccess()
        let remove = window.buttons["Remove Access"]
        XCTAssertTrue(waitUntil(60) { remove.exists || window.buttons[resume].exists }, "no paired phone and no review of one")
        // The harness ends the app without quitting it, so the pairing comes back as a review.
        if !remove.exists { window.buttons[resume].click() }
        _ = require(remove, "Remove Access", timeout: 60)
        XCTAssertTrue(row("Paired Device", in: window).exists, "the phone is not listed")
        capture("phone-paired", window)

        remove.click()
        answer("Remove access for this device?", with: "Cancel", in: window)
        XCTAssertTrue(remove.exists, "Cancel removed the phone")
        remove.click()
        answer("Remove access for this device?", with: "Remove Access", in: window)
        _ = require(window.buttons["Pair a Phone…"], "Pair a Phone…", timeout: 60)
        requireNoPhone(in: window)
        capture("phone-removed", window)
        try requireNothingGranted(enabled: true)

        quit()
        try relaunch()
        window = try openMobileAccess()
        _ = require(window.buttons["Pair a Phone…"], "Pair a Phone… after a relaunch", timeout: 60)
        requireNoPhone(in: window)
        capture("phone-still-gone", window)
        try requireNothingGranted(enabled: true)
        window.buttons["Turn Off"].click()
        answer("Turn off mobile access on this Mac?", with: "Turn Off", in: window)
        requireOff(window, timeout: 30)
    }

    // MARK: Full open access

    /// Full open access to the control socket asks first. Cancel keeps the mode, also after a relaunch;
    /// confirming switches it and shows the warning until another mode is chosen.
    func testFullOpenAccessNeedsApproval() throws {
        try requireDisposableRunner()
        let question = "Enable full open access?"
        let warning = "Warning: Full open access makes the control socket"
        try launchApp(arguments: Self.quitsWithoutAsking, storedSocketMode: true)
        try restoreAfterTest(savedMode: try askApp("mode"))
        var window = try openSettings(at: "automation")
        let mode = try selectedMode(in: window)
        XCTAssertFalse(mode.hasPrefix("Full open access"), "full open access is already on")

        modeButton("Full open access", in: window).click()
        answer(question, with: "Cancel", in: window, showing: "open-access-question")
        XCTAssertEqual(try selectedMode(in: window), mode, "Cancel changed the mode")
        requireAbsent(warning)
        capture("open-access-denied", window)

        quit()
        try launchApp(arguments: Self.quitsWithoutAsking, storedSocketMode: true)
        window = try openSettings(at: "automation")
        XCTAssertEqual(try selectedMode(in: window), mode, "the mode changed after a relaunch")

        modeButton("Full open access", in: window).click()
        answer(question, with: "Enable Full Open Access", in: window)
        XCTAssertTrue(waitUntil(5) { (try? selectedMode(in: window))?.hasPrefix("Full open access") == true }, "approval did not switch the mode")
        requireText(warning)
        capture("open-access-approved", window)

        modeButton(mode, in: window).click()
        XCTAssertTrue(waitUntil(5) { (try? selectedMode(in: window)) == mode }, "the first mode did not come back")
        requireAbsent(warning)
    }

    /// Puts the saved socket mode back however the test ends, and fails if it did not take. It writes the
    /// preference from a new launch, because the test can stop with the app closed or a question open.
    /// Throws, before the test changes anything, for a value that is none of the app's modes.
    private func restoreAfterTest(savedMode: String) throws {
        // The raw values of SocketControlMode.
        guard ["unset", "off", "programaOnly", "automation", "password", "allowAll"].contains(savedMode) else {
            throw WalkthroughError("the saved socket mode is not one the app knows: \(savedMode)")
        }
        addTeardownBlock { [self] in
            do {
                try launchApp(arguments: Self.quitsWithoutAsking, storedSocketMode: true)
                XCTAssertEqual(try askApp("restore-mode", savedMode), savedMode, "the saved socket mode was not put back")
            } catch {
                XCTFail("the saved socket mode was not put back: \(error)")
            }
        }
    }

    private func modeButton(_ name: String, in window: XCUIElement) -> XCUIElement {
        require(window.radioButtons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch, "mode “\(name)”")
    }

    private func selectedMode(in window: XCUIElement) throws -> String {
        let modes = try readPane(window).controls.filter { $0.type == .radioButton }
        let selected = modes.filter { ["1", "true"].contains($0.value) }
        XCTAssertEqual(selected.count, 1, "selected modes: \(modes.map { "\($0.name)=\($0.value)" })")
        return try XCTUnwrap(selected.first).name
    }

    // MARK: Mobile Access screens

    private func openMobileAccess() throws -> XCUIElement {
        try openSettings(at: "integrations.iphoneConnection")
    }

    private func requireReview(in window: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        requireText(paused, file: file, line: line)
        for name in permissions { _ = require(row(name, in: window), "“\(name)” in the review", file: file, line: line) }
        XCTAssertTrue(window.buttons[resume].exists && window.buttons[clear].exists, "the review offers both answers", file: file, line: line)
        for name in ["Pair a Phone…", "Remove Access", turnOn] {
            XCTAssertFalse(window.buttons[name].exists, "“\(name)” shows before the review is answered", file: file, line: line)
        }
    }

    private func requireOff(_ window: XCUIElement, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        _ = require(window.buttons[turnOn], turnOn, timeout: timeout, file: file, line: line)
        XCTAssertFalse(window.buttons["Turn Off"].exists, "Mobile Access is still on", file: file, line: line)
        requireAbsent(paused, file: file, line: line)
        requireNoPhone(in: window, file: file, line: line)
    }

    private func requireNoPhone(in window: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(window.buttons["Remove Access"].exists, "a phone is still listed", file: file, line: line)
        for name in ["Paired Device"] + permissions {
            XCTAssertFalse(row(name, in: window).exists, "“\(name)” is still listed", file: file, line: line)
        }
    }

    private func row(_ name: String, in window: XCUIElement) -> XCUIElement {
        window.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", name, name)).firstMatch
    }

    /// Answers an alert or confirmation. Its buttons can share a name with the ones behind it.
    private func answer(_ question: String, with button: String, in window: XCUIElement, showing name: String? = nil,
                        file: StaticString = #filePath, line: UInt = #line) {
        requireText(question, file: file, line: line)
        if let name { capture(name, window) }
        let sheet = [window.sheets.firstMatch, app.dialogs.firstMatch].first { $0.exists }
        guard let sheet else {
            attachHierarchy(question)
            return XCTFail("“\(question)” is not in a sheet or dialog", file: file, line: line)
        }
        require(sheet.buttons[button], "“\(button)” under “\(question)”", file: file, line: line).click()
        XCTAssertTrue(waitUntil(5) { !element(containing: question).exists }, "“\(question)” did not close", file: file, line: line)
    }

    // MARK: Saved access and interruptions

    /// Starts Programa as if it had been killed while a phone held every permission. The settings are
    /// synthetic: they name a phone that never existed and hold no key.
    private func launchWithInterruptedAccess() throws {
        try relaunch()
        try restoreAfterTest(savedAccess: try askApp("read"))
        var saved: [String: Any] = ["repositoryIDs": [String: String](), "enabled": true, "pairingID": "walkthrough-phone",
                                    "sessionID": UUID().uuidString]
        for key in ["viewWorkspaces", "controlWorkspaces", "shareGlobalChat", "shareBrowserControl"] { saved[key] = true }
        let data = try JSONSerialization.data(withJSONObject: saved)
        _ = try askApp("save", data.hex)
        try crash()
        try relaunch()
    }

    /// Puts back the Mobile Access settings from before the test however it ends, so the next test does not
    /// find this one's phone waiting for a review, and fails if they did not take. Throws, before the test
    /// changes anything, for settings it could not write back.
    private func restoreAfterTest(savedAccess: String) throws {
        let hex = savedAccess == "unset" ? savedAccess : Data(base64Encoded: savedAccess)?.hex
        guard let hex else { throw WalkthroughError("the saved Mobile Access settings are not data: \(savedAccess)") }
        addTeardownBlock { [self] in
            do {
                try relaunch()
                XCTAssertEqual(try askApp("restore-access", hex), savedAccess, "the saved Mobile Access settings were not put back")
            } catch {
                XCTFail("the saved Mobile Access settings were not put back: \(error)")
            }
        }
    }

    private func relaunch() throws {
        try launchApp(arguments: Self.quitsWithoutAsking)
    }

    /// Kills the app, so it has no chance to record a clean exit.
    private func crash() throws {
        _ = try askApp("crash", waits: false)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 15), "the app survived")
    }

    /// Reads the saved settings and leaves Settings in front. The helper terminal is in the main window,
    /// which comes forward over Settings when the helper opens.
    private func savedAccess() throws -> [String: Any] {
        let answer = try askApp("read")
        _ = try openMobileAccess()
        let data = try XCTUnwrap(Data(base64Encoded: answer), "no saved Mobile Access settings")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func requireNothingGranted(enabled: Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        let saved = try savedAccess()
        XCTAssertEqual(saved["enabled"] as? Bool, enabled, "Mobile Access on", file: file, line: line)
        XCTAssertNil(saved["pairingID"], "a phone is still saved", file: file, line: line)
        for key in ["viewWorkspaces", "controlWorkspaces", "shareGlobalChat", "shareBrowserControl"] {
            XCTAssertNotEqual(saved[key] as? Bool, true, "\(key) is still granted", file: file, line: line)
        }
    }

    /// Runs one action on the app from a terminal inside it, because the test runner's sandbox may not
    /// signal it or read its preferences. The app is found by the control socket only this test uses, so
    /// no other copy of Programa can be touched. Throws when a preference could not be read: a value nobody
    /// could read is not the same as none, and only a value that was read can be put back.
    private func askApp(_ action: String, _ argument: String = "", waits: Bool = true) throws -> String {
        try fixture.write("""
        #!/bin/sh
        reply() { printf '%s\\n' "$1" > "$2.part"; mv "$2.part" "$2"; }
        app=$(/usr/sbin/lsof -t -- \(socketPath.shellQuoted))
        case "$app" in ''|*[!0-9]*) reply "error: socket owner '$app'" "$2"; exit 1 ;; esac
        path=$(ps -ww -o comm= -p "$app")
        case "$path" in *.app/Contents/MacOS/*) ;; *) reply "error: owner is $path" "$2"; exit 1 ;; esac
        id=$(defaults read "${path%/Contents/MacOS/*}/Contents/Info" CFBundleIdentifier)
        # A saved preference of the given type, "unset" for an app that has none, or an error. A failed
        # extraction does not say why, so the key is looked for among the top-level ones first.
        stored() {
          saved=$(defaults export "$id" - | plutil -convert xml1 -o - -) || { echo "error: preferences of $id cannot be read"; return; }
          case $(printf '%s\\n' "$saved" | grep -cxF "$(printf '\\t')<key>$1</key>") in
            0) echo unset ;;
            1)
              keypath=$(printf '%s' "$1" | sed 's/[.]/\\\\./g')
              printf '%s\\n' "$saved" | plutil -extract "$keypath" raw -expect "$2" -o - - 2>/dev/null ||
                echo "error: $1 of $id is saved but cannot be read" ;;
            *) echo "error: preferences of $id cannot be searched for $1" ;;
          esac
        }
        mode() { stored socketControlMode string; }
        access() { stored mobileChatCompanion.configuration data; }
        # Deletes a preference that was not there before, and nothing when what is there cannot be read.
        clear() { case "$2" in unset|error:*) ;; *) defaults delete "$id" "$1" ;; esac; }
        case "$1" in
          mode) reply "$(mode)" "$2" ;;
          restore-mode)
            if [ "$3" != unset ]; then defaults write "$id" socketControlMode -string "$3"
            else clear socketControlMode "$(mode)"; fi
            reply "$(mode)" "$2" ;;
          save) defaults write "$id" mobileChatCompanion.configuration -data "$3" && reply saved "$2" ;;
          read) reply "$(access)" "$2" ;;
          restore-access)
            # The app goes first, so it cannot save its own copy afterwards. That closes this terminal too.
            trap '' HUP
            kill -9 "$app"
            tries=0
            while kill -0 "$app" 2>/dev/null && [ "$tries" -lt 50 ]; do sleep 0.1; tries=$((tries + 1)); done
            if [ "$3" != unset ]; then defaults write "$id" mobileChatCompanion.configuration -data "$3"
            else clear mobileChatCompanion.configuration "$(access)"; fi
            reply "$(access)" "$2" ;;
          crash) kill -9 "$app" ;;
        esac
        """, to: "app.sh")
        let terminal = try openWorkspace(fixture.root, title: "Walkthrough helper")
        _ = try settledText(terminal)
        let answer = fixture.url("answer-\(UUID().uuidString.prefix(8))")
        let command = ["sh", fixture.url("app.sh").path, action, answer.path, argument].map(\.shellQuoted).joined(separator: " ")
        _ = try socket.call("surface.send_text", ["surface_id": terminal.surface, "text": command + "\n"])
        guard waits else { return "" }
        guard waitUntil(15, { FileManager.default.fileExists(atPath: answer.path) }) else {
            throw WalkthroughError("“\(action)” did not finish")
        }
        let text = try String(contentsOf: answer, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("error:") { throw WalkthroughError("“\(action)”: \(text)") }
        return text
    }
}

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

private extension String {
    /// One word of a shell command, whatever is in it.
    var shellQuoted: String { "'" + replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
