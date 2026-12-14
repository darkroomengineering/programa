import Foundation

// MARK: - Workspace Blueprint Models

/// Execution mode for a declarative workspace blueprint.
nonisolated enum WorkspaceBlueprintMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case terminal
    case agent
    case worktreeTerminal
    case worktreeAgent

    var usesWorktree: Bool {
        self == .worktreeTerminal || self == .worktreeAgent
    }

    var launchesAgent: Bool {
        self == .agent || self == .worktreeAgent
    }
}

/// Supported coding-agent providers for agent-mode blueprints.
nonisolated enum WorkspaceBlueprintProvider: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case claude
    case codex

    var globalChatProvider: GlobalChatProvider {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        }
    }
}

/// Discovery origin of a workspace blueprint. Repo-local blueprints override user-global ones by `id`.
nonisolated enum WorkspaceBlueprintSource: String, Codable, Sendable, Equatable, Hashable {
    case repo
    case user
}

/// Versioned declarative workspace blueprint for 1-tap desktop, mobile, and socket launch.
nonisolated struct WorkspaceBlueprint: Codable, Sendable, Identifiable, Equatable, Hashable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var id: String
    var name: String
    var description: String?
    var icon: String?
    var mode: WorkspaceBlueprintMode
    var layout: String?
    var provider: WorkspaceBlueprintProvider?
    var command: String?
    var promptTemplate: String?
    var baseBranch: String?
    var verifyCommand: String?
    var source: WorkspaceBlueprintSource
    var sourcePath: String?

    init(
        schemaVersion: Int = WorkspaceBlueprint.currentSchemaVersion,
        id: String,
        name: String,
        description: String? = nil,
        icon: String? = nil,
        mode: WorkspaceBlueprintMode,
        layout: String? = nil,
        provider: WorkspaceBlueprintProvider? = nil,
        command: String? = nil,
        promptTemplate: String? = nil,
        baseBranch: String? = nil,
        verifyCommand: String? = nil,
        source: WorkspaceBlueprintSource = .repo,
        sourcePath: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.description = description
        self.icon = icon
        self.mode = mode
        self.layout = layout
        self.provider = provider
        self.command = command
        self.promptTemplate = promptTemplate
        self.baseBranch = baseBranch
        self.verifyCommand = verifyCommand
        self.source = source
        self.sourcePath = sourcePath
    }

    func toV2Dictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "schema_version": schemaVersion,
            "id": id,
            "name": name,
            "mode": mode.rawValue,
            "source": source.rawValue,
        ]
        if let description { dict["description"] = description }
        if let icon { dict["icon"] = icon }
        if let layout { dict["layout"] = layout }
        if let provider { dict["provider"] = provider.rawValue }
        if let command { dict["command"] = command }
        if let promptTemplate { dict["prompt_template"] = promptTemplate }
        if let baseBranch { dict["base_branch"] = baseBranch }
        if let verifyCommand { dict["verify_command"] = verifyCommand }
        if let sourcePath { dict["source_path"] = sourcePath }
        return dict
    }
}

/// Non-fatal diagnostic recorded when a blueprint file or entry is skipped during discovery.
nonisolated struct WorkspaceBlueprintDiagnostic: Error, Sendable, Equatable, Hashable {
    enum Code: String, Codable, Sendable, Equatable, Hashable {
        case fileTooLarge
        case emptyFile
        case pathTraversal
        case notRegularFile
        case unreadableFile
        case malformedJSON
        case duplicateKey
        case unsupportedSchemaVersion
        case invalidID
        case invalidField
        case duplicateID
        case limitExceeded
    }

    var code: Code
    var source: WorkspaceBlueprintSource
    var path: String
    var blueprintID: String?
    var message: String

    func toV2Dictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "code": code.rawValue,
            "source": source.rawValue,
            "path": path,
            "message": message,
        ]
        if let blueprintID { dict["blueprint_id"] = blueprintID }
        return dict
    }
}

/// Output of blueprint discovery: valid resolved blueprints plus diagnostics for skipped files/entries.
nonisolated struct WorkspaceBlueprintDiscoveryResult: Sendable, Equatable {
    var blueprints: [WorkspaceBlueprint]
    var diagnostics: [WorkspaceBlueprintDiagnostic]

    func blueprint(id: String) -> WorkspaceBlueprint? {
        blueprints.first { $0.id == id }
    }
}

// MARK: - Launch Overrides, Errors & Pure Launch Plan

/// Caller-supplied overrides applied when resolving a blueprint into a concrete launch plan.
nonisolated struct WorkspaceBlueprintLaunchOverrides: Sendable, Equatable {
    var branch: String?
    var baseBranch: String?
    var input: String?
    var title: String?
    var layout: String?
    var provider: WorkspaceBlueprintProvider?
    /// Defaults to `false` so remote, mobile, and socket calls never steal desktop focus.
    var select: Bool

    init(
        branch: String? = nil,
        baseBranch: String? = nil,
        input: String? = nil,
        title: String? = nil,
        layout: String? = nil,
        provider: WorkspaceBlueprintProvider? = nil,
        select: Bool = false
    ) {
        self.branch = branch
        self.baseBranch = baseBranch
        self.input = input
        self.title = title
        self.layout = layout
        self.provider = provider
        self.select = select
    }
}

nonisolated enum WorkspaceBlueprintLaunchError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidRepoRoot(String)
    case invalidBlueprint(String)
    case invalidBranch(String)
    case invalidBaseBranch(String)
    case invalidLayout(String)
    case invalidTitle(String)
    case invalidInput(String)
    case layoutNotFound(String)
    case blueprintNotFound(String)
    case storageFailed(String)
    case unavailable(String)

    var description: String {
        switch self {
        case .invalidRepoRoot(let detail): return "Invalid repository root: \(detail)"
        case .invalidBlueprint(let detail): return "Invalid blueprint: \(detail)"
        case .invalidBranch(let detail): return "Invalid branch name: \(detail)"
        case .invalidBaseBranch(let detail): return "Invalid base branch name: \(detail)"
        case .invalidLayout(let detail): return "Invalid layout name: \(detail)"
        case .invalidTitle(let detail): return "Invalid workspace title: \(detail)"
        case .invalidInput(let detail): return "Invalid launch input: \(detail)"
        case .layoutNotFound(let name): return "No saved layout or preset named '\(name)'"
        case .blueprintNotFound(let id): return "No workspace blueprint with id '\(id)'"
        case .storageFailed(let detail): return "Failed to prepare launch storage: \(detail)"
        case .unavailable(let detail): return detail
        }
    }
}

/// Pure, concrete workspace creation parameters resolved from `(blueprint, repoRoot, overrides)`.
nonisolated struct WorkspaceBlueprintLaunchPlan: Sendable, Equatable {
    var blueprintID: String
    var blueprintName: String
    var source: WorkspaceBlueprintSource
    var mode: WorkspaceBlueprintMode
    var repoRoot: String
    var repoName: String
    var workingDirectory: String
    var usesWorktree: Bool
    var worktreeBranch: String?
    var baseBranch: String?
    var layout: String?
    var workspaceTitle: String
    var provider: WorkspaceBlueprintProvider?
    var initialCommand: String?
    var agentPrompt: String?
    var verifyCommand: String?
    var select: Bool

    /// Resolves `(blueprint, repoRoot, overrides)` into concrete workspace launch parameters
    /// with single-pass `{{branch}}`, `{{repo}}`, and `{{input}}` template substitution.
    static func resolve(
        blueprint: WorkspaceBlueprint,
        repoRoot: String,
        overrides: WorkspaceBlueprintLaunchOverrides = .init(),
        worktreeBaseDirectory: String? = nil
    ) throws -> WorkspaceBlueprintLaunchPlan {
        guard WorkspaceBlueprintStore.isValidID(blueprint.id) else {
            throw WorkspaceBlueprintLaunchError.invalidBlueprint("invalid blueprint id '\(blueprint.id)'")
        }
        let trimmedBlueprintName = blueprint.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBlueprintName.isEmpty,
              trimmedBlueprintName.utf8.count <= WorkspaceBlueprintStore.maxNameLength,
              !WorkspaceBlueprintStore.containsDisallowedCharacters(trimmedBlueprintName, allowNewlines: false) else {
            throw WorkspaceBlueprintLaunchError.invalidBlueprint("invalid blueprint name")
        }

        let expandedRepoRoot = (repoRoot.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard !expandedRepoRoot.isEmpty,
              expandedRepoRoot.hasPrefix("/"),
              !WorkspaceBlueprintStore.containsDisallowedCharacters(expandedRepoRoot, allowNewlines: false) else {
            throw WorkspaceBlueprintLaunchError.invalidRepoRoot("must be a non-empty absolute path")
        }
        let normalizedRepoRoot = URL(fileURLWithPath: expandedRepoRoot, isDirectory: true).standardizedFileURL.path
        let repoName = GitWorktreeManager.repoName(forRepoRoot: normalizedRepoRoot)

        // Validate optional overrides
        let overrideBranch = try validateOptionalBranch(overrides.branch, isBase: false)
        let overrideBaseBranch = try validateOptionalBranch(overrides.baseBranch, isBase: true)
        let blueprintBaseBranch = try validateOptionalBranch(blueprint.baseBranch, isBase: true)
        let resolvedBaseBranch = overrideBaseBranch ?? blueprintBaseBranch

        let overrideLayout = try validateOptionalLayout(overrides.layout)
        let blueprintLayout = try validateOptionalLayout(blueprint.layout)
        let resolvedLayout = overrideLayout ?? blueprintLayout

        let resolvedTitle: String
        if let rawTitle = overrides.title?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty {
            guard rawTitle.utf8.count <= WorkspaceBlueprintStore.maxNameLength,
                  !WorkspaceBlueprintStore.containsDisallowedCharacters(rawTitle, allowNewlines: false) else {
                throw WorkspaceBlueprintLaunchError.invalidTitle("title exceeds length limit or contains disallowed characters")
            }
            resolvedTitle = rawTitle
        } else {
            resolvedTitle = trimmedBlueprintName
        }

        let resolvedInput: String?
        if let rawInput = overrides.input {
            let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                resolvedInput = nil
            } else {
                guard trimmed.utf8.count <= WorkspaceBlueprintStore.maxInputLength,
                      !WorkspaceBlueprintStore.containsDisallowedCharacters(trimmed, allowNewlines: true) else {
                    throw WorkspaceBlueprintLaunchError.invalidInput("input exceeds length limit or contains disallowed characters")
                }
                resolvedInput = trimmed
            }
        } else {
            resolvedInput = nil
        }

        let worktreeBranch: String?
        if blueprint.mode.usesWorktree {
            if let overrideBranch {
                worktreeBranch = overrideBranch
            } else {
                worktreeBranch = defaultWorktreeBranch(forBlueprintID: blueprint.id)
            }
        } else {
            worktreeBranch = nil
        }

        let templateBranch = worktreeBranch ?? overrideBranch ?? resolvedBaseBranch ?? ""
        let templateVariables: [String: String] = [
            "branch": templateBranch,
            "repo": repoName,
            "input": resolvedInput ?? "",
        ]

        let resolvedProvider: WorkspaceBlueprintProvider?
        let resolvedInitialCommand: String?
        let resolvedAgentPrompt: String?

        if blueprint.mode.launchesAgent {
            resolvedProvider = overrides.provider ?? blueprint.provider ?? .claude
            resolvedInitialCommand = nil
            if let promptTemplate = blueprint.promptTemplate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !promptTemplate.isEmpty {
                let substituted = substituteTemplate(promptTemplate, variables: templateVariables)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                resolvedAgentPrompt = substituted.isEmpty ? nil : substituted
            } else {
                resolvedAgentPrompt = resolvedInput
            }
        } else {
            resolvedProvider = nil
            resolvedAgentPrompt = nil
            if let commandTemplate = blueprint.command?.trimmingCharacters(in: .whitespacesAndNewlines),
               !commandTemplate.isEmpty {
                let substituted = substituteTemplate(commandTemplate, variables: templateVariables)
                let cleaned = WorkspaceBlueprintStore.sanitizeForExecution(substituted)
                resolvedInitialCommand = cleaned.isEmpty ? nil : cleaned
            } else {
                resolvedInitialCommand = nil
            }
        }

        let resolvedVerifyCommand: String?
        if let verifyTemplate = blueprint.verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
           !verifyTemplate.isEmpty {
            let substituted = substituteTemplate(verifyTemplate, variables: templateVariables)
            let cleaned = WorkspaceBlueprintStore.sanitizeForExecution(substituted)
            resolvedVerifyCommand = cleaned.isEmpty ? nil : cleaned
        } else {
            resolvedVerifyCommand = nil
        }

        let workingDirectory: String
        if let worktreeBranch,
           let worktreeBaseDirectory,
           !worktreeBaseDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expandedBase = (worktreeBaseDirectory as NSString).expandingTildeInPath
            let branchSlug = GitWorktreeManager.branchSlug(worktreeBranch)
            workingDirectory = ((expandedBase as NSString)
                .appendingPathComponent(repoName) as NSString)
                .appendingPathComponent(branchSlug)
        } else {
            workingDirectory = normalizedRepoRoot
        }

        return WorkspaceBlueprintLaunchPlan(
            blueprintID: blueprint.id,
            blueprintName: trimmedBlueprintName,
            source: blueprint.source,
            mode: blueprint.mode,
            repoRoot: normalizedRepoRoot,
            repoName: repoName,
            workingDirectory: workingDirectory,
            usesWorktree: blueprint.mode.usesWorktree,
            worktreeBranch: worktreeBranch,
            baseBranch: resolvedBaseBranch,
            layout: resolvedLayout,
            workspaceTitle: resolvedTitle,
            provider: resolvedProvider,
            initialCommand: resolvedInitialCommand,
            agentPrompt: resolvedAgentPrompt,
            verifyCommand: resolvedVerifyCommand,
            select: overrides.select
        )
    }

    /// Single-pass `{{branch}}` / `{{repo}}` / `{{input}}` substitution. Values injected for one
    /// variable are never re-scanned for further `{{...}}` placeholders, and unknown placeholders
    /// are preserved literally.
    static func substituteTemplate(_ template: String, variables: [String: String]) -> String {
        guard !variables.isEmpty, template.contains("{{") else { return template }
        guard let regex = try? NSRegularExpression(pattern: "\\{\\{\\s*([a-zA-Z0-9_]+)\\s*\\}\\}") else {
            return template
        }

        let nsTemplate = template as NSString
        let fullRange = NSRange(location: 0, length: nsTemplate.length)
        var result = ""
        var lastEnd = 0

        for match in regex.matches(in: template, range: fullRange) {
            let matchRange = match.range
            result += nsTemplate.substring(with: NSRange(location: lastEnd, length: matchRange.location - lastEnd))

            let key = nsTemplate.substring(with: match.range(at: 1))
            if let value = variables[key] {
                result += value
            } else {
                result += nsTemplate.substring(with: matchRange)
            }
            lastEnd = matchRange.location + matchRange.length
        }

        result += nsTemplate.substring(from: lastEnd)
        return result
    }

    static func defaultWorktreeBranch(forBlueprintID id: String) -> String {
        var slug = id.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        while slug.hasSuffix(".lock") {
            slug = String(slug.dropLast(".lock".count))
        }
        if slug.isEmpty { slug = "workspace" }
        let candidate = "blueprint/\(slug)"
        return WorkspaceBlueprintStore.isValidBranchName(candidate) ? candidate : "blueprint/workspace"
    }

    private static func validateOptionalBranch(_ raw: String?, isBase: Bool) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard WorkspaceBlueprintStore.isValidBranchName(trimmed) else {
            throw isBase
                ? WorkspaceBlueprintLaunchError.invalidBaseBranch(trimmed)
                : WorkspaceBlueprintLaunchError.invalidBranch(trimmed)
        }
        return trimmed
    }

    private static func validateOptionalLayout(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard WorkspaceBlueprintStore.isValidLayoutName(trimmed) else {
            throw WorkspaceBlueprintLaunchError.invalidLayout(trimmed)
        }
        return trimmed
    }
}

// MARK: - WorkspaceBlueprintStore

/// Stateless, thread-safe store that discovers and validates workspace blueprints from:
/// 1. `<repoRoot>/.programa/blueprints/*.json` (highest precedence)
/// 2. `<repoRoot>/programa.json` (`blueprints` array)
/// 3. `~/.config/programa/blueprints/*.json` (user-global fallback; repo overrides user by `id`)
nonisolated struct WorkspaceBlueprintStore: Sendable {
    static let shared = WorkspaceBlueprintStore()

    static let maxFileSizeBytes = 64 * 1024
    static let maxBlueprintsPerSource = 128
    static let maxIDLength = 64
    static let maxNameLength = 120
    static let maxDescriptionLength = 500
    static let maxIconLength = 64
    static let maxLayoutLength = 128
    static let maxBranchLength = 256
    static let maxCommandLength = 4_096
    static let maxPromptTemplateLength = 16_384
    static let maxInputLength = 16_384

    static let defaultUserBlueprintsDirectoryURL: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = (home as NSString).appendingPathComponent(".config/programa/blueprints")
        return URL(fileURLWithPath: path, isDirectory: true)
    }()

    let userBlueprintsDirectoryURL: URL

    init(userBlueprintsDirectoryURL: URL = WorkspaceBlueprintStore.defaultUserBlueprintsDirectoryURL) {
        self.userBlueprintsDirectoryURL = userBlueprintsDirectoryURL
    }

    // MARK: - Discovery

    /// Discovers blueprints across repo-local and user-global locations.
    /// Malformed, oversized, or escaping files are skipped with diagnostics instead of failing discovery.
    func discover(repoRoot: String?) -> WorkspaceBlueprintDiscoveryResult {
        var resolved: [WorkspaceBlueprint] = []
        var seenByID: [String: WorkspaceBlueprintSource] = [:]
        var diagnostics: [WorkspaceBlueprintDiagnostic] = []

        if let rawRepoRoot = repoRoot?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawRepoRoot.isEmpty {
            let expanded = (rawRepoRoot as NSString).expandingTildeInPath
            let repoURL = URL(fileURLWithPath: expanded, isDirectory: true)

            // 1. <repoRoot>/.programa/blueprints/*.json
            let repoBlueprintsDir = repoURL
                .appendingPathComponent(".programa", isDirectory: true)
                .appendingPathComponent("blueprints", isDirectory: true)
            loadDirectory(
                repoBlueprintsDir,
                containingRoot: repoURL,
                source: .repo,
                into: &resolved,
                seenByID: &seenByID,
                diagnostics: &diagnostics
            )

            // 2. Optional `blueprints` array in <repoRoot>/programa.json
            let programaConfigURL = repoURL.appendingPathComponent("programa.json", isDirectory: false)
            loadEmbeddedBlueprints(
                fromProgramaConfigAt: programaConfigURL,
                repoURL: repoURL,
                into: &resolved,
                seenByID: &seenByID,
                diagnostics: &diagnostics
            )
        }

        // 3. User-global ~/.config/programa/blueprints/*.json (repo overrides user by `id`)
        loadDirectory(
            userBlueprintsDirectoryURL,
            containingRoot: nil,
            source: .user,
            into: &resolved,
            seenByID: &seenByID,
            diagnostics: &diagnostics
        )

        resolved.sort { lhs, rhs in
            let cmp = lhs.name.localizedStandardCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }

        return WorkspaceBlueprintDiscoveryResult(blueprints: resolved, diagnostics: diagnostics)
    }

    func blueprint(id: String, repoRoot: String?) -> WorkspaceBlueprint? {
        guard Self.isValidID(id) else { return nil }
        return discover(repoRoot: repoRoot).blueprint(id: id)
    }

    // MARK: - Validation Helpers

    /// Safe blueprint id slug: ASCII `[a-zA-Z0-9._-]`, non-empty, <= 64 bytes, no leading `.`, no `..`.
    static func isValidID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= maxIDLength else { return false }
        guard id != ".", id != "..", !id.hasPrefix("."), !id.contains("..") else { return false }
        for scalar in id.unicodeScalars {
            let v = scalar.value
            let isAlphaNum = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
            let isPunct = v == 0x2E || v == 0x5F || v == 0x2D // . _ -
            if !isAlphaNum && !isPunct {
                return false
            }
        }
        return true
    }

    static func isValidLayoutName(_ layout: String) -> Bool {
        let trimmed = layout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == layout,
              trimmed.utf8.count <= maxLayoutLength,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !containsDisallowedCharacters(trimmed, allowNewlines: false) else {
            return false
        }
        return true
    }

    static func isValidBranchName(_ branch: String) -> Bool {
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == branch,
              trimmed.utf8.count <= maxBranchLength,
              !trimmed.hasPrefix("-"),
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("."),
              !trimmed.hasSuffix("/"),
              !trimmed.hasSuffix("."),
              !trimmed.hasSuffix(".lock"),
              !trimmed.contains(".."),
              !trimmed.contains("//"),
              !trimmed.contains("@{"),
              !trimmed.contains("\\"),
              !containsDisallowedCharacters(trimmed, allowNewlines: false) else {
            return false
        }
        let forbidden: Set<Unicode.Scalar> = [" ", "\t", "~", "^", ":", "?", "*", "["]
        guard !trimmed.unicodeScalars.contains(where: { forbidden.contains($0) }) else {
            return false
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        for component in components {
            if component.isEmpty || component.hasPrefix(".") || component.hasSuffix(".lock") {
                return false
            }
        }
        return true
    }

    static func containsDisallowedCharacters(_ text: String, allowNewlines: Bool) -> Bool {
        text.unicodeScalars.contains { scalar in
            if scalar == "\0" { return true }
            if scalar.properties.generalCategory == .format || (0xE0000...0xE007F).contains(scalar.value) {
                return true
            }
            if scalar.properties.generalCategory == .control {
                if allowNewlines && (scalar == "\n" || scalar == "\t" || scalar == "\r") {
                    return false
                }
                return true
            }
            return false
        }
    }

    /// Strips invisible formatting scalars (bidi/zero-width) and trims whitespace before execution.
    static func sanitizeForExecution(_ text: String) -> String {
        String(text.unicodeScalars.filter { scalar in
            scalar.properties.generalCategory != .format && !(0xE0000...0xE007F).contains(scalar.value)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Verifies `candidateURL` resolves strictly inside `directoryURL` after symlink resolution.
    static func isContained(_ candidateURL: URL, within directoryURL: URL) -> Bool {
        let resolvedDir = directoryURL.standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedCandidate = candidateURL.standardizedFileURL.resolvingSymlinksInPath().path
        guard resolvedCandidate != resolvedDir else { return false }
        let prefix = resolvedDir == "/" ? "/" : resolvedDir + "/"
        return resolvedCandidate.hasPrefix(prefix)
    }

    // MARK: - Directory & Embedded Loading

    private struct RawBlueprint: Decodable {
        var schemaVersion: Int?
        var id: String?
        var name: String?
        var description: String?
        var icon: String?
        var mode: String?
        var layout: String?
        var provider: String?
        var command: String?
        var promptTemplate: String?
        var baseBranch: String?
        var verifyCommand: String?
    }

    private func loadDirectory(
        _ directoryURL: URL,
        containingRoot: URL?,
        source: WorkspaceBlueprintSource,
        into resolved: inout [WorkspaceBlueprint],
        seenByID: inout [String: WorkspaceBlueprintSource],
        diagnostics: inout [WorkspaceBlueprintDiagnostic]
    ) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directoryURL.path, isDirectory: &isDir), isDir.boolValue else {
            return
        }

        // If scanning inside a repo, ensure `.programa/blueprints` itself does not symlink outside `repoRoot`.
        if let containingRoot, !Self.isContained(directoryURL, within: containingRoot) {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .pathTraversal,
                source: source,
                path: directoryURL.path,
                blueprintID: nil,
                message: "Blueprints directory resolves outside repository root"
            ))
            return
        }

        guard let entries = try? fm.contentsOfDirectory(atPath: directoryURL.path) else {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .unreadableFile,
                source: source,
                path: directoryURL.path,
                blueprintID: nil,
                message: "Could not list blueprints directory"
            ))
            return
        }

        let jsonFiles = entries
            .filter { $0.hasSuffix(".json") }
            .sorted()

        var processedCount = 0
        for fileName in jsonFiles {
            if processedCount >= Self.maxBlueprintsPerSource {
                diagnostics.append(WorkspaceBlueprintDiagnostic(
                    code: .limitExceeded,
                    source: source,
                    path: directoryURL.path,
                    blueprintID: nil,
                    message: "Exceeded maximum of \(Self.maxBlueprintsPerSource) blueprints in directory"
                ))
                break
            }
            processedCount += 1

            let fileURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
            let stem = String(fileName.dropLast(".json".count))

            if fileName.contains("/") || fileName.contains("\\") || fileName.contains("..") || fileName.contains("\0") {
                diagnostics.append(WorkspaceBlueprintDiagnostic(
                    code: .pathTraversal,
                    source: source,
                    path: fileURL.path,
                    blueprintID: nil,
                    message: "Rejected unsafe blueprint filename '\(fileName)'"
                ))
                continue
            }

            guard Self.isContained(fileURL, within: directoryURL) else {
                diagnostics.append(WorkspaceBlueprintDiagnostic(
                    code: .pathTraversal,
                    source: source,
                    path: fileURL.path,
                    blueprintID: nil,
                    message: "Blueprint file resolves outside blueprints directory"
                ))
                continue
            }

            guard let data = readBoundedRegularFile(at: fileURL, source: source, diagnostics: &diagnostics) else {
                continue
            }

            guard let sanitized = preprocessAndCheckJSON(data: data, path: fileURL.path, source: source, diagnostics: &diagnostics) else {
                continue
            }

            let raw: RawBlueprint
            do {
                raw = try JSONDecoder().decode(RawBlueprint.self, from: sanitized)
            } catch {
                diagnostics.append(WorkspaceBlueprintDiagnostic(
                    code: .malformedJSON,
                    source: source,
                    path: fileURL.path,
                    blueprintID: nil,
                    message: "Malformed blueprint JSON: \(error.localizedDescription)"
                ))
                continue
            }

            let fallbackID = Self.isValidID(stem) ? stem : nil
            switch validate(raw: raw, fallbackID: fallbackID, source: source, path: fileURL.path) {
            case .success(let blueprint):
                appendIfUnique(blueprint, into: &resolved, seenByID: &seenByID, diagnostics: &diagnostics)
            case .failure(let diagnostic):
                diagnostics.append(diagnostic)
            }
        }
    }

    private func loadEmbeddedBlueprints(
        fromProgramaConfigAt configURL: URL,
        repoURL: URL,
        into resolved: inout [WorkspaceBlueprint],
        seenByID: inout [String: WorkspaceBlueprintSource],
        diagnostics: inout [WorkspaceBlueprintDiagnostic]
    ) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: configURL.path) else { return }

        guard Self.isContained(configURL, within: repoURL) else {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .pathTraversal,
                source: .repo,
                path: configURL.path,
                blueprintID: nil,
                message: "programa.json resolves outside repository root"
            ))
            return
        }

        guard let data = readBoundedRegularFile(at: configURL, source: .repo, diagnostics: &diagnostics) else {
            return
        }

        guard let sanitized = preprocessAndCheckJSON(data: data, path: configURL.path, source: .repo, diagnostics: &diagnostics) else {
            return
        }

        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: sanitized, options: [])
        } catch {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .malformedJSON,
                source: .repo,
                path: configURL.path,
                blueprintID: nil,
                message: "Malformed programa.json: \(error.localizedDescription)"
            ))
            return
        }

        guard let rootDict = jsonObject as? [String: Any],
              let rawBlueprintsValue = rootDict["blueprints"],
              !(rawBlueprintsValue is NSNull) else {
            return
        }

        guard let rawItems = rawBlueprintsValue as? [Any] else {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .invalidField,
                source: .repo,
                path: configURL.path,
                blueprintID: nil,
                message: "'blueprints' in programa.json must be an array"
            ))
            return
        }

        for (index, item) in rawItems.enumerated() {
            if index >= Self.maxBlueprintsPerSource {
                diagnostics.append(WorkspaceBlueprintDiagnostic(
                    code: .limitExceeded,
                    source: .repo,
                    path: configURL.path,
                    blueprintID: nil,
                    message: "Exceeded maximum of \(Self.maxBlueprintsPerSource) blueprints in programa.json"
                ))
                break
            }

            guard JSONSerialization.isValidJSONObject(item),
                  let itemData = try? JSONSerialization.data(withJSONObject: item, options: []),
                  let raw = try? JSONDecoder().decode(RawBlueprint.self, from: itemData) else {
                diagnostics.append(WorkspaceBlueprintDiagnostic(
                    code: .malformedJSON,
                    source: .repo,
                    path: configURL.path,
                    blueprintID: nil,
                    message: "Malformed blueprint entry at blueprints[\(index)] in programa.json"
                ))
                continue
            }

            switch validate(raw: raw, fallbackID: nil, source: .repo, path: configURL.path) {
            case .success(let blueprint):
                appendIfUnique(blueprint, into: &resolved, seenByID: &seenByID, diagnostics: &diagnostics)
            case .failure(let diagnostic):
                diagnostics.append(diagnostic)
            }
        }
    }

    private func readBoundedRegularFile(
        at fileURL: URL,
        source: WorkspaceBlueprintSource,
        diagnostics: inout [WorkspaceBlueprintDiagnostic]
    ) -> Data? {
        let resolvedPath = fileURL.standardizedFileURL.resolvingSymlinksInPath().path
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fm.attributesOfItem(atPath: resolvedPath)
        } catch {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .unreadableFile,
                source: source,
                path: fileURL.path,
                blueprintID: nil,
                message: "Could not inspect blueprint file: \(error.localizedDescription)"
            ))
            return nil
        }

        guard let fileType = attributes[.type] as? FileAttributeType, fileType == .typeRegular else {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .notRegularFile,
                source: source,
                path: fileURL.path,
                blueprintID: nil,
                message: "Blueprint entry is not a regular file"
            ))
            return nil
        }

        if let sizeNumber = attributes[.size] as? NSNumber {
            let fileSize = sizeNumber.int64Value
            if fileSize > Int64(Self.maxFileSizeBytes) {
                diagnostics.append(WorkspaceBlueprintDiagnostic(
                    code: .fileTooLarge,
                    source: source,
                    path: fileURL.path,
                    blueprintID: nil,
                    message: "Blueprint file exceeds maximum size of \(Self.maxFileSizeBytes) bytes (\(fileSize) bytes)"
                ))
                return nil
            }
            if fileSize == 0 {
                diagnostics.append(WorkspaceBlueprintDiagnostic(
                    code: .emptyFile,
                    source: source,
                    path: fileURL.path,
                    blueprintID: nil,
                    message: "Blueprint file is empty"
                ))
                return nil
            }
        }

        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: resolvedPath))
        } catch {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .unreadableFile,
                source: source,
                path: fileURL.path,
                blueprintID: nil,
                message: "Could not read blueprint file: \(error.localizedDescription)"
            ))
            return nil
        }

        guard !data.isEmpty else {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .emptyFile,
                source: source,
                path: fileURL.path,
                blueprintID: nil,
                message: "Blueprint file is empty"
            ))
            return nil
        }

        guard data.count <= Self.maxFileSizeBytes else {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .fileTooLarge,
                source: source,
                path: fileURL.path,
                blueprintID: nil,
                message: "Blueprint file exceeds maximum size of \(Self.maxFileSizeBytes) bytes (\(data.count) bytes)"
            ))
            return nil
        }

        return data
    }

    private func preprocessAndCheckJSON(
        data: Data,
        path: String,
        source: WorkspaceBlueprintSource,
        diagnostics: inout [WorkspaceBlueprintDiagnostic]
    ) -> Data? {
        let sanitized: Data
        do {
            sanitized = try JSONCParser.preprocess(data: data)
        } catch {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .malformedJSON,
                source: source,
                path: path,
                blueprintID: nil,
                message: "Invalid JSON syntax: \(error.localizedDescription)"
            ))
            return nil
        }
        guard !JSONCParser.containsDuplicateObjectKeys(sanitized) else {
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .duplicateKey,
                source: source,
                path: path,
                blueprintID: nil,
                message: "Blueprint JSON contains duplicate object keys"
            ))
            return nil
        }
        return sanitized
    }

    private func validate(
        raw: RawBlueprint,
        fallbackID: String?,
        source: WorkspaceBlueprintSource,
        path: String
    ) -> Result<WorkspaceBlueprint, WorkspaceBlueprintDiagnostic> {
        func fail(_ code: WorkspaceBlueprintDiagnostic.Code, id: String? = nil, _ message: String) -> Result<WorkspaceBlueprint, WorkspaceBlueprintDiagnostic> {
            .failure(WorkspaceBlueprintDiagnostic(code: code, source: source, path: path, blueprintID: id, message: message))
        }

        let schemaVersion = raw.schemaVersion ?? WorkspaceBlueprint.currentSchemaVersion
        guard schemaVersion == WorkspaceBlueprint.currentSchemaVersion else {
            return fail(.unsupportedSchemaVersion, id: raw.id, "Unsupported blueprint schemaVersion \(schemaVersion)")
        }

        let idCandidate = raw.id ?? fallbackID ?? ""
        guard Self.isValidID(idCandidate) else {
            return fail(.invalidID, id: raw.id, "Invalid blueprint id '\(idCandidate)'; expected [a-zA-Z0-9._-] without traversal")
        }

        let trimmedName = raw.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedName.isEmpty,
              trimmedName.utf8.count <= Self.maxNameLength,
              !Self.containsDisallowedCharacters(trimmedName, allowNewlines: false) else {
            return fail(.invalidField, id: idCandidate, "Blueprint 'name' must be non-empty and at most \(Self.maxNameLength) bytes")
        }

        guard let rawMode = raw.mode, let mode = WorkspaceBlueprintMode(rawValue: rawMode) else {
            return fail(.invalidField, id: idCandidate, "Invalid or missing blueprint 'mode'")
        }

        let description: String?
        if let rawDesc = raw.description?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDesc.isEmpty {
            guard rawDesc.utf8.count <= Self.maxDescriptionLength,
                  !Self.containsDisallowedCharacters(rawDesc, allowNewlines: false) else {
                return fail(.invalidField, id: idCandidate, "Blueprint 'description' exceeds length limit or contains disallowed characters")
            }
            description = rawDesc
        } else {
            description = nil
        }

        let icon: String?
        if let rawIcon = raw.icon?.trimmingCharacters(in: .whitespacesAndNewlines), !rawIcon.isEmpty {
            guard rawIcon.utf8.count <= Self.maxIconLength,
                  !Self.containsDisallowedCharacters(rawIcon, allowNewlines: false) else {
                return fail(.invalidField, id: idCandidate, "Blueprint 'icon' exceeds length limit or contains disallowed characters")
            }
            icon = rawIcon
        } else {
            icon = nil
        }

        let layout: String?
        if let rawLayout = raw.layout?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLayout.isEmpty {
            guard Self.isValidLayoutName(rawLayout) else {
                return fail(.invalidField, id: idCandidate, "Blueprint 'layout' is invalid: '\(rawLayout)'")
            }
            layout = rawLayout
        } else {
            layout = nil
        }

        let provider: WorkspaceBlueprintProvider?
        if let rawProvider = raw.provider?.trimmingCharacters(in: .whitespacesAndNewlines), !rawProvider.isEmpty {
            guard let parsed = WorkspaceBlueprintProvider(rawValue: rawProvider) else {
                return fail(.invalidField, id: idCandidate, "Unsupported blueprint 'provider': '\(rawProvider)'")
            }
            provider = parsed
        } else {
            provider = nil
        }

        let command: String?
        if let rawCommand = raw.command?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCommand.isEmpty {
            guard rawCommand.utf8.count <= Self.maxCommandLength,
                  !Self.containsDisallowedCharacters(rawCommand, allowNewlines: true) else {
                return fail(.invalidField, id: idCandidate, "Blueprint 'command' exceeds length limit or contains disallowed characters")
            }
            command = rawCommand
        } else {
            command = nil
        }

        let promptTemplate: String?
        if let rawPrompt = raw.promptTemplate?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPrompt.isEmpty {
            guard rawPrompt.utf8.count <= Self.maxPromptTemplateLength,
                  !Self.containsDisallowedCharacters(rawPrompt, allowNewlines: true) else {
                return fail(.invalidField, id: idCandidate, "Blueprint 'promptTemplate' exceeds length limit or contains disallowed characters")
            }
            promptTemplate = rawPrompt
        } else {
            promptTemplate = nil
        }

        let baseBranch: String?
        if let rawBase = raw.baseBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !rawBase.isEmpty {
            guard Self.isValidBranchName(rawBase) else {
                return fail(.invalidField, id: idCandidate, "Blueprint 'baseBranch' is not a valid git branch name")
            }
            baseBranch = rawBase
        } else {
            baseBranch = nil
        }

        let verifyCommand: String?
        if let rawVerify = raw.verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !rawVerify.isEmpty {
            guard rawVerify.utf8.count <= Self.maxCommandLength,
                  !Self.containsDisallowedCharacters(rawVerify, allowNewlines: true) else {
                return fail(.invalidField, id: idCandidate, "Blueprint 'verifyCommand' exceeds length limit or contains disallowed characters")
            }
            verifyCommand = rawVerify
        } else {
            verifyCommand = nil
        }

        return .success(WorkspaceBlueprint(
            schemaVersion: schemaVersion,
            id: idCandidate,
            name: trimmedName,
            description: description,
            icon: icon,
            mode: mode,
            layout: layout,
            provider: provider,
            command: command,
            promptTemplate: promptTemplate,
            baseBranch: baseBranch,
            verifyCommand: verifyCommand,
            source: source,
            sourcePath: path
        ))
    }

    private func appendIfUnique(
        _ blueprint: WorkspaceBlueprint,
        into resolved: inout [WorkspaceBlueprint],
        seenByID: inout [String: WorkspaceBlueprintSource],
        diagnostics: inout [WorkspaceBlueprintDiagnostic]
    ) {
        if let existingSource = seenByID[blueprint.id] {
            // Repo-local blueprints intentionally override user-global ones without an error diagnostic.
            if existingSource == .repo && blueprint.source == .user {
                return
            }
            diagnostics.append(WorkspaceBlueprintDiagnostic(
                code: .duplicateID,
                source: blueprint.source,
                path: blueprint.sourcePath ?? "",
                blueprintID: blueprint.id,
                message: "Duplicate blueprint id '\(blueprint.id)' in \(blueprint.source.rawValue) blueprints; keeping earlier definition"
            ))
            return
        }
        seenByID[blueprint.id] = blueprint.source
        resolved.append(blueprint)
    }
}

// MARK: - WorkspaceBlueprintLauncher

/// Applies a resolved `WorkspaceBlueprintLaunchPlan` to a `TabManager`, honoring `plan.select`
/// (default `false` for non-focus-stealing remote/agent calls).
@MainActor
enum WorkspaceBlueprintLauncher {
    struct LaunchedWorkspace {
        let workspace: Workspace
        let provisionJob: WorktreeProvisionJob?
    }

    static func layoutExists(_ name: String, store: ProgramaLayoutStore? = nil) -> Bool {
        let resolvedStore = store ?? .shared
        return resolvedStore.load(name: name) != nil || ProgramaLayoutPreset.all.contains(where: { $0.id == name })
    }

    static func openWorkspace(
        plan: WorkspaceBlueprintLaunchPlan,
        worktreeEntry: GitWorktreeManager.WorktreeEntry? = nil,
        branchExisted: Bool = false,
        tabManager: TabManager,
        layoutStore: ProgramaLayoutStore? = nil,
        promptWriter: (@MainActor (String) throws -> URL)? = nil
    ) -> Result<LaunchedWorkspace, WorkspaceBlueprintLaunchError> {
        let resolvedLayoutStore = layoutStore ?? .shared
        let resolvedPromptWriter: @MainActor (String) throws -> URL = promptWriter ?? {
            try GlobalChatController.shared.writeTaskPrompt($0)
        }
        if let layoutName = plan.layout, !layoutExists(layoutName, store: resolvedLayoutStore) {
            return .failure(.layoutNotFound(layoutName))
        }

        var promptFile: URL?
        var consumedPromptFile = false
        defer {
            if !consumedPromptFile, let promptFile {
                try? FileManager.default.removeItem(at: promptFile)
            }
        }

        let initialInput: String?
        if plan.mode.launchesAgent {
            let provider = plan.provider ?? .claude
            if let prompt = plan.agentPrompt, !prompt.isEmpty {
                do {
                    let written = try resolvedPromptWriter(prompt)
                    promptFile = written
                    guard let line = GlobalChatTaskLaunch.line(provider: provider.globalChatProvider, promptFile: written) else {
                        return .failure(.storageFailed("prompt file path could not be quoted safely"))
                    }
                    initialInput = line
                } catch {
                    return .failure(.storageFailed(error.localizedDescription))
                }
            } else {
                initialInput = "\(provider.rawValue)\n"
            }
        } else if let command = plan.initialCommand, !command.isEmpty {
            initialInput = command + "\n"
        } else {
            initialInput = nil
        }

        let workspace: Workspace
        let provisionJob: WorktreeProvisionJob?
        let targetPath: String

        if plan.usesWorktree, let worktreeEntry {
            targetPath = worktreeEntry.path
            workspace = tabManager.addWorktreeWorkspace(
                path: worktreeEntry.path,
                branch: worktreeEntry.branch,
                repoRoot: plan.repoRoot,
                layoutName: nil,
                select: plan.select,
                eagerLoadTerminal: true,
                initialTerminalInput: initialInput
            )
            tabManager.setCustomTitle(tabId: workspace.id, title: plan.workspaceTitle)
            provisionJob = workspace.beginWorktreeProvisioning(
                repoRoot: plan.repoRoot,
                worktreePath: worktreeEntry.path,
                checkout: branchExisted ? .existingBranch : .newBranch(head: worktreeEntry.headSHA),
                canPrompt: false
            )
        } else {
            targetPath = plan.workingDirectory
            workspace = tabManager.addWorkspace(
                title: plan.workspaceTitle,
                workingDirectory: targetPath,
                initialTerminalInput: initialInput,
                select: plan.select,
                eagerLoadTerminal: true
            )
            provisionJob = nil
        }

        consumedPromptFile = true

        if let layoutName = plan.layout {
            if !workspace.applyNamedLayout(name: layoutName, baseCwd: targetPath, store: resolvedLayoutStore),
               let preset = ProgramaLayoutPreset.all.first(where: { $0.id == layoutName }) {
                workspace.applyCustomLayout(preset.layout, baseCwd: targetPath)
            }
        }

        return .success(LaunchedWorkspace(workspace: workspace, provisionJob: provisionJob))
    }
}
