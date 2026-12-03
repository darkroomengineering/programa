import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// Copy validation and `worktreeSetup` decoding. The copier runs against real temp folders that
/// stand in for the main checkout and the new worktree.
final class WorktreeProvisioningTests: XCTestCase {
    private var root: URL!
    private var source: URL!
    private var destination: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = fm.temporaryDirectory.appendingPathComponent("worktree-provisioning-\(UUID().uuidString)")
        source = root.appendingPathComponent("repo")
        destination = root.appendingPathComponent("worktree")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
        try super.tearDownWithError()
    }

    private func write(_ text: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func copy(_ entries: [String]) -> WorktreeIgnoredFileCopier.Report {
        WorktreeIgnoredFileCopier.copy(entries: entries, sourceRoot: source.path, destinationRoot: destination.path)
    }

    func testRefusesUnsafePaths() {
        for raw in ["", "  ", "/etc/passwd", "~/secret", "../outside", "a/../../b", ".git/config", "a/.GIT/x", "."] {
            if case .success = WorktreeIgnoredFileCopier.normalizedRelativePath(raw) {
                XCTFail("\(raw) should be refused")
            }
        }
        XCTAssertEqual(try WorktreeIgnoredFileCopier.normalizedRelativePath("./apps//web/.env").get(), "apps/web/.env")
    }

    func testCopiesListedFilesAndFolders() throws {
        try write("A=1", to: source.appendingPathComponent(".env"))
        try write("B=2", to: source.appendingPathComponent("apps/web/.env.local"))
        try write("x", to: source.appendingPathComponent("secrets/one.key"))
        try write("y", to: source.appendingPathComponent("secrets/deep/two.key"))
        let report = copy([".env", "apps/web/.env.local", "secrets", "nope"])
        XCTAssertEqual(report.copiedFileCount, 4)
        XCTAssertEqual(report.missing, ["nope"])
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("apps/web/.env.local")), "B=2")
        XCTAssertTrue(fm.fileExists(atPath: destination.appendingPathComponent("secrets/deep/two.key").path))
    }

    func testNeverOverwritesExistingFile() throws {
        try write("new", to: source.appendingPathComponent(".env"))
        try write("keep", to: destination.appendingPathComponent(".env"))
        let report = copy([".env"])
        XCTAssertEqual(report.copiedFileCount, 0)
        XCTAssertEqual(report.skippedExistingCount, 1)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent(".env")), "keep")
    }

    func testRefusesSymlinkPointingOutsideTheRepository() throws {
        let outside = root.appendingPathComponent("outside.txt")
        try write("secret", to: outside)
        try fm.createSymbolicLink(at: source.appendingPathComponent(".env"), withDestinationURL: outside)
        let report = copy([".env"])
        XCTAssertEqual(report.copiedFileCount, 0)
        XCTAssertEqual(report.problems.map(\.path), [".env"])
        XCTAssertFalse(fm.fileExists(atPath: destination.appendingPathComponent(".env").path))
    }

    func testCopiesSymlinkPointingInsideTheRepository() throws {
        try write("A=1", to: source.appendingPathComponent("real.env"))
        try fm.createSymbolicLink(at: source.appendingPathComponent(".env"), withDestinationURL: source.appendingPathComponent("real.env"))
        XCTAssertEqual(copy([".env"]).copiedFileCount, 1)
    }

    func testSkipsSymlinksInsideListedFolder() throws {
        let outside = root.appendingPathComponent("outside.txt")
        try write("secret", to: outside)
        try write("ok", to: source.appendingPathComponent("cfg/a.txt"))
        try fm.createSymbolicLink(at: source.appendingPathComponent("cfg/link"), withDestinationURL: outside)
        let report = copy(["cfg"])
        XCTAssertEqual(report.copiedFileCount, 1)
        XCTAssertFalse(fm.fileExists(atPath: destination.appendingPathComponent("cfg/link").path))
    }

    func testDoesNotWriteThroughSymlinkInWorktree() throws {
        let elsewhere = root.appendingPathComponent("elsewhere")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: destination.appendingPathComponent("config"), withDestinationURL: elsewhere)
        try write("A=1", to: source.appendingPathComponent("config/.env"))
        let report = copy(["config/.env"])
        XCTAssertEqual(report.copiedFileCount, 0)
        XCTAssertEqual(report.problems.count, 1)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    func testLeavesOutFilesTheWorktreeDoesNotIgnore() throws {
        try write("A=1", to: source.appendingPathComponent("kept.txt"))
        try write("B=2", to: source.appendingPathComponent("loose.txt"))
        let report = WorktreeIgnoredFileCopier.copy(
            entries: ["kept.txt", "loose.txt"],
            sourceRoot: source.path,
            destinationRoot: destination.path,
            isIgnored: { $0 == "kept.txt" }
        )
        XCTAssertEqual(report.copiedFileCount, 1)
        XCTAssertEqual(report.problems.map(\.path), ["loose.txt"])
        XCTAssertFalse(fm.fileExists(atPath: destination.appendingPathComponent("loose.txt").path))
    }

    func testDecodesWorktreeSetupSection() throws {
        let json = #"{"worktreeSetup": {"copyIgnored": [".env"], "script": "bun install", "timeoutSeconds": 99999}}"#
        let file = try ProgramaConfigStore.decodeConfig(Data(json.utf8))
        XCTAssertEqual(file.worktreeSetup?.copyIgnored, [".env"])
        XCTAssertEqual(file.worktreeSetup?.script, "bun install")
        XCTAssertEqual(file.worktreeSetup?.timeoutSeconds, WorktreeSetupConfig.maxTimeoutSeconds)
    }

    func testInvalidSectionDoesNotCostTheRestOfTheFile() throws {
        let json = #"{"commands": [{"name": "t", "command": "ls"}], "worktreeSetup": {"copyIgnored": "nope"}}"#
        let file = try ProgramaConfigStore.decodeConfig(Data(json.utf8))
        XCTAssertNil(file.worktreeSetup)
        XCTAssertNotNil(file.worktreeSetupError)
        XCTAssertEqual(file.commands.count, 1)
    }

    func testPlanNeedsApprovalUntilTrusted() throws {
        try write(#"{"worktreeSetup": {"script": "echo hi"}}"#, to: source.appendingPathComponent("programa.json"))
        let trust = ProgramaDirectoryTrust(storePath: root.appendingPathComponent("trust.json").path)
        let global = root.appendingPathComponent("global.json").path
        guard case .needsApproval(let plan) = WorktreeProvisionPlanLoad.load(sourceRoot: source.path, trust: trust, globalConfigPath: global) else {
            return XCTFail("an untrusted config must need approval")
        }
        trust.trust(configPath: plan.configPath, digest: plan.digest)
        guard case .approved = WorktreeProvisionPlanLoad.load(sourceRoot: source.path, trust: trust, globalConfigPath: global) else {
            return XCTFail("a trusted config must be approved")
        }
        try write(#"{"worktreeSetup": {"script": "echo changed"}}"#, to: source.appendingPathComponent("programa.json"))
        guard case .needsApproval = WorktreeProvisionPlanLoad.load(sourceRoot: source.path, trust: trust, globalConfigPath: global) else {
            return XCTFail("an edited config must need approval again")
        }
    }
}
