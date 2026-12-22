import AppKit
import Darwin
import XCTest

/// Shared harness for the keyboard and VoiceOver walkthroughs. Each walkthrough drives the real app
/// on synthetic data: fixture Git repositories under a temporary root, a synthetic Engine for
/// review history, the app's control socket and its bundled `programa` CLI. Nothing touches a
/// live agent, the network or the user's Engine.
class WalkthroughUITestCase: XCTestCase {
    private(set) var fixture: WalkthroughFixture!
    private(set) var app: XCUIApplication!
    private(set) var socket: WalkthroughSocket!
    private(set) var socketPath = ""
    private var step = 0
    /// Each gate's state when the walkthrough first launched the app, which keeps gates between runs.
    private var gatesAtStart: [String: String]?

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        fixture = try WalkthroughFixture()
        // The runner is sandboxed: it cannot write to /tmp or connect() to a socket there, but the
        // app is not sandboxed and can use the runner's own temporary directory.
        socketPath = (NSTemporaryDirectory() as NSString).appendingPathComponent("w-\(UUID().uuidString.prefix(8)).sock")
        try? FileManager.default.removeItem(atPath: socketPath)
    }

    override func tearDown() {
        socket?.close()
        app?.terminate()
        fixture?.remove()
        try? FileManager.default.removeItem(atPath: socketPath)
        super.tearDown()
    }

    /// Launches the app with full keyboard access, text in `language` and an open control socket.
    /// `storedSocketMode` leaves the socket choice shown in Settings to the app's saved preference and
    /// opens the socket for this launch only. `asPerson` leaves out the test flag, so the app starts as
    /// it does for a person: with its first-launch steps and background services.
    @discardableResult
    func launchApp(environment: [String: String] = [:], arguments: [String] = [], language: String = "en",
                   storedSocketMode: Bool = false, asPerson: Bool = false) throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-AppleLanguages", "(\(language))",
            "-AppleKeyboardUIMode", "2",
            "-reviewPanel", "agentsToo",
        ] + (storedSocketMode ? [] : ["-socketControlMode", "allowAll"]) + arguments
        if storedSocketMode { app.launchEnvironment["PROGRAMA_SOCKET_MODE"] = "allowAll" }
        if !asPerson { app.launchEnvironment["PROGRAMA_UI_TEST_MODE"] = "1" }
        app.launchEnvironment["PROGRAMA_TAG"] = "ui-walkthrough-\(UUID().uuidString.prefix(8))"
        app.launchEnvironment["PROGRAMA_SOCKET_PATH"] = socketPath
        app.launchEnvironment["PROGRAMA_ALLOW_SOCKET_OVERRIDE"] = "1"
        app.launchEnvironment["PROGRAMA_DISABLE_SESSION_RESTORE"] = "1"
        for (key, value) in environment { app.launchEnvironment[key] = value }
        app.launch()
        if !app.wait(for: .runningForeground, timeout: 12) {
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 6), "app did not reach the foreground")
        }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10), "no main window")
        self.app = app
        let socket = WalkthroughSocket(path: socketPath)
        try socket.connect(timeout: 20)
        self.socket = socket
        if gatesAtStart == nil { gatesAtStart = try gateStates() }
        return app
    }

    // MARK: Socket conveniences

    struct Terminal {
        let workspace: String
        let surface: String
    }

    /// A new workspace whose terminal starts in `directory`; selected so its shell starts.
    func openWorkspace(_ directory: URL, title: String) throws -> Terminal {
        let result = try socket.call("workspace.create", ["cwd": directory.path, "title": title])
        let workspace = try XCTUnwrap(result["workspace_id"] as? String, "workspace.create: \(result)")
        let surface = try XCTUnwrap(result["surface_id"] as? String, "workspace.create: \(result)")
        _ = try socket.call("workspace.select", ["workspace_id": workspace])
        return Terminal(workspace: workspace, surface: surface)
    }

    func selectWorkspace(_ terminal: Terminal) throws {
        _ = try socket.call("workspace.select", ["workspace_id": terminal.workspace])
    }

    /// Screen text of a terminal, once it stops changing, so later reads can prove nothing arrived.
    /// Throws when the text stays empty or keeps changing: neither proves anything.
    func settledText(_ terminal: Terminal, timeout: TimeInterval = 10) throws -> String {
        var last = try terminalText(terminal)
        var stableSince = Date()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            let next = try terminalText(terminal)
            if next != last {
                last = next
                stableSince = Date()
            } else if Date().timeIntervalSince(stableSince) >= 1.5, !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return next
            }
        }
        attach(last, named: "terminal text that never settled")
        throw WalkthroughError("terminal \(terminal.surface) had \(last.isEmpty ? "no text" : "changing text") for \(Int(timeout)) s")
    }

    func terminalText(_ terminal: Terminal) throws -> String {
        let result = try socket.call("surface.read_text", ["surface_id": terminal.surface])
        return (result["text"] as? String ?? "")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// No approval gate was opened or settled since the first launch: nothing in the walkthrough
    /// granted or recorded an approval.
    func assertNoApprovalRecorded(file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try XCTUnwrap(gatesAtStart, "the app was never launched", file: file, line: line)
        let changed = try gateStates().filter { before[$0.key] != $0.value }
        XCTAssertTrue(changed.isEmpty, "an approval gate was recorded: \(changed)", file: file, line: line)
    }

    private func gateStates() throws -> [String: String] {
        let result = try socket.call("gate.list", ["limit": 200])
        let gates = try XCTUnwrap(result["gates"] as? [[String: Any]], "gate.list has no gates list: \(result)")
        return try Dictionary(uniqueKeysWithValues: gates.map { gate in
            (try XCTUnwrap(gate["id"] as? String, "\(gate)"), try XCTUnwrap(gate["state"] as? String, "\(gate)"))
        })
    }

    // MARK: Accessibility tree

    /// Background workspaces can stay mounted, so prefer the match the user can actually reach.
    func element(_ identifier: String) -> XCUIElement {
        visible(app.descendants(matching: .any).matching(identifier: identifier))
    }

    /// First element whose label or value contains `text`, preferring a hittable one.
    func element(containing text: String) -> XCUIElement {
        let predicate = Self.textPredicate(text)
        return visible(app.descendants(matching: .any).matching(predicate))
    }

    func visible(_ query: XCUIElementQuery) -> XCUIElement {
        let matches = query.allElementsBoundByIndex
        if matches.count > 1, let reachable = matches.first(where: { $0.isHittable }) { return reachable }
        return query.firstMatch
    }

    func elements(containing text: String) -> [XCUIElement] {
        let predicate = Self.textPredicate(text)
        return app.descendants(matching: .any).matching(predicate).allElementsBoundByIndex
    }

    /// Matches `text` in a label, or in the value of a text element. A value can be a number
    /// (a slider, a scroll bar), and `CONTAINS` on a number throws inside the app and kills it.
    static func textPredicate(_ text: String) -> NSPredicate {
        let textTypes = [XCUIElement.ElementType.staticText, .textView, .textField].map { NSNumber(value: $0.rawValue) }
        return NSPredicate(format: "label CONTAINS %@ OR (elementType IN %@ AND value CONTAINS %@)", text, textTypes, text)
    }

    func require(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 10,
                 file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        if !element.waitForExistence(timeout: timeout) {
            attachHierarchy("missing \(what)")
            XCTFail("Missing \(what)", file: file, line: line)
        }
        return element
    }

    func requireText(_ text: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        _ = require(element(containing: text), "text “\(text)”", timeout: timeout, file: file, line: line)
    }

    func requireAbsent(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        if element(containing: text).exists {
            attachHierarchy("unexpected \(text)")
            XCTFail("Unexpected text “\(text)” in the accessibility tree", file: file, line: line)
        }
    }

    func spoken(_ element: XCUIElement) -> String {
        [element.label, (element.value as? String) ?? ""].filter { !$0.isEmpty }.joined(separator: " | ")
    }

    func hasKeyboardFocus(_ element: XCUIElement) -> Bool {
        (element.value(forKey: "hasKeyboardFocus") as? Bool) == true
    }

    /// Records a focus miss without stopping, so one keyboard gap does not hide the later steps.
    func expectFocus(_ element: XCUIElement, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        guard !hasKeyboardFocus(element) else { return }
        let keepGoing = continueAfterFailure
        continueAfterFailure = true
        XCTFail("\(message): focus is not on \(spoken(element))", file: file, line: line)
        continueAfterFailure = keepGoing
    }

    /// Opens a SwiftUI `DisclosureGroup` titled `title` and waits for `child` to appear. Its
    /// accessibility element spans the whole title, but only the chevron near its leading edge
    /// toggles it, so the click lands there.
    func expandDisclosure(_ title: String, revealing child: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        if child.exists { return }
        let triangle = visible(app.disclosureTriangles.matching(NSPredicate(format: "label == %@", title)))
        _ = require(triangle, "disclosure “\(title)”", file: file, line: line)
        // The frame starts left of the panel; the chevron sits about 26 pt in.
        for offset in [26.0, 22.0, 30.0, 18.0, 34.0] {
            triangle.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: offset, dy: 0)).click()
            if child.waitForExistence(timeout: 1.5) { return }
        }
        attachHierarchy("disclosure \(title)")
        XCTFail("Could not expand “\(title)”: \(spoken(triangle))", file: file, line: line)
    }

    /// Tabs to `target`. A miss is recorded as a failure, with the focus order on the way, and the
    /// walkthrough continues by pointer so the later steps still report.
    @discardableResult
    func requireKeyboardReach(_ target: XCUIElement, _ what: String, maxPresses: Int = 14,
                              file: StaticString = #filePath, line: UInt = #line) -> Bool {
        var order: [String] = []
        for _ in 0..<maxPresses where !hasKeyboardFocus(target) {
            app.typeKey(.tab, modifierFlags: [])
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true"))
                .allElementsBoundByIndex.map { "\($0.elementType.rawValue) \(spoken($0))" }
            order.append(focused.joined(separator: " / "))
        }
        attach(order.joined(separator: "\n"), named: "focus order to \(what)")
        guard hasKeyboardFocus(target) else {
            attachHierarchy("keyboard reach \(what)")
            let keepGoing = continueAfterFailure
            continueAfterFailure = true
            XCTFail("Tab never reached \(what). Focus stops: \(order)", file: file, line: line)
            continueAfterFailure = keepGoing
            return false
        }
        return true
    }

    /// Scrolls `container` until `element` can be clicked; SwiftUI scroll views clip their rows.
    /// Clicks `element` after scrolling it into the smallest scroll view that holds it: a click
    /// on a row clipped by its scroll view lands on whatever is drawn there instead.
    func revealAndClick(_ element: XCUIElement) {
        let scroller = app.scrollViews.containing(.any, identifier: element.identifier).allElementsBoundByIndex
            .min { $0.frame.height < $1.frame.height }
        if !element.identifier.isEmpty, let scroller { reveal(element, within: scroller) }
        element.click()
    }

    /// Scroll direction is not assumed: a step that moves the element further out flips it. A step
    /// is at most half the visible height, so a control up to that tall cannot be stepped over.
    func reveal(_ element: XCUIElement, within container: XCUIElement) {
        var sign: CGFloat = -1
        for _ in 0..<15 where element.exists && container.exists && !container.frame.contains(element.frame) {
            let distance = { abs(element.frame.midY - container.frame.midY) }
            let before = distance()
            let below = element.frame.midY > container.frame.midY
            let step = min(60, container.frame.height / 2)
            container.scroll(byDeltaX: 0, deltaY: (below ? 1 : -1) * sign * step)
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            if distance() > before { sign = -sign }
        }
    }

    // MARK: Window size

    /// Drags the main window's bottom-right corner once, by the difference to `width`. The app's
    /// minimum window size still applies.
    func dragMainWindow(toWidth width: CGFloat) {
        let window = app.windows.firstMatch
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -2, dy: -2))
        corner.press(forDuration: 0.2, thenDragTo: corner.withOffset(CGVector(dx: width - window.frame.width, dy: 0)))
    }

    /// Leaves the main window `width` points wide. macOS can reopen the app at the size an earlier
    /// test left. The first press may only close an open popover, so the drag is repeated.
    func setMainWindowWidth(_ width: CGFloat) {
        let window = app.windows.firstMatch
        for _ in 0..<3 where window.exists && abs(window.frame.width - width) > 4 {
            dragMainWindow(toWidth: width)
        }
        if window.exists { attach("window width \(window.frame.width), wanted \(width)", named: "window width") }
    }

    // MARK: Evidence

    /// Keeps a screenshot of the main window (or `element`) in the result bundle.
    func capture(_ name: String, _ element: XCUIElement? = nil) {
        keep((element ?? app.windows.firstMatch).screenshot(), name)
    }

    /// Keeps a screenshot that was already taken in the result bundle.
    func keep(_ shot: XCUIScreenshot, _ name: String) {
        step += 1
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = String(format: "%02d-%@", step, name)
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func attachHierarchy(_ name: String) {
        guard let app else { return }
        let attachment = XCTAttachment(string: app.debugDescription)
        attachment.name = "hierarchy: \(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        shot.name = "screen: \(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func attach(_ text: String, named name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func waitUntil(_ timeout: TimeInterval, _ condition: () throws -> Bool) rethrows -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if try condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return try condition()
    }
}

struct WalkthroughError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Fixture files and repositories

final class WalkthroughFixture {
    let root: URL

    init() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("programa-walk-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = base.resolvingSymlinksInPath()
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    func write(_ text: String, to path: String) throws {
        let target = url(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: target, atomically: true, encoding: .utf8)
    }

    /// Git itself rather than the `/usr/bin/git` xcrun shim, which needs more than the runner's sandbox allows.
    private static let gitPath: String = {
        var candidates: [String] = []
        if let developer = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] { candidates.append("\(developer)/usr/bin/git") }
        candidates += ["/Applications/Xcode.app/Contents/Developer/usr/bin/git",
                       "/Library/Developer/CommandLineTools/usr/bin/git", "/opt/homebrew/bin/git", "/usr/bin/git"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/git"
    }()

    @discardableResult
    func git(_ directory: URL, _ args: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.gitPath)
        process.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
        process.currentDirectoryURL = directory
        process.arguments = ["-c", "user.name=Walkthrough", "-c", "user.email=walkthrough@example.invalid",
                             "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false"] + args
        let result = try finish(process)
        guard result.status == 0 else {
            throw WalkthroughError("git \(args.joined(separator: " ")) exited \(result.status): \(result.stderr)")
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A repository whose `main` holds `src/example.swift` (26 numbered lines tagged `marker`) and
    /// whose checked-out `feature` branch adds one more commit, so a branch review has a diff.
    func makeRepository(_ name: String, marker: String) throws -> URL {
        let repo = url("repos/\(name)")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("src"), withIntermediateDirectories: true)
        try git(repo, "init", "-q")
        try (1...26).map { "// \(marker) \($0)" }.joined(separator: "\n")
            .write(to: repo.appendingPathComponent("src/example.swift"), atomically: true, encoding: .utf8)
        try git(repo, "add", "src/example.swift")
        try git(repo, "commit", "-qm", "\(marker): base")
        try git(repo, "checkout", "-qb", "feature")
        try "Synthetic change for the \(marker) walkthrough.\n"
            .write(to: repo.appendingPathComponent("src/notes.md"), atomically: true, encoding: .utf8)
        try git(repo, "add", "src/notes.md")
        try git(repo, "commit", "-qm", "\(marker): feature")
        return repo
    }

    func head(_ repo: URL) throws -> String { try git(repo, "rev-parse", "HEAD") }

    /// Branches, tags, remotes and the index state, to prove a walkthrough did not commit, merge
    /// or stage. The app's own turn checkpoints live under `refs/programa/` and are left out.
    func refState(_ repo: URL) throws -> String {
        try [git(repo, "for-each-ref", "--format=%(refname) %(objectname)", "refs/heads", "refs/tags", "refs/remotes"),
             git(repo, "rev-parse", "HEAD"),
             git(repo, "status", "--porcelain=v1", "--untracked-files=all")].joined(separator: "\n")
    }

    /// The bundled CLI of the app under test.
    var cliPath: String? {
        let bundles = [Bundle(for: WalkthroughFixture.self).bundleURL, Bundle.main.bundleURL]
        var directories: [String] = []
        let env = ProcessInfo.processInfo.environment
        if let built = env["BUILT_PRODUCTS_DIR"] { directories.append(built) }
        if let host = env["TEST_HOST"] {
            directories.append(URL(fileURLWithPath: host).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().path)
        }
        for bundle in bundles {
            let parts = bundle.standardizedFileURL.path.split(separator: "/")
            if let index = parts.firstIndex(of: "Products"), index + 1 < parts.count {
                directories.append("/" + parts.prefix(index + 2).joined(separator: "/"))
            }
        }
        for directory in directories {
            let apps = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [])
                .filter { $0.hasSuffix(".app") && !$0.contains("UITests") }.sorted()
            for app in apps {
                let path = "\(directory)/\(app)/Contents/Resources/bin/programa"
                if FileManager.default.isExecutableFile(atPath: path) { return path }
            }
        }
        return nil
    }

    struct CommandResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    func run(_ executable: String, _ args: [String], stdin: String? = nil) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        return try finish(process, stdin: stdin)
    }

    /// Runs `process` to its end. Both pipes are read as the child writes, so neither can fill up
    /// and block it, and a child that outlives `timeout` is killed.
    private func finish(_ process: Process, stdin: String? = nil, timeout: TimeInterval = 60) throws -> CommandResult {
        final class Output { var data = Data() }
        let input = Pipe()
        let pipes = (out: Pipe(), err: Pipe())
        let outputs = (out: Output(), err: Output())
        process.standardInput = input
        process.standardOutput = pipes.out
        process.standardError = pipes.err
        let pending = DispatchGroup()
        pending.enter()
        process.terminationHandler = { _ in pending.leave() }
        do { try process.run() } catch {
            pending.leave() // a group released while entered crashes the runner
            throw error
        }
        for (pipe, output) in [(pipes.out, outputs.out), (pipes.err, outputs.err)] {
            DispatchQueue.global().async(group: pending) { output.data = pipe.fileHandleForReading.readDataToEndOfFile() }
        }
        if let stdin { input.fileHandleForWriting.write(Data(stdin.utf8)) }
        try input.fileHandleForWriting.close()
        guard pending.wait(timeout: .now() + timeout) == .success else {
            kill(process.processIdentifier, SIGKILL)
            throw WalkthroughError("\(process.executableURL?.lastPathComponent ?? "process") \((process.arguments ?? []).joined(separator: " ")) did not finish in \(Int(timeout)) s")
        }
        return CommandResult(status: process.terminationStatus,
                             stdout: String(decoding: outputs.out.data, as: UTF8.self),
                             stderr: String(decoding: outputs.err.data, as: UTF8.self))
    }
}

// MARK: - Synthetic Engine

/// A stand-in for Engine's `independent-review.ts findings` read path. The app runs it exactly as
/// it runs the installed Engine (`PROGRAMA_UI_TEST_ENGINE_ROOT`); it answers from canned JSON per
/// repository and logs every call so a test can show the app only ever read history.
struct WalkthroughEngine {
    let root: URL

    init(fixture: WalkthroughFixture) throws {
        root = fixture.url("engine")
        let files = FileManager.default
        try files.createDirectory(at: root.appendingPathComponent("src/scripts"), withIntermediateDirectories: true)
        try files.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try "// synthetic\n".write(to: root.appendingPathComponent("src/scripts/independent-review.ts"), atomically: true, encoding: .utf8)
        try "\n".write(to: root.appendingPathComponent("src/bunfig.toml"), atomically: true, encoding: .utf8)
        let script = """
        #!/bin/sh
        root='\(root.path)'
        author=''
        detail=''
        prev=''
        for arg in "$@"; do
          case "$prev" in
            --author) author="$arg" ;;
            --detail) detail="$arg" ;;
          esac
          prev="$arg"
        done
        repo=$(basename "$(pwd -P)")
        printf '%s\\t%s\\n' "$repo" "$*" >> "$root/calls.log"
        file="$root/responses/$repo/$author.json"
        if [ -n "$detail" ]; then file="$root/responses/$repo/$author-$detail.json"; fi
        [ -f "$file" ] || exit 3
        cat "$file"
        """
        try script.write(to: root.appendingPathComponent("bin/bun.source"), atomically: true, encoding: .utf8)
    }

    private var bun: String { root.appendingPathComponent("bin/bun").path }

    /// Shell command that turns `bin/bun.source` into the executable `bin/bun`. Files the
    /// sandboxed runner writes carry `com.apple.quarantine`, which the runner cannot remove and
    /// which stops the app from running them, so a shell inside the app writes the executable.
    var installCommand: String {
        let source = root.appendingPathComponent("bin/bun.source").path
        return "cat '\(source)' > '\(bun)' && chmod 755 '\(bun)'"
    }

    /// The executable exists and carries no quarantine attribute.
    var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: bun) && !Self.xattrNames(bun).contains("com.apple.quarantine")
    }

    /// Extended attributes on `bin/bun` and the calls the app made, for a failure report.
    var report: String {
        "bin/bun attributes: \(Self.xattrNames(bun).joined(separator: ", "))\n\ncalls.log:\n" + calls.joined(separator: "\n")
    }

    private static func xattrNames(_ path: String) -> [String] {
        let size = listxattr(path, nil, 0, 0)
        guard size > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: size)
        guard listxattr(path, &buffer, size, 0) == size else { return [] }
        return buffer.split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
    }

    var environment: [String: String] { ["PROGRAMA_UI_TEST_ENGINE_ROOT": root.path] }

    func respond(repo: String, author: String, detail: String? = nil, _ object: [String: Any]) throws {
        let directory = root.appendingPathComponent("responses/\(repo)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = detail.map { "\(author)-\($0).json" } ?? "\(author).json"
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    /// One line per call: the repository folder name, a tab, then the arguments.
    var calls: [String] {
        ((try? String(contentsOf: root.appendingPathComponent("calls.log"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }
}

// MARK: - Control socket client

enum WalkthroughSocketError: Error, CustomStringConvertible {
    case transport(String)
    case rpc(code: String, message: String)

    var description: String {
        switch self {
        case .transport(let message): return "socket: \(message)"
        case .rpc(let code, let message): return "\(code): \(message)"
        }
    }
}

/// Line-delimited JSON over the app's Unix control socket (see tests_v2/programa_client.py).
final class WalkthroughSocket {
    private let path: String
    private var descriptor: Int32 = -1
    private var buffer = Data()
    private var nextId = 1

    init(path: String) { self.path = path }

    deinit { close() }

    func connect(timeout: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeout)
        var lastError = "socket file never appeared at \(path)"
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) {
                let fd = socket(AF_UNIX, SOCK_STREAM, 0)
                guard fd >= 0 else { throw WalkthroughSocketError.transport("socket() failed") }
                var noSigPipe: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                var address = sockaddr_un()
                address.sun_family = sa_family_t(AF_UNIX)
                let bytes = Array(path.utf8) + [0]
                guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
                    throw WalkthroughSocketError.transport("socket path too long")
                }
                withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
                let result = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                if result == 0 {
                    descriptor = fd
                    return
                }
                lastError = "connect failed: errno \(errno)"
                Darwin.close(fd)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        throw WalkthroughSocketError.transport(lastError)
    }

    func close() {
        if descriptor >= 0 { Darwin.close(descriptor) }
        descriptor = -1
    }

    @discardableResult
    func call(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 20) throws -> [String: Any] {
        guard descriptor >= 0 else { throw WalkthroughSocketError.transport("not connected") }
        let id = nextId
        nextId += 1
        var line = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        line.append(0x0A)
        try line.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                guard sent > 0 else { throw WalkthroughSocketError.transport("send failed: errno \(errno)") }
                offset += sent
            }
        }
        let reply = try readLine(timeout: timeout)
        guard let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw WalkthroughSocketError.transport("not a JSON object: \(String(decoding: reply, as: UTF8.self))")
        }
        if object["ok"] as? Bool == true { return object["result"] as? [String: Any] ?? [:] }
        let error = object["error"] as? [String: Any]
        throw WalkthroughSocketError.rpc(code: error?["code"] as? String ?? "error",
                                         message: error?["message"] as? String ?? "\(object)")
    }

    private func readLine(timeout: TimeInterval) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                return line
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw WalkthroughSocketError.transport("timed out waiting for a reply") }
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min(remaining, 0.2) * 1000))
            guard ready > 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let count = recv(descriptor, &chunk, chunk.count, 0)
            guard count > 0 else { throw WalkthroughSocketError.transport("socket closed") }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }
}
