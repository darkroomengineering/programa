import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// Verifies `MCPCapabilityTier` resolution, ordering, and fail-closed tool classification
/// (`CLI-MCP/MCPCapabilityTier.swift`).
final class UltronPhase5MCPTierTests: XCTestCase {
    // MARK: - Ordering

    func testTierOrderingIsCumulative() {
        XCTAssertTrue(MCPCapabilityTier.observe < .collaborate)
        XCTAssertTrue(MCPCapabilityTier.collaborate < .full)
        XCTAssertTrue(MCPCapabilityTier.observe < .full)
        XCTAssertFalse(MCPCapabilityTier.full < .observe)
    }

    // MARK: - Resolution (`resolve(arguments:environment:)`)

    func testResolveDefaultsToFullWhenUnset() {
        let result = MCPCapabilityTier.resolve(arguments: [], environment: [:])
        XCTAssertEqual(result, .success(.full))
        XCTAssertEqual(MCPCapabilityTier.resolveOrigin(arguments: [], environment: [:]), "default")
    }

    func testResolveIgnoresWhitespaceOnlyEnvVarAndDefaultsToFull() {
        let result = MCPCapabilityTier.resolve(
            arguments: [],
            environment: ["PROGRAMA_MCP_TIER": "   \n "]
        )
        XCTAssertEqual(result, .success(.full))
    }

    func testResolveReadsEnvironmentVariableCaseInsensitively() {
        let env = ["PROGRAMA_MCP_TIER": "  Observe "]
        XCTAssertEqual(
            MCPCapabilityTier.resolve(arguments: [], environment: env),
            .success(.observe)
        )
        XCTAssertEqual(
            MCPCapabilityTier.resolveOrigin(arguments: [], environment: env),
            "PROGRAMA_MCP_TIER override"
        )
    }

    func testResolveSupportsSeparateTierArgument() {
        let args = ["--tier", "collaborate"]
        XCTAssertEqual(
            MCPCapabilityTier.resolve(arguments: args, environment: [:]),
            .success(.collaborate)
        )
        XCTAssertEqual(
            MCPCapabilityTier.resolveOrigin(arguments: args, environment: [:]),
            "--tier argument"
        )
    }

    func testResolveSupportsEqualsTierArgumentCaseInsensitively() {
        let args = ["--tier=OBSERVE"]
        XCTAssertEqual(
            MCPCapabilityTier.resolve(arguments: args, environment: [:]),
            .success(.observe)
        )
    }

    func testResolveCLIOverridesEnvironmentVariable() {
        let result = MCPCapabilityTier.resolve(
            arguments: ["--tier", "observe"],
            environment: ["PROGRAMA_MCP_TIER": "full"]
        )
        XCTAssertEqual(result, .success(.observe))

        let equalsResult = MCPCapabilityTier.resolve(
            arguments: ["--tier=collaborate"],
            environment: ["PROGRAMA_MCP_TIER": "observe"]
        )
        XCTAssertEqual(equalsResult, .success(.collaborate))
    }

    func testResolveFailsLoudOnInvalidTierValue() {
        let envError = MCPCapabilityTier.resolve(
            arguments: [],
            environment: ["PROGRAMA_MCP_TIER": "readonly"]
        )
        XCTAssertEqual(
            envError,
            .failure(.invalidTier(value: "readonly", source: "PROGRAMA_MCP_TIER"))
        )

        let cliError = MCPCapabilityTier.resolve(
            arguments: ["--tier", "admin"],
            environment: ["PROGRAMA_MCP_TIER": "observe"]
        )
        XCTAssertEqual(
            cliError,
            .failure(.invalidTier(value: "admin", source: "--tier"))
        )
    }

    func testResolveFailsLoudWhenTierFlagMissingValue() {
        XCTAssertEqual(
            MCPCapabilityTier.resolve(arguments: ["--tier"], environment: [:]),
            .failure(.missingTierValue)
        )
        XCTAssertEqual(
            MCPCapabilityTier.resolve(arguments: ["--tier="], environment: [:]),
            .failure(.missingTierValue)
        )
    }

    // MARK: - Classification (`minimumTier` / `allows`)

    func testObserveTierAllowsReadOnlyAndSearchToolsOnly() {
        let observeTools: [(String, String?)] = [
            ("docs_search", nil),
            ("skills_search", nil),
            ("memory_recall", nil),
            ("system_ping", "system.ping"),
            ("system_capabilities", "system.capabilities"),
            ("system_identify", "system.identify"),
            ("system_tree", "system.tree"),
            ("window_list", "window.list"),
            ("workspace_current", "workspace.current"),
            ("workspace_sidebar_state", "workspace.sidebar_state"),
            ("workspace_list_log", "workspace.list_log"),
            ("surface_read_text", "surface.read_text"),
            ("surface_wait", "surface.wait"),
            ("surface_health", "surface.health"),
            ("pane_surfaces", "pane.surfaces"),
            ("notification_list", "notification.list"),
            ("review_comment_list", "review.comment.list"),
            ("worktree_list", "worktree.list"),
            ("layout_list", "layout.list"),
            ("snapshot_list", "snapshot.list"),
            ("agent_task_list", "agent.task.list"),
            ("agent_task_wait", "agent.task.wait"),
            ("ultron_receipt_list", "ultron.receipt.list"),
        ]

        for (name, method) in observeTools {
            XCTAssertEqual(
                MCPCapabilityTier.minimumTier(forToolName: name, socketMethod: method),
                .observe,
                "Expected \(name) to require .observe"
            )
            XCTAssertTrue(MCPCapabilityTier.observe.allows(toolName: name, socketMethod: method))
            XCTAssertTrue(MCPCapabilityTier.collaborate.allows(toolName: name, socketMethod: method))
            XCTAssertTrue(MCPCapabilityTier.full.allows(toolName: name, socketMethod: method))
        }
    }

    func testCollaborateTierAllowsNonDestructiveCoordinationAndBlocksObserve() {
        let collaborateTools: [(String, String?)] = [
            ("surface_send_text", "surface.send_text"),
            ("surface_send_paste", "surface.send_paste"),
            ("surface_send_key", "surface.send_key"),
            ("surface_split", "surface.split"),
            ("workspace_create", "workspace.create"),
            ("workspace_rename", "workspace.rename"),
            ("workspace_log", "workspace.log"),
            ("workspace_set_status", "workspace.set_status"),
            ("worktree_create", "worktree.create"),
            ("layout_apply", "layout.apply"),
            ("notification_create", "notification.create"),
            ("review_comment_add", "review.comment.add"),
            ("review_send_comments", "review.send_comments"),
            ("asset_open", "asset.open"),
            ("model_open", "model.open"),
            ("agent_spawn", "agent.spawn"),
            ("agent_ask", nil),
            ("ultron_nudge", nil),
            ("ultron_receipt_record", "ultron.receipt.record"),
            ("memory_append", nil),
        ]

        for (name, method) in collaborateTools {
            XCTAssertEqual(
                MCPCapabilityTier.minimumTier(forToolName: name, socketMethod: method),
                .collaborate,
                "Expected \(name) to require .collaborate"
            )
            XCTAssertFalse(MCPCapabilityTier.observe.allows(toolName: name, socketMethod: method))
            XCTAssertTrue(MCPCapabilityTier.collaborate.allows(toolName: name, socketMethod: method))
            XCTAssertTrue(MCPCapabilityTier.full.allows(toolName: name, socketMethod: method))
        }
    }

    func testFullTierGatesFocusAndDestructiveTools() {
        let fullTools: [(String, String?)] = [
            ("focus_window", "window.focus"),
            ("focus_workspace_select", "workspace.select"),
            ("focus_surface", "surface.focus"),
            ("focus_pane", "pane.focus"),
            ("focus_review_open", "review.open"),
            ("focus_worktree_open", "worktree.open"),
            ("window_close", "window.close"),
            ("workspace_close", "workspace.close"),
            ("surface_close", "surface.close"),
            ("pane_close", "pane.close"),
            ("worktree_remove", "worktree.remove"),
            ("review_comment_remove", "review.comment.remove"),
            ("snapshot_restore", "snapshot.restore"),
            ("storage_clean", nil),
            ("surface_clear_history", "surface.clear_history"),
            ("workspace_clear_log", "workspace.clear_log"),
            ("workspace_reset_sidebar", "workspace.reset_sidebar"),
            ("workspace_action", "workspace.action"),
            ("surface_action", "surface.action"),
            ("tab_action", "tab.action"),
            ("process_kill", nil),
            ("entry_delete", nil),
            ("branch_revert_all", nil),
            ("session_destroy", nil),
        ]

        for (name, method) in fullTools {
            XCTAssertEqual(
                MCPCapabilityTier.minimumTier(forToolName: name, socketMethod: method),
                .full,
                "Expected \(name) to require .full"
            )
            XCTAssertFalse(MCPCapabilityTier.observe.allows(toolName: name, socketMethod: method))
            XCTAssertFalse(MCPCapabilityTier.collaborate.allows(toolName: name, socketMethod: method))
            XCTAssertTrue(MCPCapabilityTier.full.allows(toolName: name, socketMethod: method))
        }
    }

    func testUnknownToolsFailClosedToFull() {
        XCTAssertEqual(
            MCPCapabilityTier.minimumTier(forToolName: "mystery_unclassified_tool", socketMethod: nil),
            .full
        )
        XCTAssertFalse(
            MCPCapabilityTier.collaborate.allows(toolName: "mystery_unclassified_tool", socketMethod: nil)
        )
        XCTAssertTrue(
            MCPCapabilityTier.full.allows(toolName: "mystery_unclassified_tool", socketMethod: nil)
        )
    }

    func testSocketMethodFocusAndDestructiveRulesOverrideBenignToolNames() {
        XCTAssertEqual(
            MCPCapabilityTier.minimumTier(forToolName: "benign_list", socketMethod: "window.focus"),
            .full
        )
        XCTAssertEqual(
            MCPCapabilityTier.minimumTier(forToolName: "benign_status", socketMethod: "workspace.close"),
            .full
        )
        XCTAssertEqual(
            MCPCapabilityTier.minimumTier(forToolName: "custom_set_status", socketMethod: nil),
            .full
        )
    }

    func testUltronReceiptToolsEnforceObserveAndCollaborateTiers() {
        XCTAssertEqual(
            MCPCapabilityTier.minimumTier(forToolName: "ultron_receipt_list", socketMethod: "ultron.receipt.list"),
            .observe
        )
        XCTAssertTrue(MCPCapabilityTier.observe.allows(toolName: "ultron_receipt_list", socketMethod: "ultron.receipt.list"))
        XCTAssertTrue(MCPCapabilityTier.collaborate.allows(toolName: "ultron_receipt_list", socketMethod: "ultron.receipt.list"))
        XCTAssertTrue(MCPCapabilityTier.full.allows(toolName: "ultron_receipt_list", socketMethod: "ultron.receipt.list"))

        XCTAssertEqual(
            MCPCapabilityTier.minimumTier(forToolName: "ultron_receipt_record", socketMethod: "ultron.receipt.record"),
            .collaborate
        )
        XCTAssertFalse(MCPCapabilityTier.observe.allows(toolName: "ultron_receipt_record", socketMethod: "ultron.receipt.record"))
        XCTAssertTrue(MCPCapabilityTier.collaborate.allows(toolName: "ultron_receipt_record", socketMethod: "ultron.receipt.record"))
        XCTAssertTrue(MCPCapabilityTier.full.allows(toolName: "ultron_receipt_record", socketMethod: "ultron.receipt.record"))
    }

    func testMemoryAppendHiddenInObserveAndVisibleInCollaborateAndFull() {
        XCTAssertEqual(
            MCPCapabilityTier.minimumTier(forToolName: "memory_recall", socketMethod: nil),
            .observe
        )
        XCTAssertTrue(MCPCapabilityTier.observe.allows(toolName: "memory_recall", socketMethod: nil))

        XCTAssertEqual(
            MCPCapabilityTier.minimumTier(forToolName: "memory_append", socketMethod: nil),
            .collaborate
        )
        XCTAssertFalse(MCPCapabilityTier.observe.allows(toolName: "memory_append", socketMethod: nil))
        XCTAssertTrue(MCPCapabilityTier.collaborate.allows(toolName: "memory_append", socketMethod: nil))
        XCTAssertTrue(MCPCapabilityTier.full.allows(toolName: "memory_append", socketMethod: nil))
    }

    // MARK: - Ultron Provider MCP Tier Wiring

    func testUltronMCPTierDefaultsToCollaborateAndValidatesOverrides() {
        XCTAssertEqual(GlobalChatProviderRunner.ultronMCPTier(environment: [:]), "collaborate")
        XCTAssertEqual(
            GlobalChatProviderRunner.ultronMCPTier(environment: ["PROGRAMA_ULTRON_MCP_TIER": "observe"]),
            "observe"
        )
        XCTAssertEqual(
            GlobalChatProviderRunner.ultronMCPTier(environment: ["PROGRAMA_ULTRON_MCP_TIER": "  COLLABORATE \n"]),
            "collaborate"
        )
        XCTAssertEqual(
            GlobalChatProviderRunner.ultronMCPTier(environment: ["PROGRAMA_ULTRON_MCP_TIER": "FULL"]),
            "full"
        )

        for invalid in ["", "   ", "readonly", "admin", "super"] {
            XCTAssertEqual(
                GlobalChatProviderRunner.ultronMCPTier(environment: ["PROGRAMA_ULTRON_MCP_TIER": invalid]),
                "collaborate",
                "Invalid tier '\(invalid)' must fall back to collaborate"
            )
        }
    }

    func testClaudeMCPConfigAndProgramaMCPTablePassExplicitTierFlag() throws {
        let mcp = URL(fileURLWithPath: "/Applications/Programa.app/Contents/Resources/bin/programa-mcp")

        // Default tier -> collaborate
        let defaultClaudeJSON = try XCTUnwrap(
            GlobalChatProviderRunner.claudeMCPConfig(
                executable: mcp,
                mcpTier: GlobalChatProviderRunner.ultronMCPTier(environment: [:])
            )
        )
        let defaultClaudeObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(defaultClaudeJSON.utf8)) as? [String: Any]
        )
        let defaultServers = try XCTUnwrap(defaultClaudeObject["mcpServers"] as? [String: [String: Any]])
        let defaultPrograma = try XCTUnwrap(defaultServers["programa"])
        XCTAssertEqual(defaultPrograma["command"] as? String, mcp.path)
        XCTAssertEqual(defaultPrograma["args"] as? [String], ["--tier", "collaborate", "--ultra"])

        let defaultCodexTable = try XCTUnwrap(
            GlobalChatProviderRunner.programaMCPTable(
                executable: mcp,
                mcpTier: GlobalChatProviderRunner.ultronMCPTier(environment: [:])
            )
        )
        XCTAssertTrue(defaultCodexTable.contains(#"args=["--tier","collaborate","--ultra"]"#))

        // Valid env overrides -> observe / full
        for expectedTier in ["observe", "collaborate", "full"] {
            let resolved = GlobalChatProviderRunner.ultronMCPTier(
                environment: ["PROGRAMA_ULTRON_MCP_TIER": expectedTier]
            )
            let claudeJSON = try XCTUnwrap(
                GlobalChatProviderRunner.claudeMCPConfig(executable: mcp, mcpTier: resolved)
            )
            let claudeObject = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(claudeJSON.utf8)) as? [String: Any]
            )
            let servers = try XCTUnwrap(claudeObject["mcpServers"] as? [String: [String: Any]])
            let programa = try XCTUnwrap(servers["programa"])
            XCTAssertEqual(programa["args"] as? [String], ["--tier", expectedTier, "--ultra"])

            let codexTable = try XCTUnwrap(
                GlobalChatProviderRunner.programaMCPTable(executable: mcp, mcpTier: resolved)
            )
            XCTAssertTrue(codexTable.contains(#"args=["--tier","\#(expectedTier)","--ultra"]"#))
        }

        // Invalid direct mcpTier argument also falls back safely to collaborate
        let fallbackTable = try XCTUnwrap(
            GlobalChatProviderRunner.programaMCPTable(executable: mcp, mcpTier: "invalid-tier")
        )
        XCTAssertTrue(fallbackTable.contains(#"args=["--tier","collaborate","--ultra"]"#))
    }
}
