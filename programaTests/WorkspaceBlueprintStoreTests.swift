import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class WorkspaceBlueprintStoreTests: XCTestCase {
    private var tempRoot: URL!
    private var repoRoot: URL!
    private var userBlueprintsDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-blueprints-\(UUID().uuidString)", isDirectory: true)
        tempRoot = base
        repoRoot = base.appendingPathComponent("demo-repo", isDirectory: true)
        userBlueprintsDir = base.appendingPathComponent("user-blueprints", isDirectory: true)
        try FileManager.default.createDirectory(at: repoRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userBlueprintsDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    private func writeFile(_ content: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    private func makeStore() -> WorkspaceBlueprintStore {
        WorkspaceBlueprintStore(userBlueprintsDirectoryURL: userBlueprintsDir)
    }

    // MARK: - Discovery

    func testDiscoversAcrossRepoDirectoryProgramaJsonAndUserDirectory() throws {
        let repoBlueprintURL = repoRoot
            .appendingPathComponent(".programa/blueprints/dev-server.json")
        try writeFile("""
        {
          "schemaVersion": 1,
          "name": "Dev Server",
          "description": "Boot local dev server",
          "icon": "bolt.fill",
          "mode": "terminal",
          "command": "bun run dev",
          "verifyCommand": "bun run test"
        }
        """, to: repoBlueprintURL)

        let programaJsonURL = repoRoot.appendingPathComponent("programa.json")
        try writeFile("""
        {
          // JSONC comments and trailing commas are supported
          "commands": [],
          "blueprints": [
            {
              "id": "fix-bug",
              "name": "Fix Bug Agent",
              "mode": "worktreeAgent",
              "provider": "claude",
              "baseBranch": "main",
              "layout": "agent-shell",
              "promptTemplate": "Investigate {{input}} on {{branch}} in {{repo}}",
              "verifyCommand": "swift test",
            },
          ],
        }
        """, to: programaJsonURL)

        let userBlueprintURL = userBlueprintsDir.appendingPathComponent("quick-codex.json")
        try writeFile("""
        {
          "id": "quick-codex",
          "name": "Quick Codex",
          "mode": "agent",
          "provider": "codex",
          "promptTemplate": "Review {{repo}}"
        }
        """, to: userBlueprintURL)

        let result = makeStore().discover(repoRoot: repoRoot.path)
        XCTAssertTrue(result.diagnostics.isEmpty, "Unexpected diagnostics: \(result.diagnostics)")
        XCTAssertEqual(Set(result.blueprints.map(\.id)), ["dev-server", "fix-bug", "quick-codex"])

        let devServer = try XCTUnwrap(result.blueprint(id: "dev-server"))
        XCTAssertEqual(devServer.source, .repo)
        XCTAssertEqual(devServer.mode, .terminal)
        XCTAssertEqual(devServer.icon, "bolt.fill")
        XCTAssertEqual(devServer.command, "bun run dev")
        XCTAssertEqual(devServer.verifyCommand, "bun run test")

        let fixBug = try XCTUnwrap(result.blueprint(id: "fix-bug"))
        XCTAssertEqual(fixBug.source, .repo)
        XCTAssertEqual(fixBug.mode, .worktreeAgent)
        XCTAssertEqual(fixBug.provider, .claude)
        XCTAssertEqual(fixBug.baseBranch, "main")
        XCTAssertEqual(fixBug.layout, "agent-shell")

        let quickCodex = try XCTUnwrap(result.blueprint(id: "quick-codex"))
        XCTAssertEqual(quickCodex.source, .user)
        XCTAssertEqual(quickCodex.mode, .agent)
        XCTAssertEqual(quickCodex.provider, .codex)
    }

    func testProgramaJsonWithoutBlueprintsKeyProducesNoDiagnostics() throws {
        try writeFile("""
        {
          "commands": [
            { "name": "Test", "command": "swift test" }
          ]
        }
        """, to: repoRoot.appendingPathComponent("programa.json"))

        let result = makeStore().discover(repoRoot: repoRoot.path)
        XCTAssertTrue(result.blueprints.isEmpty)
        XCTAssertTrue(result.diagnostics.isEmpty)
    }

    // MARK: - Precedence

    func testRepoOverridesUserOnSameIDWithoutErrorDiagnostic() throws {
        try writeFile("""
        {
          "id": "review",
          "name": "User Review",
          "mode": "agent",
          "provider": "codex",
          "promptTemplate": "User prompt"
        }
        """, to: userBlueprintsDir.appendingPathComponent("review.json"))

        try writeFile("""
        {
          "id": "review",
          "name": "Repo Review",
          "mode": "worktreeAgent",
          "provider": "claude",
          "promptTemplate": "Repo prompt for {{repo}}"
        }
        """, to: repoRoot.appendingPathComponent(".programa/blueprints/review.json"))

        let result = makeStore().discover(repoRoot: repoRoot.path)
        XCTAssertTrue(result.diagnostics.isEmpty, "Repo override should not emit error diagnostics: \(result.diagnostics)")
        XCTAssertEqual(result.blueprints.count, 1)

        let blueprint = try XCTUnwrap(result.blueprint(id: "review"))
        XCTAssertEqual(blueprint.source, .repo)
        XCTAssertEqual(blueprint.name, "Repo Review")
        XCTAssertEqual(blueprint.mode, .worktreeAgent)
        XCTAssertEqual(blueprint.provider, .claude)
    }

    func testProgramaJsonBlueprintAlsoOverridesUserBlueprint() throws {
        try writeFile("""
        {
          "id": "ship",
          "name": "User Ship",
          "mode": "terminal",
          "command": "echo user"
        }
        """, to: userBlueprintsDir.appendingPathComponent("ship.json"))

        try writeFile("""
        {
          "blueprints": [
            {
              "id": "ship",
              "name": "Repo Ship",
              "mode": "terminal",
              "command": "echo repo"
            }
          ]
        }
        """, to: repoRoot.appendingPathComponent("programa.json"))

        let result = makeStore().discover(repoRoot: repoRoot.path)
        XCTAssertTrue(result.diagnostics.isEmpty)
        let ship = try XCTUnwrap(result.blueprint(id: "ship"))
        XCTAssertEqual(ship.source, .repo)
        XCTAssertEqual(ship.name, "Repo Ship")
        XCTAssertEqual(ship.command, "echo repo")
    }

    func testStandaloneRepoBlueprintWinsOverDuplicateInProgramaJsonWithDiagnostic() throws {
        try writeFile("""
        {
          "id": "lint",
          "name": "Standalone Lint",
          "mode": "terminal",
          "command": "bun run lint"
        }
        """, to: repoRoot.appendingPathComponent(".programa/blueprints/lint.json"))

        try writeFile("""
        {
          "blueprints": [
            {
              "id": "lint",
              "name": "Embedded Lint",
              "mode": "terminal",
              "command": "echo embedded"
            }
          ]
        }
        """, to: repoRoot.appendingPathComponent("programa.json"))

        let result = makeStore().discover(repoRoot: repoRoot.path)
        XCTAssertEqual(result.blueprints.count, 1)
        XCTAssertEqual(result.blueprint(id: "lint")?.name, "Standalone Lint")
        XCTAssertTrue(result.diagnostics.contains(where: { $0.code == .duplicateID && $0.blueprintID == "lint" }))
    }

    // MARK: - Validation & Resilience

    func testRejectsPathTraversalSymlinkWhileLoadingValidSibling() throws {
        let secretOutside = tempRoot.appendingPathComponent("outside.json")
        try writeFile("""
        {
          "id": "escaped",
          "name": "Escaped Blueprint",
          "mode": "terminal",
          "command": "echo escaped"
        }
        """, to: secretOutside)

        let blueprintsDir = repoRoot.appendingPathComponent(".programa/blueprints", isDirectory: true)
        try FileManager.default.createDirectory(at: blueprintsDir, withIntermediateDirectories: true)
        let symlinkURL = blueprintsDir.appendingPathComponent("escaped.json")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: secretOutside)

        try writeFile("""
        {
          "id": "valid-one",
          "name": "Valid Blueprint",
          "mode": "terminal",
          "command": "echo ok"
        }
        """, to: blueprintsDir.appendingPathComponent("valid-one.json"))

        let result = makeStore().discover(repoRoot: repoRoot.path)
        XCTAssertEqual(result.blueprints.map(\.id), ["valid-one"])
        XCTAssertTrue(result.diagnostics.contains(where: { $0.code == .pathTraversal }))
    }

    func testRejectsOversizedFileWhileLoadingValidSibling() throws {
        let blueprintsDir = repoRoot.appendingPathComponent(".programa/blueprints", isDirectory: true)
        let hugePadding = String(repeating: "a", count: WorkspaceBlueprintStore.maxFileSizeBytes + 1024)
        try writeFile("""
        {
          "id": "huge",
          "name": "Huge",
          "mode": "terminal",
          "description": "\(hugePadding)"
        }
        """, to: blueprintsDir.appendingPathComponent("huge.json"))

        try writeFile("""
        {
          "id": "small",
          "name": "Small",
          "mode": "terminal",
          "command": "ls"
        }
        """, to: blueprintsDir.appendingPathComponent("small.json"))

        let result = makeStore().discover(repoRoot: repoRoot.path)
        XCTAssertEqual(result.blueprints.map(\.id), ["small"])
        XCTAssertTrue(result.diagnostics.contains(where: { $0.code == .fileTooLarge }))
    }

    func testRejectsInvalidIDSlugsAndMalformedFilesWithoutBreakingValidSiblings() throws {
        let blueprintsDir = repoRoot.appendingPathComponent(".programa/blueprints", isDirectory: true)

        try writeFile("""
        { "id": "../evil", "name": "Traversal ID", "mode": "terminal" }
        """, to: blueprintsDir.appendingPathComponent("bad-traversal.json"))

        try writeFile("""
        { "id": "bad slug with spaces", "name": "Space ID", "mode": "terminal" }
        """, to: blueprintsDir.appendingPathComponent("bad-space.json"))

        try writeFile("""
        { "id": "future", "schemaVersion": 99, "name": "Future", "mode": "terminal" }
        """, to: blueprintsDir.appendingPathComponent("bad-version.json"))

        try writeFile("""
        { not valid json at all
        """, to: blueprintsDir.appendingPathComponent("corrupt.json"))

        try writeFile("""
        { "id": "dupkey", "name": "First", "name": "Second", "mode": "terminal" }
        """, to: blueprintsDir.appendingPathComponent("dupkey.json"))

        try writeFile("""
        {
          "id": "good_1.0-ok",
          "name": "Good Blueprint",
          "mode": "terminal",
          "command": "pwd"
        }
        """, to: blueprintsDir.appendingPathComponent("good.json"))

        let result = makeStore().discover(repoRoot: repoRoot.path)
        XCTAssertEqual(result.blueprints.map(\.id), ["good_1.0-ok"])

        let codes = Set(result.diagnostics.map(\.code))
        XCTAssertTrue(codes.contains(.invalidID))
        XCTAssertTrue(codes.contains(.unsupportedSchemaVersion))
        XCTAssertTrue(codes.contains(.malformedJSON))
        XCTAssertTrue(codes.contains(.duplicateKey))
    }

    func testProgramaJsonSkipsMalformedEntriesWithoutFailingValidSiblings() throws {
        try writeFile("""
        {
          "blueprints": [
            { "id": "../escape", "name": "Bad", "mode": "terminal" },
            { "id": "missing-mode", "name": "No Mode" },
            { "id": "bad-branch", "name": "Bad Branch", "mode": "worktreeTerminal", "baseBranch": "-flag" },
            { "id": "good-embedded", "name": "Good Embedded", "mode": "worktreeTerminal", "baseBranch": "main", "command": "git status" }
          ]
        }
        """, to: repoRoot.appendingPathComponent("programa.json"))

        let result = makeStore().discover(repoRoot: repoRoot.path)
        XCTAssertEqual(result.blueprints.map(\.id), ["good-embedded"])
        XCTAssertEqual(result.diagnostics.count, 3)
        XCTAssertTrue(result.diagnostics.contains(where: { $0.code == .invalidID }))
        XCTAssertTrue(result.diagnostics.contains(where: { $0.code == .invalidField && $0.blueprintID == "missing-mode" }))
        XCTAssertTrue(result.diagnostics.contains(where: { $0.code == .invalidField && $0.blueprintID == "bad-branch" }))
    }

    func testIDAndBranchValidationRules() {
        XCTAssertTrue(WorkspaceBlueprintStore.isValidID("a"))
        XCTAssertTrue(WorkspaceBlueprintStore.isValidID("review_v1.2-agent"))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidID(""))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidID("."))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidID(".."))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidID(".hidden"))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidID("foo..bar"))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidID("foo/bar"))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidID("foo bar"))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidID(String(repeating: "a", count: 65)))

        XCTAssertTrue(WorkspaceBlueprintStore.isValidBranchName("main"))
        XCTAssertTrue(WorkspaceBlueprintStore.isValidBranchName("feat/inc-2658"))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidBranchName("-orphan"))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidBranchName("a..b"))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidBranchName("refs/heads.lock"))
        XCTAssertFalse(WorkspaceBlueprintStore.isValidBranchName("bad branch"))
    }

    // MARK: - Launch Plan Resolution & Template Substitution

    func testLaunchPlanResolvesWorktreeAgentWithTemplateSubstitutionAndNonFocusDefault() throws {
        let blueprint = WorkspaceBlueprint(
            id: "bugfix-agent",
            name: "Bugfix Agent",
            mode: .worktreeAgent,
            layout: "agent-shell",
            provider: .claude,
            promptTemplate: "Fix {{input}} on branch {{branch}} in {{repo}} (keep {{unknown}})",
            baseBranch: "main",
            verifyCommand: "swift test --filter {{input}}",
            source: .repo
        )

        let plan = try WorkspaceBlueprintLaunchPlan.resolve(
            blueprint: blueprint,
            repoRoot: repoRoot.path,
            overrides: WorkspaceBlueprintLaunchOverrides(
                branch: "feat/fix-login",
                input: "AuthTests"
            ),
            worktreeBaseDirectory: "/tmp/worktrees"
        )

        XCTAssertEqual(plan.blueprintID, "bugfix-agent")
        XCTAssertEqual(plan.mode, .worktreeAgent)
        XCTAssertTrue(plan.usesWorktree)
        XCTAssertEqual(plan.worktreeBranch, "feat/fix-login")
        XCTAssertEqual(plan.baseBranch, "main")
        XCTAssertEqual(plan.layout, "agent-shell")
        XCTAssertEqual(plan.provider, .claude)
        XCTAssertNil(plan.initialCommand)
        XCTAssertEqual(plan.agentPrompt, "Fix AuthTests on branch feat/fix-login in demo-repo (keep {{unknown}})")
        XCTAssertEqual(plan.verifyCommand, "swift test --filter AuthTests")
        XCTAssertEqual(plan.workingDirectory, "/tmp/worktrees/demo-repo/feat-fix-login")
        XCTAssertEqual(plan.workspaceTitle, "Bugfix Agent")
        XCTAssertFalse(plan.select)
    }

    func testLaunchPlanSinglePassSubstitutionPreventsNestedTemplateExpansion() throws {
        let blueprint = WorkspaceBlueprint(
            id: "review",
            name: "Review",
            mode: .agent,
            provider: .codex,
            promptTemplate: "Task: {{input}} (repo={{repo}}, branch={{branch}})"
        )

        let plan = try WorkspaceBlueprintLaunchPlan.resolve(
            blueprint: blueprint,
            repoRoot: repoRoot.path,
            overrides: WorkspaceBlueprintLaunchOverrides(
                branch: "main",
                input: "literal {{repo}} and {{branch}}"
            )
        )

        XCTAssertEqual(
            plan.agentPrompt,
            "Task: literal {{repo}} and {{branch}} (repo=demo-repo, branch=main)"
        )
    }

    func testLaunchPlanResolvesTerminalModeAndDefaultWorktreeBranch() throws {
        let blueprint = WorkspaceBlueprint(
            id: "test-runner",
            name: "Test Runner",
            mode: .worktreeTerminal,
            command: "echo {{repo}}:{{branch}} {{input}}",
            baseBranch: "develop"
        )

        let plan = try WorkspaceBlueprintLaunchPlan.resolve(
            blueprint: blueprint,
            repoRoot: repoRoot.path,
            overrides: WorkspaceBlueprintLaunchOverrides(
                input: "smoke",
                title: "Smoke Run",
                select: true
            )
        )

        XCTAssertTrue(plan.usesWorktree)
        XCTAssertEqual(plan.worktreeBranch, "blueprint/test-runner")
        XCTAssertEqual(plan.baseBranch, "develop")
        XCTAssertNil(plan.provider)
        XCTAssertNil(plan.agentPrompt)
        XCTAssertEqual(plan.initialCommand, "echo demo-repo:blueprint/test-runner smoke")
        XCTAssertEqual(plan.workspaceTitle, "Smoke Run")
        XCTAssertTrue(plan.select)
    }

    func testLaunchPlanAgentModeDefaultsProviderToClaudeAndUsesInputWhenPromptTemplateAbsent() throws {
        let blueprint = WorkspaceBlueprint(
            id: "quick-agent",
            name: "Quick Agent",
            mode: .agent
        )

        let plan = try WorkspaceBlueprintLaunchPlan.resolve(
            blueprint: blueprint,
            repoRoot: repoRoot.path,
            overrides: WorkspaceBlueprintLaunchOverrides(input: "Explain this codebase")
        )

        XCTAssertFalse(plan.usesWorktree)
        XCTAssertNil(plan.worktreeBranch)
        XCTAssertEqual(plan.provider, .claude)
        XCTAssertEqual(plan.agentPrompt, "Explain this codebase")
        XCTAssertEqual(plan.workingDirectory, repoRoot.standardizedFileURL.path)
    }

    func testLaunchPlanRejectsUnsafeOverrides() {
        let blueprint = WorkspaceBlueprint(
            id: "safe",
            name: "Safe",
            mode: .worktreeAgent,
            promptTemplate: "{{input}}"
        )

        XCTAssertThrowsError(try WorkspaceBlueprintLaunchPlan.resolve(
            blueprint: blueprint,
            repoRoot: "relative/path"
        )) { error in
            guard case WorkspaceBlueprintLaunchError.invalidRepoRoot = error else {
                return XCTFail("Expected invalidRepoRoot, got \(error)")
            }
        }

        XCTAssertThrowsError(try WorkspaceBlueprintLaunchPlan.resolve(
            blueprint: blueprint,
            repoRoot: repoRoot.path,
            overrides: WorkspaceBlueprintLaunchOverrides(branch: "-evil-flag")
        )) { error in
            guard case WorkspaceBlueprintLaunchError.invalidBranch = error else {
                return XCTFail("Expected invalidBranch, got \(error)")
            }
        }

        XCTAssertThrowsError(try WorkspaceBlueprintLaunchPlan.resolve(
            blueprint: blueprint,
            repoRoot: repoRoot.path,
            overrides: WorkspaceBlueprintLaunchOverrides(layout: "../escape")
        )) { error in
            guard case WorkspaceBlueprintLaunchError.invalidLayout = error else {
                return XCTFail("Expected invalidLayout, got \(error)")
            }
        }

        XCTAssertThrowsError(try WorkspaceBlueprintLaunchPlan.resolve(
            blueprint: blueprint,
            repoRoot: repoRoot.path,
            overrides: WorkspaceBlueprintLaunchOverrides(input: "hello\u{202E}world")
        )) { error in
            guard case WorkspaceBlueprintLaunchError.invalidInput = error else {
                return XCTFail("Expected invalidInput, got \(error)")
            }
        }
    }

    // MARK: - V2 Socket Handler (`blueprint.list`)

    @MainActor
    func testV2BlueprintListReturnsDiscoveredBlueprintsAndDiagnostics() throws {
        try writeFile("""
        {
          "id": "dev",
          "name": "Dev",
          "mode": "terminal",
          "command": "npm run dev"
        }
        """, to: repoRoot.appendingPathComponent(".programa/blueprints/dev.json"))

        try writeFile("{ broken", to: repoRoot.appendingPathComponent(".programa/blueprints/broken.json"))

        let result = TerminalController.shared.v2BlueprintList(
            params: ["repo": repoRoot.path],
            store: makeStore()
        )
        guard case .ok(let rawPayload) = result,
              let payload = rawPayload as? [String: Any],
              let blueprints = payload["blueprints"] as? [[String: Any]],
              let diagnostics = payload["diagnostics"] as? [[String: Any]] else {
            return XCTFail("Expected .ok dictionary payload, got \(result)")
        }

        XCTAssertEqual(blueprints.count, 1)
        XCTAssertEqual(blueprints.first?["id"] as? String, "dev")
        XCTAssertEqual(blueprints.first?["mode"] as? String, "terminal")
        XCTAssertEqual(diagnostics.count, 1)
        XCTAssertEqual(diagnostics.first?["code"] as? String, "malformedJSON")
    }
}
