import Foundation
import Darwin
import TOML

/// Outcome of registering or checking MCP servers for one coding-agent CLI.
struct MCPHostApplyOutcome: Equatable, Sendable {
    let host: MCPHostKind
    /// One of `"ok"`, `"installed"`, `"pending"`, `"skipped"`, `"error"`.
    let status: String
    let detail: String
    let updatedServers: [String]
    let skippedServers: [String]
}

private indirect enum MCPCodexTOMLValue: Decodable, Equatable {
    case string(String)
    case integer(Int64)
    case float(Double)
    case boolean(Bool)
    case offsetDateTime(Date)
    case localDateTime(LocalDateTime)
    case localDate(LocalDate)
    case localTime(LocalTime)
    case array([MCPCodexTOMLValue])
    case table([String: MCPCodexTOMLValue])
    case null

    private struct Key: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: Key.self) {
            var result: [String: MCPCodexTOMLValue] = [:]
            for key in container.allKeys {
                result[key.stringValue] = try container.decode(MCPCodexTOMLValue.self, forKey: key)
            }
            self = .table(result)
            return
        }
        if var container = try? decoder.unkeyedContainer() {
            var result: [MCPCodexTOMLValue] = []
            while !container.isAtEnd {
                result.append(try container.decode(MCPCodexTOMLValue.self))
            }
            self = .array(result)
            return
        }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .boolean(value); return }
        if let value = try? container.decode(Int64.self) { self = .integer(value); return }
        if let value = try? container.decode(Double.self) { self = .float(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode(Date.self) { self = .offsetDateTime(value); return }
        if let value = try? container.decode(LocalDateTime.self) { self = .localDateTime(value); return }
        if let value = try? container.decode(LocalDate.self) { self = .localDate(value); return }
        if let value = try? container.decode(LocalTime.self) { self = .localTime(value); return }
        throw DecodingError.typeMismatch(
            MCPCodexTOMLValue.self,
            .init(codingPath: decoder.codingPath, debugDescription: "Unsupported TOML value")
        )
    }

    var tableValue: [String: MCPCodexTOMLValue]? {
        guard case .table(let value) = self else { return nil }
        return value
    }
}

extension ProgramaCLI {
    /// Live host environment honoring `$HOME`, `OPENCODE_CONFIG_DIR`, `CODEX_HOME`, `CLAUDE_CONFIG_DIR`, etc.
    func liveMCPHostEnvironment() -> MCPHostEnvironment {
        let env = ProcessInfo.processInfo.environment
        let home = Self.integrationExpandTilde("~")
        return MCPHostEnvironment(
            homeDirectory: home,
            environment: env,
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
            readFile: { try? String(contentsOfFile: $0, encoding: .utf8) }
        )
    }

    /// Evaluates MCP registration health across all 7 supported CLIs without mutating disk.
    func evaluateMCPHostRegistrations() -> [MCPHostHealthReport] {
        MCPHostRegistry.evaluateAllHosts(
            programaMCPBinary: bundledMCPBinaryPath(),
            programaCLIPath: resolvedExecutableURL()?.path,
            env: liveMCPHostEnvironment()
        )
    }

    /// Idempotently registers `programa-mcp` (and `browsee` when present) across all detected CLIs.
    /// When `dryRun` is true, plans and validates every mutation without writing any files.
    func applyMCPHostRegistrations(
        dryRun: Bool
    ) -> (outcomes: [MCPHostApplyOutcome], reports: [MCPHostHealthReport], browsee: MCPBrowseeSpec) {
        let env = liveMCPHostEnvironment()
        let mcpBinary = bundledMCPBinaryPath()
        let cliPath = resolvedExecutableURL()?.path
        let desired = MCPHostRegistry.desiredServers(
            programaMCPBinary: mcpBinary,
            programaCLIPath: cliPath,
            env: env
        )

        var outcomes: [MCPHostApplyOutcome] = []
        for host in MCPHostKind.allCases {
            let detection = MCPHostRegistry.detectHost(host, env: env)
            guard detection.detected else {
                outcomes.append(MCPHostApplyOutcome(
                    host: host,
                    status: "skipped",
                    detail: "\(host.displayName) not detected",
                    updatedServers: [],
                    skippedServers: []
                ))
                continue
            }
            guard !desired.servers.isEmpty else {
                outcomes.append(MCPHostApplyOutcome(
                    host: host,
                    status: "skipped",
                    detail: "programa-mcp binary not found next to CLI",
                    updatedServers: [],
                    skippedServers: []
                ))
                continue
            }

            do {
                let outcome: MCPHostApplyOutcome
                switch host.configFormat {
                case .toml:
                    outcome = try applyCodexTOMLMCPRegistration(
                        detection: detection,
                        desiredServers: desired.servers,
                        env: env,
                        dryRun: dryRun
                    )
                case .json:
                    outcome = try applyJSONMCPRegistration(
                        detection: detection,
                        desiredServers: desired.servers,
                        env: env,
                        dryRun: dryRun
                    )
                }
                outcomes.append(outcome)
            } catch let error as CLIError {
                outcomes.append(MCPHostApplyOutcome(
                    host: host,
                    status: "error",
                    detail: error.message,
                    updatedServers: [],
                    skippedServers: []
                ))
            } catch let error as LocalizedError {
                outcomes.append(MCPHostApplyOutcome(
                    host: host,
                    status: "error",
                    detail: error.errorDescription ?? "\(error)",
                    updatedServers: [],
                    skippedServers: []
                ))
            } catch {
                outcomes.append(MCPHostApplyOutcome(
                    host: host,
                    status: "error",
                    detail: "\(error)",
                    updatedServers: [],
                    skippedServers: []
                ))
            }
        }

        let reports = evaluateMCPHostRegistrations()
        return (outcomes, reports, desired.browsee)
    }

    // MARK: - Codex TOML Registration (with TOMLDecoder semantic verification)

    private func applyCodexTOMLMCPRegistration(
        detection: MCPHostDetection,
        desiredServers: [MCPServerSpec],
        env: MCPHostEnvironment,
        dryRun: Bool
    ) throws -> MCPHostApplyOutcome {
        let configPath = detection.configPath
        if dryRun {
            let target = try codexResolveConfigTarget(configPath)
            let snapshot = try codexReadRegularFile(target, limit: Self.codexMaximumFileBytes, refuseSymlink: true)
            let existingText: String?
            if let snapshot {
                guard let decoded = String(data: snapshot.data, encoding: .utf8) else {
                    throw CLIError(message: "\(configPath) is not valid UTF-8")
                }
                existingText = decoded
            } else {
                existingText = nil
            }
            let plan = MCPHostRegistry.planCodexTOMLRegistration(
                existingContent: existingText,
                desiredServers: desiredServers,
                commandExists: env.commandExists
            )
            switch plan {
            case .alreadyCurrent:
                return MCPHostApplyOutcome(
                    host: .codex,
                    status: "ok",
                    detail: "Already registered in \(configPath)",
                    updatedServers: [],
                    skippedServers: []
                )
            case .unparseable(let reason):
                throw CLIError(message: "\(configPath): \(reason)")
            case .update(let rendered, let updated, let skipped):
                try verifyCodexTOMLSemanticPreservation(
                    original: existingText ?? "",
                    rendered: rendered,
                    updatedServers: updated,
                    path: configPath
                )
                return MCPHostApplyOutcome(
                    host: .codex,
                    status: "pending",
                    detail: "Would register \(updated.joined(separator: ", ")) in \(configPath)",
                    updatedServers: updated,
                    skippedServers: skipped
                )
            }
        }

        let codexDir = (configPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: codexDir, withIntermediateDirectories: true, attributes: nil)
        let lockDir: String
        if let resolved = codexDir.withCString({ realpath($0, nil) }) {
            defer { free(resolved) }
            lockDir = String(cString: resolved)
        } else {
            lockDir = codexDir
        }

        return try withCodexHooksLock(at: lockDir) {
            let target = try codexResolveConfigTarget(configPath)
            let snapshot = try codexReadRegularFile(target, limit: Self.codexMaximumFileBytes, refuseSymlink: true)
            let existingText: String?
            if let snapshot {
                guard let decoded = String(data: snapshot.data, encoding: .utf8) else {
                    throw CLIError(message: "\(configPath) is not valid UTF-8")
                }
                existingText = decoded
            } else {
                existingText = nil
            }

            let plan = MCPHostRegistry.planCodexTOMLRegistration(
                existingContent: existingText,
                desiredServers: desiredServers,
                commandExists: env.commandExists
            )
            switch plan {
            case .alreadyCurrent:
                return MCPHostApplyOutcome(
                    host: .codex,
                    status: "ok",
                    detail: "Already registered in \(configPath)",
                    updatedServers: [],
                    skippedServers: []
                )
            case .unparseable(let reason):
                throw CLIError(message: "\(configPath): \(reason)")
            case .update(let rendered, let updated, let skipped):
                try verifyCodexTOMLSemanticPreservation(
                    original: existingText ?? "",
                    rendered: rendered,
                    updatedServers: updated,
                    path: configPath
                )
                let newData = Data(rendered.utf8)
                guard (snapshot?.data ?? Data()) != newData else {
                    return MCPHostApplyOutcome(
                        host: .codex,
                        status: "ok",
                        detail: "Already registered in \(configPath)",
                        updatedServers: [],
                        skippedServers: skipped
                    )
                }
                try codexAtomicWrite(newData, to: target, mode: snapshot?.mode ?? 0o600)
                return MCPHostApplyOutcome(
                    host: .codex,
                    status: "installed",
                    detail: "Registered \(updated.joined(separator: ", ")) in \(configPath)",
                    updatedServers: updated,
                    skippedServers: skipped
                )
            }
        }
    }

    private func parseMCPCodexTOML(_ source: String, path: String) throws -> MCPCodexTOMLValue {
        let decoder = TOMLDecoder()
        decoder.limits = .init(
            maxInputSize: Self.codexMaximumFileBytes,
            maxDepth: 128,
            maxTableKeys: 100_000,
            maxArrayLength: 100_000,
            maxStringLength: Self.codexMaximumFileBytes
        )
        do {
            return .table(try decoder.decode([String: MCPCodexTOMLValue].self, from: source))
        } catch {
            throw CLIError(message: "\(path) is not valid TOML: \(error.localizedDescription)")
        }
    }

    /// Parses both original and rendered Codex `config.toml` via `TOMLDecoder` and verifies that
    /// every key outside `mcp_servers.{programa,browsee}` (including `approval_policy`,
    /// `sandbox_mode`, `[profiles.*]`, `[features]`, `[hooks.*]`, and sibling MCP servers) is
    /// semantically identical before committing to disk.
    private func verifyCodexTOMLSemanticPreservation(
        original: String,
        rendered: String,
        updatedServers: [String],
        path: String
    ) throws {
        let originalTree = try parseMCPCodexTOML(original, path: path)
        let renderedTree = try parseMCPCodexTOML(rendered, path: path)
        let managed = Set(updatedServers)

        let strippedOriginal = Self.strippingManagedCodexMCPServers(originalTree, serverNames: managed)
        let strippedRendered = Self.strippingManagedCodexMCPServers(renderedTree, serverNames: managed)
        guard strippedOriginal == strippedRendered else {
            throw CLIError(
                message: "Codex config verification failed: non-MCP settings in \(path) would change; refusing to write"
            )
        }
    }

    private static func strippingManagedCodexMCPServers(
        _ tree: MCPCodexTOMLValue,
        serverNames: Set<String>
    ) -> MCPCodexTOMLValue? {
        var root = tree.tableValue ?? [:]
        if var servers = root["mcp_servers"]?.tableValue {
            for name in serverNames {
                servers.removeValue(forKey: name)
            }
            root["mcp_servers"] = .table(servers)
        }
        func pruned(_ value: MCPCodexTOMLValue) -> MCPCodexTOMLValue? {
            guard case .table(let table) = value else { return value }
            let kept = table.compactMapValues(pruned)
            return kept.isEmpty ? nil : .table(kept)
        }
        return pruned(.table(root))
    }

    // MARK: - JSON Host Registration

    private func applyJSONMCPRegistration(
        detection: MCPHostDetection,
        desiredServers: [MCPServerSpec],
        env: MCPHostEnvironment,
        dryRun: Bool
    ) throws -> MCPHostApplyOutcome {
        let host = detection.host
        let configPath = detection.configPath
        let target = try codexResolveConfigTarget(configPath)

        let existingText: String?
        let existingMode: mode_t?
        if let snapshot = try codexReadRegularFile(target, limit: Self.codexMaximumFileBytes, refuseSymlink: true) {
            guard let decoded = String(data: snapshot.data, encoding: .utf8) else {
                throw CLIError(message: "\(configPath) is not valid UTF-8")
            }
            existingText = decoded
            existingMode = snapshot.mode
        } else {
            existingText = nil
            existingMode = nil
        }

        let plan = MCPHostRegistry.planJSONRegistration(
            host: host,
            existingContent: existingText,
            existingJSONCPath: detection.siblingJSONCPath,
            desiredServers: desiredServers,
            commandExists: env.commandExists
        )

        switch plan {
        case .alreadyCurrent:
            return MCPHostApplyOutcome(
                host: host,
                status: "ok",
                detail: "Already registered in \(configPath)",
                updatedServers: [],
                skippedServers: []
            )
        case .unparseable(let reason):
            throw CLIError(message: "\(configPath): \(reason)")
        case .update(let rendered, let updated, let skipped):
            if dryRun {
                return MCPHostApplyOutcome(
                    host: host,
                    status: "pending",
                    detail: "Would register \(updated.joined(separator: ", ")) in \(configPath)",
                    updatedServers: updated,
                    skippedServers: skipped
                )
            }
            let parentDir = (target as NSString).deletingLastPathComponent
            if !FileManager.default.fileExists(atPath: parentDir) {
                let dirPermissions: [FileAttributeKey: Any]? = host.prefersRestrictedFileMode
                    ? [.posixPermissions: 0o700]
                    : [.posixPermissions: 0o755]
                try FileManager.default.createDirectory(
                    atPath: parentDir,
                    withIntermediateDirectories: true,
                    attributes: dirPermissions
                )
            }
            let defaultMode: mode_t = host.prefersRestrictedFileMode ? 0o600 : 0o644
            try codexAtomicWrite(Data(rendered.utf8), to: target, mode: existingMode ?? defaultMode)
            return MCPHostApplyOutcome(
                host: host,
                status: "installed",
                detail: "Registered \(updated.joined(separator: ", ")) in \(configPath)",
                updatedServers: updated,
                skippedServers: skipped
            )
        }
    }
}
