import Foundation
import XCTest

final class SetupAndDoctorMCPRegistrationTests: XCTestCase {
    private var tempRoot: URL!
    private var homeDir: URL!
    private var binDir: URL!
    private var appsDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-mcp-setup-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRoot = base
        homeDir = base.appendingPathComponent("home", isDirectory: true)
        binDir = base.appendingPathComponent("bin", isDirectory: true)
        appsDir = base.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - Hermetic Environment Helpers

    /// Creates an executable stub inside the temp sandbox (never touches real `$HOME`).
    @discardableResult
    private func makeExecutable(at url: URL) throws -> String {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private func writeText(_ text: String, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url)
    }

    /// Builds a strictly hermetic `MCPHostEnvironment` that never leaks host `/Applications`,
    /// `/opt/homebrew`, `/usr/local`, or real `$HOME` paths into tests.
    private func makeIsolatedEnvironment(
        extraEnv: [String: String] = [:],
        extraExistingPaths: Set<String> = [],
        extraExecutablePaths: Set<String> = []
    ) -> MCPHostEnvironment {
        let rootPrefix = tempRoot.path
        var envVars: [String: String] = [
            "HOME": homeDir.path,
            "PATH": binDir.path,
        ]
        for (key, value) in extraEnv {
            envVars[key] = value
        }
        let existing = extraExistingPaths
        let executables = extraExecutablePaths
        return MCPHostEnvironment(
            homeDirectory: homeDir.path,
            environment: envVars,
            fileExists: { path in
                if existing.contains(path) || executables.contains(path) { return true }
                guard path == rootPrefix || path.hasPrefix(rootPrefix + "/") else { return false }
                return FileManager.default.fileExists(atPath: path)
            },
            isExecutable: { path in
                if executables.contains(path) { return true }
                guard path == rootPrefix || path.hasPrefix(rootPrefix + "/") else { return false }
                return FileManager.default.isExecutableFile(atPath: path)
            },
            readFile: { path in
                guard path == rootPrefix || path.hasPrefix(rootPrefix + "/") else { return nil }
                return try? String(contentsOfFile: path, encoding: .utf8)
            }
        )
    }

    /// Applies the pure planner for a host directly to disk in our temp directory.
    @discardableResult
    private func applyPlan(
        host: MCPHostKind,
        desiredServers: [MCPServerSpec],
        env: MCPHostEnvironment
    ) throws -> MCPConfigMutationPlan {
        let detection = MCPHostRegistry.detectHost(host, env: env)
        let existing = env.fileExists(detection.configPath) ? env.readFile(detection.configPath) : nil
        let plan: MCPConfigMutationPlan
        switch host.configFormat {
        case .json:
            plan = MCPHostRegistry.planJSONRegistration(
                host: host,
                existingContent: existing,
                existingJSONCPath: detection.siblingJSONCPath,
                desiredServers: desiredServers,
                commandExists: env.commandExists
            )
        case .toml:
            plan = MCPHostRegistry.planCodexTOMLRegistration(
                existingContent: existing,
                desiredServers: desiredServers,
                commandExists: env.commandExists
            )
        }
        if case .update(let newContent, _, _) = plan {
            try writeText(newContent, to: detection.configPath)
        }
        return plan
    }

    // MARK: - Tests

    func testAllSevenCLIsDetectedAndRegisteredIdempotentlyWithBrowseeApp() throws {
        let programaCLI = try makeExecutable(at: binDir.appendingPathComponent("programa"))
        let programaMCP = try makeExecutable(at: binDir.appendingPathComponent("programa-mcp"))

        // Install stub binaries for all 7 supported CLIs on our isolated PATH.
        for name in ["claude", "codex", "agy", "cursor", "windsurf", "opencode", "gemini"] {
            try makeExecutable(at: binDir.appendingPathComponent(name))
        }

        // Install fake ~/Applications/browsee.app/Contents/Helpers/browsee-mcp.
        let browseeHelper = homeDir
            .appendingPathComponent("Applications/browsee.app/Contents/Helpers/browsee-mcp")
        try makeExecutable(at: browseeHelper)

        let env = makeIsolatedEnvironment()
        let desired = MCPHostRegistry.desiredServers(
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )
        XCTAssertTrue(desired.browsee.detected)
        XCTAssertEqual(desired.browsee.serverSpec, MCPServerSpec(
            name: "browsee",
            command: programaCLI,
            args: ["browsee", "mcp", "--session", "programa"]
        ))
        XCTAssertEqual(desired.servers.map(\.name), ["programa", "browsee"])

        // 1. First pass registers both programa and browsee across all 7 CLIs.
        for host in MCPHostKind.allCases {
            let detection = MCPHostRegistry.detectHost(host, env: env)
            XCTAssertTrue(detection.detected, "\(host.rawValue) should be detected")

            let firstPlan = try applyPlan(host: host, desiredServers: desired.servers, env: env)
            guard case .update(_, let updated, let skipped) = firstPlan else {
                XCTFail("Expected .update on first registration for \(host.rawValue), got \(firstPlan)")
                continue
            }
            XCTAssertEqual(updated, ["programa", "browsee"], "host=\(host.rawValue)")
            XCTAssertTrue(skipped.isEmpty, "host=\(host.rawValue)")

            // 2. Second pass must be strictly idempotent (zero diff, zero bytes changed).
            let bytesAfterFirst = try Data(contentsOf: URL(fileURLWithPath: detection.configPath))
            let secondPlan = try applyPlan(host: host, desiredServers: desired.servers, env: env)
            XCTAssertEqual(secondPlan, .alreadyCurrent, "\(host.rawValue) second pass must be .alreadyCurrent")
            let bytesAfterSecond = try Data(contentsOf: URL(fileURLWithPath: detection.configPath))
            XCTAssertEqual(bytesAfterFirst, bytesAfterSecond, "\(host.rawValue) bytes must be unchanged on second pass")
        }

        // Verify Claude JSON schema uses type = "stdio".
        let claudeData = try Data(contentsOf: homeDir.appendingPathComponent(".claude.json"))
        let claudeRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: claudeData) as? [String: Any])
        let claudeServers = try XCTUnwrap(claudeRoot["mcpServers"] as? [String: [String: Any]])
        XCTAssertEqual(claudeServers["programa"]?["type"] as? String, "stdio")
        XCTAssertEqual(claudeServers["programa"]?["command"] as? String, programaMCP)
        XCTAssertEqual(claudeServers["browsee"]?["type"] as? String, "stdio")
        XCTAssertEqual(claudeServers["browsee"]?["command"] as? String, programaCLI)
        XCTAssertEqual(claudeServers["browsee"]?["args"] as? [String], ["browsee", "mcp", "--session", "programa"])

        // Verify OpenCode JSON schema uses mcp.<name> with type = "local", command = [...], enabled = true.
        let openCodeData = try Data(contentsOf: homeDir.appendingPathComponent(".config/opencode/opencode.json"))
        let openCodeRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: openCodeData) as? [String: Any])
        let openCodeServers = try XCTUnwrap(openCodeRoot["mcp"] as? [String: [String: Any]])
        XCTAssertEqual(openCodeServers["programa"]?["type"] as? String, "local")
        XCTAssertEqual(openCodeServers["programa"]?["command"] as? [String], [programaMCP])
        XCTAssertEqual(openCodeServers["programa"]?["enabled"] as? Bool, true)
        XCTAssertEqual(openCodeServers["browsee"]?["command"] as? [String], [programaCLI, "browsee", "mcp", "--session", "programa"])

        // Verify health evaluator reports healthy across all 7 CLIs.
        let reports = MCPHostRegistry.evaluateAllHosts(
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )
        XCTAssertEqual(reports.count, 7)
        for report in reports {
            XCTAssertTrue(report.detected, report.id)
            XCTAssertEqual(report.status, "ok", report.id)
            XCTAssertEqual(report.programaMcp.status, "registered", report.id)
            XCTAssertEqual(report.browseeMcp.status, "registered", report.id)
            XCTAssertEqual(report.fix, "", report.id)
        }
    }

    func testStandaloneBrowseeMCPRegistersDirectHelperAndAbsenceSkips() throws {
        let programaCLI = try makeExecutable(at: binDir.appendingPathComponent("programa"))
        let programaMCP = try makeExecutable(at: binDir.appendingPathComponent("programa-mcp"))
        try makeExecutable(at: binDir.appendingPathComponent("cursor"))

        // Case 1: No Browsee installed -> browsee is skipped, host still rolls up to "ok".
        let envWithoutBrowsee = makeIsolatedEnvironment()
        let desiredNoBrowsee = MCPHostRegistry.desiredServers(
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: envWithoutBrowsee
        )
        XCTAssertFalse(desiredNoBrowsee.browsee.detected)
        XCTAssertNil(desiredNoBrowsee.browsee.serverSpec)
        XCTAssertEqual(desiredNoBrowsee.servers.map(\.name), ["programa"])

        _ = try applyPlan(host: .cursor, desiredServers: desiredNoBrowsee.servers, env: envWithoutBrowsee)
        let reportWithoutBrowsee = MCPHostRegistry.evaluateHostHealth(
            host: .cursor,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: envWithoutBrowsee
        )
        XCTAssertEqual(reportWithoutBrowsee.status, "ok")
        XCTAssertEqual(reportWithoutBrowsee.programaMcp.status, "registered")
        XCTAssertEqual(reportWithoutBrowsee.browseeMcp.status, "skipped")

        // Case 2: Standalone browsee-mcp without browsee.app -> registers helper directly.
        let standaloneHelper = try makeExecutable(
            at: homeDir.appendingPathComponent(".local/bin/browsee-mcp")
        )
        let envStandalone = makeIsolatedEnvironment()
        let desiredStandalone = MCPHostRegistry.desiredServers(
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: envStandalone
        )
        XCTAssertTrue(desiredStandalone.browsee.detected)
        XCTAssertNil(desiredStandalone.browsee.appPath)
        XCTAssertEqual(desiredStandalone.browsee.serverSpec, MCPServerSpec(
            name: "browsee",
            command: standaloneHelper,
            args: ["--session", "programa"]
        ))

        let updatePlan = try applyPlan(host: .cursor, desiredServers: desiredStandalone.servers, env: envStandalone)
        guard case .update(_, let updated, _) = updatePlan else {
            return XCTFail("Expected .update adding browsee, got \(updatePlan)")
        }
        XCTAssertEqual(updated, ["browsee"])
        let reportStandalone = MCPHostRegistry.evaluateHostHealth(
            host: .cursor,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: envStandalone
        )
        XCTAssertEqual(reportStandalone.status, "ok")
        XCTAssertEqual(reportStandalone.browseeMcp.status, "registered")
        XCTAssertEqual(reportStandalone.browseeMcp.configuredCommand, standaloneHelper)
    }

    func testCodexTOMLPreservesApprovalPolicySandboxProfilesCommentsAndSiblingServers() throws {
        let programaCLI = try makeExecutable(at: binDir.appendingPathComponent("programa"))
        let programaMCP = try makeExecutable(at: binDir.appendingPathComponent("programa-mcp"))
        try makeExecutable(at: binDir.appendingPathComponent("codex"))
        try makeExecutable(at: homeDir.appendingPathComponent("Applications/browsee.app/Contents/Helpers/browsee-mcp"))

        let env = makeIsolatedEnvironment()
        let codexConfigPath = MCPHostRegistry.configPath(for: .codex, env: env)

        let originalTOML = """
        # User Codex configuration — must never lose approval or profile settings
        approval_policy = "on-request"
        sandbox_mode = "workspace-write"
        notes = \"\"\"
        Example block containing a decoy header inside a multiline string:
        [mcp_servers.programa]
        command = "/decoy/inside/string"
        \"\"\"

        [features]
        codex_hooks = true # keep inline comment

        [profiles.fast]
        approval_policy = "never"
        sandbox_mode = "danger-full-access"

        [mcp_servers.custom]
        command = "/usr/local/bin/custom-mcp"
        args = ["--flag", "value"]
        """ + "\n"

        try writeText(originalTOML, to: codexConfigPath)

        let desired = MCPHostRegistry.desiredServers(
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )

        // 1. Register programa + browsee into existing config.toml.
        let plan1 = try applyPlan(host: .codex, desiredServers: desired.servers, env: env)
        guard case .update(let rendered1, let updated1, _) = plan1 else {
            return XCTFail("Expected .update on Codex config.toml, got \(plan1)")
        }
        XCTAssertEqual(updated1, ["programa", "browsee"])

        // Every original line must survive verbatim as a prefix.
        XCTAssertTrue(
            rendered1.hasPrefix(originalTOML),
            "Existing Codex config lines (approval_policy, sandbox_mode, profiles, comments, sibling servers) must be preserved verbatim"
        )
        XCTAssertTrue(rendered1.contains("[mcp_servers.programa]\ncommand = \"\(programaMCP)\"\n"))
        XCTAssertTrue(rendered1.contains("[mcp_servers.browsee]\ncommand = \"\(programaCLI)\"\nargs = [\"browsee\", \"mcp\", \"--session\", \"programa\"]\n"))

        // 2. Second pass is strictly idempotent.
        let plan2 = try applyPlan(host: .codex, desiredServers: desired.servers, env: env)
        XCTAssertEqual(plan2, .alreadyCurrent)

        // 3. Surgical replacement on drifted [mcp_servers.programa] leaves every other line byte-for-byte identical.
        let driftedTOML = """
        # Top comment
        approval_policy = "on-request"
        sandbox_mode = "workspace-write"

        [mcp_servers.programa]
        command = "/Applications/OldPrograma.app/Contents/Resources/bin/programa-mcp"

        [profiles.fast]
        approval_policy = "never"

        [mcp_servers.custom]
        command = "/usr/local/bin/custom-mcp"
        """ + "\n"
        try writeText(driftedTOML, to: codexConfigPath)

        let repairPlan = try applyPlan(host: .codex, desiredServers: [desired.servers[0]], env: env)
        guard case .update(let repaired, let repairedServers, _) = repairPlan else {
            return XCTFail("Expected surgical .update on drifted Codex config, got \(repairPlan)")
        }
        XCTAssertEqual(repairedServers, ["programa"])

        let expectedRepaired = """
        # Top comment
        approval_policy = "on-request"
        sandbox_mode = "workspace-write"

        [mcp_servers.programa]
        command = "\(programaMCP)"

        [profiles.fast]
        approval_policy = "never"

        [mcp_servers.custom]
        command = "/usr/local/bin/custom-mcp"
        """ + "\n"
        XCTAssertEqual(repaired, expectedRepaired)
    }

    func testCodexTOMLPreservesCRLFAndEscapesBackslashesAndQuotes() throws {
        let spec = MCPServerSpec(
            name: "programa",
            command: "/tmp/path with \"quotes\"\\and\\slashes/programa-mcp",
            args: []
        )
        let crlfSource = "approval_policy = \"on-request\"\r\nsandbox_mode = \"workspace-write\"\r\n"
        let plan = MCPHostRegistry.planCodexTOMLRegistration(
            existingContent: crlfSource,
            desiredServers: [spec]
        )
        guard case .update(let rendered, let updated, _) = plan else {
            return XCTFail("Expected .update, got \(plan)")
        }
        XCTAssertEqual(updated, ["programa"])
        XCTAssertTrue(rendered.contains("\r\n[mcp_servers.programa]\r\n"))
        XCTAssertTrue(rendered.contains("command = \"/tmp/path with \\\"quotes\\\"\\\\and\\\\slashes/programa-mcp\"\r\n"))

        // Re-running with escaped output must parse back identically and return .alreadyCurrent.
        let second = MCPHostRegistry.planCodexTOMLRegistration(
            existingContent: rendered,
            desiredServers: [spec]
        )
        XCTAssertEqual(second, .alreadyCurrent)
    }

    func testJSONConfigsPreserveSiblingKeysAndUnrelatedServers() throws {
        let programaMCP = try makeExecutable(at: binDir.appendingPathComponent("programa-mcp"))
        let customServer = try makeExecutable(at: binDir.appendingPathComponent("custom-mcp"))
        let spec = MCPServerSpec(name: "programa", command: programaMCP, args: [])

        let env = makeIsolatedEnvironment()

        // Test all 6 JSON hosts preserve unrelated top-level keys and sibling MCP servers.
        let jsonHosts: [MCPHostKind] = [.claude, .antigravity, .cursor, .windsurf, .opencode, .gemini]
        for host in jsonHosts {
            let serversKey = host == .opencode ? "mcp" : "mcpServers"
            let initialObject: [String: Any] = [
                "theme": "dark",
                "numStartups": 42,
                serversKey: [
                    "filesystem": [
                        "command": "/usr/local/bin/fs-mcp",
                        "args": ["/workspace"],
                    ],
                ],
            ]
            let initialData = try JSONSerialization.data(withJSONObject: initialObject, options: [.prettyPrinted, .sortedKeys])
            let initialText = String(decoding: initialData, as: UTF8.self) + "\n"

            let plan = MCPHostRegistry.planJSONRegistration(
                host: host,
                existingContent: initialText,
                desiredServers: [spec],
                commandExists: env.commandExists
            )
            guard case .update(let rendered, let updated, _) = plan else {
                XCTFail("Expected .update for \(host.rawValue), got \(plan)")
                continue
            }
            XCTAssertEqual(updated, ["programa"], host.rawValue)

            let parsed = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(rendered.utf8)) as? [String: Any]
            )
            XCTAssertEqual(parsed["theme"] as? String, "dark", host.rawValue)
            XCTAssertEqual(parsed["numStartups"] as? Int, 42, host.rawValue)
            let servers = try XCTUnwrap(parsed[serversKey] as? [String: [String: Any]])
            XCTAssertNotNil(servers["filesystem"], "Sibling server must be preserved for \(host.rawValue)")
            XCTAssertNotNil(servers["programa"], "programa server must be added for \(host.rawValue)")

            // Verify a user-owned live executable server named "programa" is NOT clobbered.
            let foreignConfig = """
            {
              "\(serversKey)": {
                "programa": {
                  "command": "\(customServer)",
                  "args": ["--custom"]
                }
              }
            }
            """
            let foreignPlan = MCPHostRegistry.planJSONRegistration(
                host: host,
                existingContent: foreignConfig,
                desiredServers: [spec],
                commandExists: env.commandExists
            )
            XCTAssertEqual(foreignPlan, .alreadyCurrent, "Live foreign server must not be clobbered for \(host.rawValue)")
        }
    }

    func testOpenCodeJSONCAndCommentedJSONFailClosedWithoutCorruption() throws {
        let programaMCP = try makeExecutable(at: binDir.appendingPathComponent("programa-mcp"))
        try makeExecutable(at: binDir.appendingPathComponent("opencode"))
        let env = makeIsolatedEnvironment()

        // Case 1: opencode.jsonc exists without opencode.json -> fails closed.
        let openCodeDir = MCPHostRegistry.openCodeConfigDir(env: env)
        let jsoncPath = (openCodeDir as NSString).appendingPathComponent("opencode.jsonc")
        let jsoncContent = "{\n  // user comment\n  \"mcp\": {}\n}\n"
        try writeText(jsoncContent, to: jsoncPath)

        let plan1 = try applyPlan(
            host: .opencode,
            desiredServers: [MCPServerSpec(name: "programa", command: programaMCP, args: [])],
            env: env
        )
        guard case .unparseable = plan1 else {
            return XCTFail("Expected .unparseable when opencode.jsonc exists without opencode.json, got \(plan1)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: MCPHostRegistry.configPath(for: .opencode, env: env)))
        XCTAssertEqual(try String(contentsOfFile: jsoncPath, encoding: .utf8), jsoncContent)

        let health1 = MCPHostRegistry.evaluateHostHealth(
            host: .opencode,
            programaMCPBinary: programaMCP,
            programaCLIPath: nil,
            env: env
        )
        XCTAssertEqual(health1.status, "degraded")
        XCTAssertEqual(health1.programaMcp.status, "unparseable")
        XCTAssertEqual(health1.browseeMcp.status, "skipped")

        // Case 2: opencode.json exists with JSONC comments -> fails closed without touching file.
        let jsonPath = MCPHostRegistry.configPath(for: .opencode, env: env)
        let commentedJSON = "{\n  /* block comment */\n  \"mcp\": {}\n}\n"
        try writeText(commentedJSON, to: jsonPath)

        let plan2 = try applyPlan(
            host: .opencode,
            desiredServers: [MCPServerSpec(name: "programa", command: programaMCP, args: [])],
            env: env
        )
        guard case .unparseable = plan2 else {
            return XCTFail("Expected .unparseable on commented opencode.json, got \(plan2)")
        }
        XCTAssertEqual(try String(contentsOfFile: jsonPath, encoding: .utf8), commentedJSON)
    }

    func testEnvironmentOverridesResolveConfigPaths() throws {
        let customAntigravity = tempRoot.appendingPathComponent("custom-agy/mcp.json").path
        let customCodexHome = tempRoot.appendingPathComponent("custom-codex").path
        let customOpenCodeDir = tempRoot.appendingPathComponent("custom-opencode").path

        let env = makeIsolatedEnvironment(extraEnv: [
            "ANTIGRAVITY_MCP_CONFIG": customAntigravity,
            "CODEX_HOME": customCodexHome,
            "OPENCODE_CONFIG_DIR": customOpenCodeDir,
        ])

        XCTAssertEqual(MCPHostRegistry.configPath(for: .antigravity, env: env), customAntigravity)
        XCTAssertEqual(MCPHostRegistry.configPath(for: .codex, env: env), "\(customCodexHome)/config.toml")
        XCTAssertEqual(MCPHostRegistry.configPath(for: .opencode, env: env), "\(customOpenCodeDir)/opencode.json")
    }

    /// Antigravity reads its global MCP servers from `~/.gemini/config/mcp_config.json`, the file
    /// `agy mcp add` writes; an existing file alone means Antigravity is in use.
    func testAntigravityRegistersInItsGlobalMCPConfig() throws {
        let programaMCP = try makeExecutable(at: binDir.appendingPathComponent("programa-mcp"))
        let env = makeIsolatedEnvironment()
        let path = homeDir.appendingPathComponent(".gemini/config/mcp_config.json").path
        XCTAssertFalse(MCPHostRegistry.detectHost(.antigravity, env: env).detected)

        try writeText("{\n  \"mcpServers\": {}\n}\n", to: path)
        let detection = MCPHostRegistry.detectHost(.antigravity, env: env)
        XCTAssertTrue(detection.detected)
        XCTAssertEqual(detection.configPath, path)

        try applyPlan(host: .antigravity, desiredServers: [MCPServerSpec(name: "programa", command: programaMCP, args: [])], env: env)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: [String: Any]])
        XCTAssertEqual(servers["programa"]?["command"] as? String, programaMCP)
    }

    func testHealthEvaluatorDistinguishesRegisteredMissingDriftedSkippedUnparseable() throws {
        let programaCLI = try makeExecutable(at: binDir.appendingPathComponent("programa"))
        let programaMCP = try makeExecutable(at: binDir.appendingPathComponent("programa-mcp"))
        try makeExecutable(at: binDir.appendingPathComponent("claude"))
        try makeExecutable(at: binDir.appendingPathComponent("gemini"))
        try makeExecutable(at: binDir.appendingPathComponent("codex"))

        let env = makeIsolatedEnvironment()

        // 1. Missing (no config file yet) -> degraded + fix = "Run: programa setup --yes".
        let missingReport = MCPHostRegistry.evaluateHostHealth(
            host: .claude,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )
        XCTAssertTrue(missingReport.detected)
        XCTAssertEqual(missingReport.status, "degraded")
        XCTAssertEqual(missingReport.programaMcp.status, "missing")
        XCTAssertEqual(missingReport.browseeMcp.status, "skipped")
        XCTAssertEqual(missingReport.fix, "Run: programa setup --yes")

        // 2. Drifted (configured command points to non-existent binary).
        let stalePath = "/Applications/RemovedPrograma.app/Contents/Resources/bin/programa-mcp"
        let claudeConfig = MCPHostRegistry.configPath(for: .claude, env: env)
        try writeText("""
        {
          "mcpServers": {
            "programa": {
              "type": "stdio",
              "command": "\(stalePath)",
              "args": []
            }
          }
        }
        """, to: claudeConfig)

        let driftedReport = MCPHostRegistry.evaluateHostHealth(
            host: .claude,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )
        XCTAssertEqual(driftedReport.status, "degraded")
        XCTAssertEqual(driftedReport.programaMcp.status, "drifted")
        XCTAssertEqual(driftedReport.programaMcp.configuredCommand, stalePath)
        XCTAssertEqual(driftedReport.fix, "Run: programa setup --yes")

        // 3. Registered (after updating to live executable path).
        _ = try applyPlan(
            host: .claude,
            desiredServers: [MCPServerSpec(name: "programa", command: programaMCP, args: [])],
            env: env
        )
        let okReport = MCPHostRegistry.evaluateHostHealth(
            host: .claude,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )
        XCTAssertEqual(okReport.status, "ok")
        XCTAssertEqual(okReport.programaMcp.status, "registered")
        XCTAssertEqual(okReport.programaMcp.configuredCommand, programaMCP)
        XCTAssertEqual(okReport.browseeMcp.status, "skipped")
        XCTAssertEqual(okReport.fix, "")

        // 4. Unparseable JSON (Gemini settings.json corrupted).
        try writeText("{ invalid json", to: MCPHostRegistry.configPath(for: .gemini, env: env))
        let badJSONReport = MCPHostRegistry.evaluateHostHealth(
            host: .gemini,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )
        XCTAssertEqual(badJSONReport.status, "degraded")
        XCTAssertEqual(badJSONReport.programaMcp.status, "unparseable")

        // 5. Unparseable TOML (Codex config.toml with malformed table header).
        try writeText("[mcp_servers.programa\ncommand = \"/bin/echo\"\n", to: MCPHostRegistry.configPath(for: .codex, env: env))
        let badTOMLReport = MCPHostRegistry.evaluateHostHealth(
            host: .codex,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )
        XCTAssertEqual(badTOMLReport.status, "degraded")
        XCTAssertEqual(badTOMLReport.programaMcp.status, "unparseable")
    }

    func testCustomNonOwnedEntriesNeverOverwrittenAndReportedInSkippedServers() throws {
        let programaCLI = try makeExecutable(at: binDir.appendingPathComponent("programa"))
        let programaMCP = try makeExecutable(at: binDir.appendingPathComponent("programa-mcp"))
        try makeExecutable(at: binDir.appendingPathComponent("my-custom-mcp"))
        try makeExecutable(at: binDir.appendingPathComponent("custom-browser-mcp"))

        let env = makeIsolatedEnvironment()
        let programaSpec = MCPServerSpec(name: "programa", command: programaMCP, args: [])
        let browseeSpec = MCPServerSpec(
            name: "browsee",
            command: programaCLI,
            args: ["browsee", "mcp", "--session", "programa"]
        )
        let desiredBoth = [programaSpec, browseeSpec]

        let customCommands = [
            "my-custom-mcp",                 // bare command resolvable on PATH
            "/usr/local/bin/custom-tool",    // non-existent custom path
        ]

        // 1. JSON planners (.claude, .cursor, .opencode): custom non-owned "programa" is never overwritten.
        for host in [MCPHostKind.claude, .cursor, .opencode] {
            let serversKey = host == .opencode ? "mcp" : "mcpServers"
            for customCommand in customCommands {
                let customEntryJSON: String
                if host == .opencode {
                    customEntryJSON = """
                    {
                      "type": "local",
                      "command": ["\(customCommand)", "--custom"],
                      "enabled": true
                    }
                    """
                } else {
                    customEntryJSON = """
                    {
                      "type": "stdio",
                      "command": "\(customCommand)",
                      "args": ["--custom"]
                    }
                    """
                }
                let existingJSON = """
                {
                  "\(serversKey)": {
                    "programa": \(customEntryJSON)
                  }
                }
                """

                // When only "programa" is desired, planner makes no changes.
                let soloPlan = MCPHostRegistry.planJSONRegistration(
                    host: host,
                    existingContent: existingJSON,
                    desiredServers: [programaSpec],
                    commandExists: env.commandExists
                )
                XCTAssertEqual(
                    soloPlan,
                    .alreadyCurrent,
                    "Custom non-owned programa (\(customCommand)) must not be overwritten for \(host.rawValue)"
                )

                // When both "programa" and "browsee" are desired, "browsee" is added and "programa" is skipped verbatim.
                let combinedPlan = MCPHostRegistry.planJSONRegistration(
                    host: host,
                    existingContent: existingJSON,
                    desiredServers: desiredBoth,
                    commandExists: env.commandExists
                )
                guard case .update(let rendered, let updated, let skipped) = combinedPlan else {
                    XCTFail("Expected .update adding browsee while skipping custom programa for \(host.rawValue), got \(combinedPlan)")
                    continue
                }
                XCTAssertEqual(updated, ["browsee"], "\(host.rawValue) (\(customCommand))")
                XCTAssertEqual(skipped, ["programa"], "\(host.rawValue) (\(customCommand))")

                let parsed = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: Data(rendered.utf8)) as? [String: Any]
                )
                let servers = try XCTUnwrap(parsed[serversKey] as? [String: [String: Any]])
                if host == .opencode {
                    XCTAssertEqual(servers["programa"]?["command"] as? [String], [customCommand, "--custom"])
                } else {
                    XCTAssertEqual(servers["programa"]?["command"] as? String, customCommand)
                    XCTAssertEqual(servers["programa"]?["args"] as? [String], ["--custom"])
                }
            }

            // Custom non-owned "browsee" (bare command on PATH and non-existent path) is never overwritten.
            for customBrowsee in ["custom-browser-mcp", "/opt/missing/custom-browser-mcp"] {
                let browseeEntryJSON: String
                if host == .opencode {
                    browseeEntryJSON = """
                    {
                      "type": "local",
                      "command": ["\(customBrowsee)", "--keep"],
                      "enabled": true
                    }
                    """
                } else {
                    browseeEntryJSON = """
                    {
                      "command": "\(customBrowsee)",
                      "args": ["--keep"]
                    }
                    """
                }
                let existingJSON = """
                {
                  "\(serversKey)": {
                    "browsee": \(browseeEntryJSON)
                  }
                }
                """
                let plan = MCPHostRegistry.planJSONRegistration(
                    host: host,
                    existingContent: existingJSON,
                    desiredServers: desiredBoth,
                    commandExists: env.commandExists
                )
                guard case .update(let rendered, let updated, let skipped) = plan else {
                    XCTFail("Expected .update adding programa while skipping custom browsee for \(host.rawValue), got \(plan)")
                    continue
                }
                XCTAssertEqual(updated, ["programa"], "\(host.rawValue) (\(customBrowsee))")
                XCTAssertEqual(skipped, ["browsee"], "\(host.rawValue) (\(customBrowsee))")

                let parsed = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: Data(rendered.utf8)) as? [String: Any]
                )
                let servers = try XCTUnwrap(parsed[serversKey] as? [String: [String: Any]])
                if host == .opencode {
                    XCTAssertEqual(servers["browsee"]?["command"] as? [String], [customBrowsee, "--keep"])
                } else {
                    XCTAssertEqual(servers["browsee"]?["command"] as? String, customBrowsee)
                    XCTAssertEqual(servers["browsee"]?["args"] as? [String], ["--keep"])
                }
            }
        }

        // 2. Codex TOML planner: custom non-owned "programa" and "browsee" are never overwritten and appear in skippedServers.
        for customCommand in customCommands {
            let existingTOML = """
            approval_policy = "on-request"

            [mcp_servers.programa]
            command = "\(customCommand)"
            args = ["--custom"]
            """ + "\n"

            let soloPlan = MCPHostRegistry.planCodexTOMLRegistration(
                existingContent: existingTOML,
                desiredServers: [programaSpec],
                commandExists: env.commandExists
            )
            XCTAssertEqual(
                soloPlan,
                .alreadyCurrent,
                "Codex custom non-owned programa (\(customCommand)) must not be overwritten"
            )

            let combinedPlan = MCPHostRegistry.planCodexTOMLRegistration(
                existingContent: existingTOML,
                desiredServers: desiredBoth,
                commandExists: env.commandExists
            )
            guard case .update(let rendered, let updated, let skipped) = combinedPlan else {
                XCTFail("Expected Codex .update adding browsee while skipping custom programa, got \(combinedPlan)")
                continue
            }
            XCTAssertEqual(updated, ["browsee"])
            XCTAssertEqual(skipped, ["programa"])
            XCTAssertTrue(
                rendered.hasPrefix(existingTOML),
                "Custom non-owned [mcp_servers.programa] must survive verbatim in Codex config.toml"
            )
        }

        for customBrowsee in ["custom-browser-mcp", "/opt/missing/custom-browser-mcp"] {
            let existingTOML = """
            [mcp_servers.browsee]
            command = "\(customBrowsee)"
            args = ["--keep"]
            """ + "\n"

            let plan = MCPHostRegistry.planCodexTOMLRegistration(
                existingContent: existingTOML,
                desiredServers: desiredBoth,
                commandExists: env.commandExists
            )
            guard case .update(let rendered, let updated, let skipped) = plan else {
                XCTFail("Expected Codex .update adding programa while skipping custom browsee, got \(plan)")
                continue
            }
            XCTAssertEqual(updated, ["programa"])
            XCTAssertEqual(skipped, ["browsee"])
            XCTAssertTrue(
                rendered.hasPrefix(existingTOML),
                "Custom non-owned [mcp_servers.browsee] must survive verbatim in Codex config.toml"
            )
        }
    }

    func testBareOwnedCommandOnPATHIsRecognizedAsRegisteredNotDrifted() throws {
        let programaCLI = try makeExecutable(at: binDir.appendingPathComponent("programa"))
        let programaMCP = try makeExecutable(at: binDir.appendingPathComponent("programa-mcp"))
        try makeExecutable(at: binDir.appendingPathComponent("claude"))
        try makeExecutable(at: binDir.appendingPathComponent("codex"))
        try makeExecutable(at: binDir.appendingPathComponent("opencode"))
        try makeExecutable(at: binDir.appendingPathComponent("my-custom-mcp"))
        try makeExecutable(at: homeDir.appendingPathComponent("bin/tilde-mcp"))

        let env = makeIsolatedEnvironment()

        // 1. Verify MCPHostEnvironment.commandExists resolves PATH, tilde, absolute paths, and whitespace.
        XCTAssertFalse(env.commandExists(""))
        XCTAssertFalse(env.commandExists("   \n\t "))
        XCTAssertTrue(env.commandExists("programa-mcp"))
        XCTAssertTrue(env.commandExists("  programa-mcp  "))
        XCTAssertFalse(env.commandExists("nonexistent-bare-mcp"))
        XCTAssertTrue(env.commandExists(programaMCP))
        XCTAssertFalse(env.commandExists("/nonexistent/path/programa-mcp"))
        XCTAssertTrue(env.commandExists("~/bin/tilde-mcp"))
        XCTAssertFalse(env.commandExists("~/bin/missing-mcp"))

        let programaSpec = MCPServerSpec(name: "programa", command: programaMCP, args: [])

        // 2. Claude JSON with bare "programa-mcp" on PATH -> registered ("ok") and planner treats as current.
        let claudeBare = """
        {
          "mcpServers": {
            "programa": {
              "type": "stdio",
              "command": "programa-mcp",
              "args": []
            }
          }
        }
        """
        try writeText(claudeBare, to: MCPHostRegistry.configPath(for: .claude, env: env))
        let claudeHealth = MCPHostRegistry.evaluateHostHealth(
            host: .claude,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )
        XCTAssertEqual(claudeHealth.status, "ok")
        XCTAssertEqual(claudeHealth.programaMcp.status, "registered")
        XCTAssertEqual(claudeHealth.programaMcp.configuredCommand, "programa-mcp")
        XCTAssertEqual(claudeHealth.fix, "")
        XCTAssertEqual(
            MCPHostRegistry.planJSONRegistration(
                host: .claude,
                existingContent: claudeBare,
                desiredServers: [programaSpec],
                commandExists: env.commandExists
            ),
            .alreadyCurrent
        )

        // 3. OpenCode JSON with bare ["programa-mcp"] on PATH -> registered ("ok").
        let openCodeBare = """
        {
          "mcp": {
            "programa": {
              "type": "local",
              "command": ["programa-mcp"],
              "enabled": true
            }
          }
        }
        """
        try writeText(openCodeBare, to: MCPHostRegistry.configPath(for: .opencode, env: env))
        let openCodeHealth = MCPHostRegistry.evaluateHostHealth(
            host: .opencode,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )
        XCTAssertEqual(openCodeHealth.status, "ok")
        XCTAssertEqual(openCodeHealth.programaMcp.status, "registered")
        XCTAssertEqual(openCodeHealth.programaMcp.configuredCommand, "programa-mcp")

        // 4. Codex TOML with bare "programa-mcp" on PATH -> registered ("ok") and planner treats as current.
        let codexBare = """
        [mcp_servers.programa]
        command = "programa-mcp"
        """ + "\n"
        try writeText(codexBare, to: MCPHostRegistry.configPath(for: .codex, env: env))
        let codexHealth = MCPHostRegistry.evaluateHostHealth(
            host: .codex,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )
        XCTAssertEqual(codexHealth.status, "ok")
        XCTAssertEqual(codexHealth.programaMcp.status, "registered")
        XCTAssertEqual(codexHealth.programaMcp.configuredCommand, "programa-mcp")
        XCTAssertEqual(codexHealth.fix, "")
        XCTAssertEqual(
            MCPHostRegistry.planCodexTOMLRegistration(
                existingContent: codexBare,
                desiredServers: [programaSpec],
                commandExists: env.commandExists
            ),
            .alreadyCurrent
        )

        // 5. Bare "programa-mcp" when NOT on PATH -> drifted, and owned entry is repaired to full path.
        let emptyPathEnv = makeIsolatedEnvironment(extraEnv: ["PATH": ""])
        let missingPathHealth = MCPHostRegistry.evaluateHostHealth(
            host: .claude,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: emptyPathEnv
        )
        XCTAssertEqual(missingPathHealth.status, "degraded")
        XCTAssertEqual(missingPathHealth.programaMcp.status, "drifted")

        let repairPlan = MCPHostRegistry.planJSONRegistration(
            host: .claude,
            existingContent: claudeBare,
            desiredServers: [programaSpec],
            commandExists: emptyPathEnv.commandExists
        )
        guard case .update(_, let repairedServers, let skippedServers) = repairPlan else {
            return XCTFail("Expected owned bare command missing from PATH to be repaired, got \(repairPlan)")
        }
        XCTAssertEqual(repairedServers, ["programa"])
        XCTAssertTrue(skippedServers.isEmpty)

        // 6. Unowned custom bare command on PATH -> drifted with clear detail naming the custom command.
        let claudeCustom = """
        {
          "mcpServers": {
            "programa": {
              "type": "stdio",
              "command": "my-custom-mcp",
              "args": []
            }
          }
        }
        """
        try writeText(claudeCustom, to: MCPHostRegistry.configPath(for: .claude, env: env))
        let customHealth = MCPHostRegistry.evaluateHostHealth(
            host: .claude,
            programaMCPBinary: programaMCP,
            programaCLIPath: programaCLI,
            env: env
        )
        XCTAssertEqual(customHealth.status, "degraded")
        XCTAssertEqual(customHealth.programaMcp.status, "drifted")
        XCTAssertEqual(customHealth.programaMcp.configuredCommand, "my-custom-mcp")
        XCTAssertTrue(
            customHealth.programaMcp.detail.contains("my-custom-mcp"),
            "Expected detail to name custom command, got: \(customHealth.programaMcp.detail)"
        )
    }
}
