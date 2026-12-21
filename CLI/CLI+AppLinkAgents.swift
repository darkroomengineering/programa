import Foundation

extension ProgramaCLI {
    func printAppLinkAgentConfig(for client: String) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let surface = environment["PROGRAMA_SURFACE_ID"].flatMap(UUID.init(uuidString:)),
              let executable = resolvedExecutableURL()?.path else { return }
        let session = "programa-\(surface.uuidString)"
        let peers = DarkroomPeer.allCases.filter { peer in
            guard peer.supportsAgentMCP else { return false }
            if peer == .browsee { return browseeInstallation() != nil }
            guard let install = peer.installation() else { return false }
            return install.entryPoint != nil && install.advertisesStatus
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        switch client {
        case "claude":
            guard let existing = claudeAppLinkRegistrations(environment: environment) else { return }
            var servers: [String: [String: StringOrArguments]] = [:]
            if FileManager.default.isExecutableFile(atPath: (executable as NSString).deletingLastPathComponent + "/programa-mcp") {
                servers["programa"] = ["command": .string((executable as NSString).deletingLastPathComponent + "/programa-mcp")]
            }
            for peer in peers where existing[peer.rawValue]?.allSatisfy({ isOwnedBrowseeRegistration($0, peer: peer, executable: executable) }) != false {
                servers[peer.rawValue] = [
                    "command": .string(executable),
                    "args": .args(["apps", "mcp", peer.rawValue, "--session", session])
                ]
            }
            guard !servers.isEmpty else { return }
            print(String(decoding: try encoder.encode(["mcpServers": servers]), as: UTF8.self))
        case "codex":
            guard !peers.isEmpty,
                  let codex = resolveCodexExecutable(searchPath: environment["PATH"]),
                  let data = DarkroomPeer.readCommand(URL(fileURLWithPath: codex), arguments: ["mcp", "list", "--json"], byteLimit: 524_288),
                  let existing = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            for peer in peers {
                let args = String(decoding: try encoder.encode(["apps", "mcp", peer.rawValue, "--session", session]), as: UTF8.self)
                if let entry = existing.first(where: { $0["name"] as? String == peer.rawValue }) {
                    guard entry["enabled"] as? Bool != false,
                          let transport = entry["transport"] as? [String: Any] else { continue }
                    if isOwnedBrowseeRegistration(transport, peer: peer, executable: executable) {
                        print("mcp_servers.\(peer.rawValue).args=\(args)")
                    } else if peer == .browsee, let helper = browseeInstallation()?.helper,
                              plainStdioArguments(transport, command: helper) == [] {
                        // Codex filters the pane environment. Preserve the registered command.
                        let scoped = String(decoding: try encoder.encode(["--session", session]), as: UTF8.self)
                        print("mcp_servers.browsee.args=\(scoped)")
                    }
                    continue
                }
                let command = String(decoding: try encoder.encode(executable), as: UTF8.self)
                print("mcp_servers.\(peer.rawValue)={ command = \(command), args = \(args) }")
            }
        default:
            throw CLIError(message: "Unknown MCP agent client: \(client)")
        }
    }

    private enum StringOrArguments: Encodable {
        case string(String)
        case args([String])

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .string(let value): try container.encode(value)
            case .args(let value): try container.encode(value)
            }
        }
    }

    private func isOwnedBrowseeRegistration(_ entry: [String: Any], peer: DarkroomPeer, executable: String) -> Bool {
        guard peer == .browsee, let args = plainStdioArguments(entry, command: executable) else { return false }
        return args == ["browsee", "mcp"] || args == ["browsee", "mcp", "--session", "programa"]
    }

    private func plainStdioArguments(_ entry: [String: Any], command: String) -> [String]? {
        guard let registered = entry["command"] as? String,
              URL(fileURLWithPath: registered).resolvingSymlinksInPath() == URL(fileURLWithPath: command).resolvingSymlinksInPath(),
              let args = entry["args"] as? [String],
              entry["env"] == nil || entry["env"] is NSNull || (entry["env"] as? [String: Any])?.isEmpty == true,
              entry["env_vars"] == nil || entry["env_vars"] is NSNull || (entry["env_vars"] as? [String])?.isEmpty == true,
              entry["cwd"] is NSNull || entry["cwd"] == nil,
              entry["type"] == nil || entry["type"] as? String == "stdio" else { return nil }
        return args
    }

    private func claudeAppLinkRegistrations(environment: [String: String]) -> [String: [[String: Any]]]? {
        let fm = FileManager.default
        let home = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : Self.integrationExpandTilde($0) }
            ?? Self.integrationExpandTilde("~")
        var registrations: [String: [[String: Any]]] = [:]
        func collect(_ root: [String: Any]) {
            for (name, entry) in root["mcpServers"] as? [String: Any] ?? [:] {
                registrations[name, default: []].append(entry as? [String: Any] ?? [:])
            }
            for key in ["disabledMcpServers", "disabledMcpjsonServers"] {
                for name in root[key] as? [String] ?? [] {
                    registrations[name, default: []].append([:])
                }
            }
        }
        func readConfig(_ path: String) -> [String: Any]? {
            guard fm.fileExists(atPath: path) else { return [:] }
            guard let attributes = try? fm.attributesOfItem(atPath: path),
                  let size = attributes[.size] as? Int, size < 16 * 1024 * 1024,
                  let data = fm.contents(atPath: path) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        guard let user = readConfig((home as NSString).appendingPathComponent(".claude.json")) else { return nil }
        collect(user)
        let settingsHome = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : Self.integrationExpandTilde($0) }
            ?? Self.integrationExpandTilde("~/.claude")
        guard let settings = readConfig((settingsHome as NSString).appendingPathComponent("settings.json")),
              let managed = readConfig("/Library/Application Support/ClaudeCode/managed-mcp.json") else { return nil }
        collect(settings)
        collect(managed)
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath).resolvingSymlinksInPath()
        let projects = user["projects"] as? [String: [String: Any]] ?? [:]
        for (path, configuration) in projects where cwd.path == path || cwd.path.hasPrefix(path + "/") {
            collect(configuration)
        }
        var folder = cwd
        while true {
            for name in [".mcp.json", ".claude/settings.json", ".claude/settings.local.json"] {
                guard let config = readConfig(folder.appendingPathComponent(name).path) else { return nil }
                collect(config)
            }
            let parent = folder.deletingLastPathComponent()
            if parent.path == folder.path || folder.path == "/" { break }
            folder = parent
        }
        return registrations
    }
}
