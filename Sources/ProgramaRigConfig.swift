import Foundation

enum ProgramaRigProvider: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case claude
    case codex
    case agy
    case shell
}

struct ProgramaRigSeatConfig: Codable, Sendable, Equatable, Hashable {
    var name: String
    var role: String?
    var provider: ProgramaRigProvider
    var prompt: String?
    var worktree: Bool?
    var permissionMode: String?

    private enum CodingKeys: String, CodingKey {
        case name
        case role
        case provider
        case prompt
        case worktree
        case permissionMode
    }

    init(
        name: String,
        role: String? = nil,
        provider: ProgramaRigProvider = .shell,
        prompt: String? = nil,
        worktree: Bool? = nil,
        permissionMode: String? = nil
    ) {
        self.name = name
        self.role = role
        self.provider = provider
        self.prompt = prompt
        self.worktree = worktree
        self.permissionMode = permissionMode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        role = try container.decodeIfPresent(String.self, forKey: .role)
        provider = try container.decodeIfPresent(ProgramaRigProvider.self, forKey: .provider) ?? .shell
        prompt = try container.decodeIfPresent(String.self, forKey: .prompt)
        worktree = try container.decodeIfPresent(Bool.self, forKey: .worktree)
        permissionMode = try container.decodeIfPresent(String.self, forKey: .permissionMode)

        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Rig seat name must not be blank"
                )
            )
        }
    }

    /// Builds the shell command line (without trailing newline) to launch this seat's provider
    /// with its optional permission mode and role prompt, or `nil` for a plain interactive shell.
    func launchCommand() -> String? {
        let trimmedPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyPrompt = (trimmedPrompt?.isEmpty == false) ? trimmedPrompt : nil
        let trimmedPermission = permissionMode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyPermission = (trimmedPermission?.isEmpty == false) ? trimmedPermission : nil

        switch provider {
        case .claude:
            var parts = ["claude"]
            if let mode = nonEmptyPermission {
                parts.append("--permission-mode")
                parts.append(Self.shellQuote(mode))
            }
            if let promptText = nonEmptyPrompt {
                parts.append(Self.shellQuote(promptText))
            }
            return parts.joined(separator: " ")

        case .codex:
            var parts = ["codex"]
            if let mode = nonEmptyPermission {
                parts.append("--ask-for-approval")
                parts.append(Self.shellQuote(mode))
            }
            if let promptText = nonEmptyPrompt {
                parts.append(Self.shellQuote(promptText))
            }
            return parts.joined(separator: " ")

        case .agy:
            var parts = ["agy"]
            if let promptText = nonEmptyPrompt {
                parts.append(Self.shellQuote(promptText))
            }
            return parts.joined(separator: " ")

        case .shell:
            return nonEmptyPrompt
        }
    }

    private static func shellQuote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }
}

struct ProgramaRigConfig: Codable, Sendable, Equatable, Hashable {
    var description: String?
    var seats: [ProgramaRigSeatConfig]

    private enum CodingKeys: String, CodingKey {
        case description
        case seats
    }

    init(description: String? = nil, seats: [ProgramaRigSeatConfig]) {
        self.description = description
        self.seats = seats
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        seats = try container.decode([ProgramaRigSeatConfig].self, forKey: .seats)
        if seats.isEmpty {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Rig config must define at least one seat"
                )
            )
        }
    }

    static let defaultTeamPresetName = "team"

    static let defaultTeamPreset = ProgramaRigConfig(
        description: "Builder (Claude) + Reviewer (Codex)",
        seats: [
            ProgramaRigSeatConfig(
                name: "builder",
                role: "Builder",
                provider: .claude,
                prompt: "You are the Builder seat. Implement the requested changes cleanly, run verification checks, and summarize your diff for the Reviewer.",
                worktree: false,
                permissionMode: nil
            ),
            ProgramaRigSeatConfig(
                name: "reviewer",
                role: "Reviewer",
                provider: .codex,
                prompt: "You are the Reviewer seat. Review the Builder's changes for correctness, edge cases, regressions, and adherence to project standards.",
                worktree: false,
                permissionMode: nil
            )
        ]
    )
}
