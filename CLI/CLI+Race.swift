import Foundation
import Darwin

/// Mirrors `Sources/RaceSessionStore.swift`'s JSON schema so sessions launched by the CLI
/// load directly in the macOS `RacePanel` without translation.
struct CLIRaceAttempt: Codable, Equatable {
    let id: String
    let index: Int
    let branch: String
    let agent: String
    var workspaceID: String?
    var surfaceID: String?
    var worktreePath: String?
}

struct CLIRaceSession: Codable, Equatable {
    let id: UUID
    let prompt: String
    let baseRef: String
    let prefix: String
    let createdAt: Date
    var attempts: [CLIRaceAttempt]
    var winnerBranch: String? = nil
}

struct CLIRaceAttemptStats {
    let attempt: CLIRaceAttempt
    let status: String
    let commitCount: Int
    let changedFiles: Int
    let insertions: Int
    let deletions: Int
}

enum CLIRaceSessionStorage {
    static let maxSessions = 50

    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("programa", isDirectory: true)
            .appendingPathComponent("race-sessions.json")
    }

    static func loadAll(from url: URL = fileURL) -> [CLIRaceSession] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = (try? decoder.decode([CLIRaceSession].self, from: data)) ?? []
        return decoded.sorted { $0.createdAt > $1.createdAt }
    }

    static func save(_ session: CLIRaceSession, to url: URL = fileURL) {
        var sessions = loadAll(from: url)
        sessions.removeAll { $0.id == session.id }
        sessions.insert(session, at: 0)
        sessions.sort { $0.createdAt > $1.createdAt }
        if sessions.count > maxSessions {
            sessions = Array(sessions.prefix(maxSessions))
        }
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(sessions)
            try data.write(to: url, options: [.atomic])
        } catch {
            // Non-fatal: failing to persist metadata must not break race execution.
        }
    }
}

extension ProgramaCLI {
    /// Every branch name already present in `repo` that looks like `<prefix>/<number>`, as the
    /// set of those trailing numbers. Used by `race` to pick a starting index that does not
    /// collide, so racing twice in a row works instead of failing on every index.
    ///
    /// Returns an empty set when git fails for any reason -- a listing failure should degrade
    /// to "start at 1 and let worktree.create report the real collision", not abort the run.
    func existingRaceIndexes(repo: String, prefix: String) -> Set<Int> {
        let result = CLIProcessRunner.runProcess(
            executablePath: "/usr/bin/env",
            arguments: [
                "git", "-C", repo, "for-each-ref", "--format=%(refname:short)", "refs/heads/\(prefix)/"
            ]
        )
        guard result.status == 0 else { return [] }

        var indexes: Set<Int> = []
        for line in result.stdout.split(separator: "\n") {
            let name = line.trimmingCharacters(in: .whitespaces)
            // Only `<prefix>/<number>` counts. `race/my-thing` or `race/1/nested` are somebody
            // else's branches and must not shift our numbering.
            guard name.hasPrefix("\(prefix)/") else { continue }
            let tail = String(name.dropFirst(prefix.count + 1))
            guard let value = Int(tail), value > 0 else { continue }
            indexes.insert(value)
        }
        return indexes
    }

    func runRaceCommand(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowId: String? = nil
    ) throws {
        if commandArgs == ["list"] {
            runRaceList(jsonOutput: jsonOutput)
            return
        }
        let launchOnlyFlags = Set(["--n", "--agent", "--base", "--prefix", "--layout"])
        if commandArgs.first == "compare" {
            let rest = Array(commandArgs.dropFirst())
            let hasLaunchFlag = rest.contains { arg in
                launchOnlyFlags.contains(where: { arg == $0 || arg.hasPrefix("\($0)=") })
            }
            if !hasLaunchFlag {
                try runRaceCompare(
                    args: rest,
                    client: client,
                    jsonOutput: jsonOutput,
                    idFormat: idFormat,
                    windowId: windowId
                )
                return
            }
        }
        if commandArgs.first == "open" {
            let rest = Array(commandArgs.dropFirst())
            let hasLaunchFlag = rest.contains { arg in
                launchOnlyFlags.contains(where: { arg == $0 || arg.hasPrefix("\($0)=") })
            }
            if !hasLaunchFlag {
                try runRaceOpen(
                    args: rest,
                    client: client,
                    jsonOutput: jsonOutput,
                    idFormat: idFormat,
                    windowId: windowId
                )
                return
            }
        }

        try runRaceLaunch(
            commandArgs: commandArgs,
            client: client,
            jsonOutput: jsonOutput,
            idFormat: idFormat
        )
    }

    // MARK: - Subcommands: list, compare & open

    private func runRaceList(jsonOutput: Bool) {
        let sessions = CLIRaceSessionStorage.loadAll()
        let formatter = ISO8601DateFormatter()

        if jsonOutput {
            let encoded: [[String: Any]] = sessions.map { session in
                var item: [String: Any] = [
                    "id": session.id.uuidString,
                    "prompt": session.prompt,
                    "base_ref": session.baseRef,
                    "prefix": session.prefix,
                    "created_at": formatter.string(from: session.createdAt),
                    "attempt_count": session.attempts.count,
                    "attempts": session.attempts.map { attemptDict($0) }
                ]
                if let winner = session.winnerBranch {
                    item["winner_branch"] = winner
                }
                return item
            }
            print(jsonString(["sessions": encoded]))
            return
        }

        if sessions.isEmpty {
            print("No race sessions recorded.")
            return
        }

        for session in sessions {
            let shortID = String(session.id.uuidString.prefix(8)).lowercased()
            let winnerPart = session.winnerBranch.map { " winner=\($0)" } ?? ""
            let preview = session.prompt.count > 64
                ? String(session.prompt.prefix(64)) + "..."
                : session.prompt
            print("\(shortID)  \(formatter.string(from: session.createdAt))  n=\(session.attempts.count)  base=\(session.baseRef)\(winnerPart)  \"\(preview)\"")
        }
    }

    private func runRaceCompare(
        args: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowId: String?
    ) throws {
        let (shouldOpen, rem0) = extractFlag(args, name: "--open")
        let (workspaceOpt, rem1) = parseOption(rem0, name: "--workspace")
        let (directionOpt, rem2) = parseOption(rem1, name: "--direction")

        if let unknown = rem2.first(where: { $0.hasPrefix("--") }) {
            throw CLIError(message: "race compare: unknown flag '\(unknown)'")
        }
        guard rem2.count <= 1 else {
            throw CLIError(
                message: "race compare: unexpected argument '\(rem2[1])'. Usage: programa race compare [session_id] [--open] [--workspace <id|ref>] [--direction right|down|left|up]"
            )
        }
        let sessionQuery = rem2.first

        let sessions = CLIRaceSessionStorage.loadAll()
        guard !sessions.isEmpty else {
            throw CLIError(message: "race compare: no race sessions recorded")
        }

        let target: CLIRaceSession
        if let query = sessionQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            let lowered = query.lowercased()
            guard let matched = sessions.first(where: {
                $0.id.uuidString.lowercased() == lowered || $0.id.uuidString.lowercased().hasPrefix(lowered)
            }) else {
                throw CLIError(message: "race compare: no session matching '\(query)'")
            }
            target = matched
        } else {
            target = sessions[0]
        }

        let stats = target.attempts.map { probeAttemptStats($0, baseRef: target.baseRef) }
        let formatter = ISO8601DateFormatter()

        let openPayload: [String: Any]?
        if shouldOpen {
            openPayload = try sendRaceOpen(
                sessionID: target.id.uuidString,
                workspaceOpt: workspaceOpt,
                directionOpt: directionOpt,
                windowId: windowId,
                client: client
            )
        } else {
            openPayload = nil
        }

        if jsonOutput {
            var payload: [String: Any] = [
                "session_id": target.id.uuidString,
                "prompt": target.prompt,
                "base_ref": target.baseRef,
                "prefix": target.prefix,
                "created_at": formatter.string(from: target.createdAt),
                "attempts": stats.map { item -> [String: Any] in
                    var dict = attemptDict(item.attempt)
                    dict["status"] = item.status
                    dict["commits"] = item.commitCount
                    dict["changed_files"] = item.changedFiles
                    dict["insertions"] = item.insertions
                    dict["deletions"] = item.deletions
                    dict["is_winner"] = (target.winnerBranch == item.attempt.branch)
                    return dict
                }
            ]
            if let winner = target.winnerBranch {
                payload["winner_branch"] = winner
            }
            if let openPayload {
                payload["opened"] = true
                payload["panel"] = formatIDs(openPayload, mode: idFormat)
                if let panelID = openPayload["panel_id"] as? String {
                    payload["panel_id"] = panelID
                }
            }
            print(jsonString(payload))
            return
        }

        let shortID = String(target.id.uuidString.prefix(8)).lowercased()
        print("Race \(shortID) (base: \(target.baseRef))")
        print("Prompt: \(target.prompt)")
        if let winner = target.winnerBranch {
            print("Winner: \(winner)")
        }
        print("")
        for item in stats {
            let winnerTag = target.winnerBranch == item.attempt.branch ? " [winner]" : ""
            print(
                "[\(item.attempt.index)] \(item.attempt.branch)  agent=\(item.attempt.agent)  " +
                "status=\(item.status)  commits=\(item.commitCount)  " +
                "files=\(item.changedFiles)  +\(item.insertions)/-\(item.deletions)\(winnerTag)"
            )
        }
        if let openPayload {
            let panelText = formatHandle(openPayload, kind: "surface", idFormat: idFormat)
                ?? (openPayload["panel_id"] as? String)
                ?? "unknown"
            let workspaceText = formatHandle(openPayload, kind: "workspace", idFormat: idFormat)
                ?? (openPayload["workspace_id"] as? String)
                ?? "unknown"
            let reusedSuffix = (openPayload["reused"] as? Bool) == true ? " (reused)" : ""
            print("")
            print("Opened Race Comparison panel=\(panelText) workspace=\(workspaceText)\(reusedSuffix)")
        }
    }

    private func runRaceOpen(
        args: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat,
        windowId: String?
    ) throws {
        let (workspaceOpt, rem0) = parseOption(args, name: "--workspace")
        let (directionOpt, rem1) = parseOption(rem0, name: "--direction")

        if let unknown = rem1.first(where: { $0.hasPrefix("--") }) {
            throw CLIError(message: "race open: unknown flag '\(unknown)'")
        }
        guard rem1.count <= 1 else {
            throw CLIError(
                message: "race open: unexpected argument '\(rem1[1])'. Usage: programa race open [session_id] [--workspace <id|ref>] [--direction right|down|left|up]"
            )
        }
        let sessionQuery = rem1.first

        let payload = try sendRaceOpen(
            sessionID: sessionQuery,
            workspaceOpt: workspaceOpt,
            directionOpt: directionOpt,
            windowId: windowId,
            client: client
        )

        if jsonOutput {
            print(jsonString(formatIDs(payload, mode: idFormat)))
            return
        }

        let panelText = formatHandle(payload, kind: "surface", idFormat: idFormat)
            ?? (payload["panel_id"] as? String)
            ?? "unknown"
        let workspaceText = formatHandle(payload, kind: "workspace", idFormat: idFormat)
            ?? (payload["workspace_id"] as? String)
            ?? "unknown"
        let sessionText = (payload["session_id"] as? String).map { String($0.prefix(8)).lowercased() } ?? "unknown"
        let reusedSuffix = (payload["reused"] as? Bool) == true ? " (reused)" : ""
        print("OK panel=\(panelText) workspace=\(workspaceText) session=\(sessionText)\(reusedSuffix)")
    }

    private func sendRaceOpen(
        sessionID: String?,
        workspaceOpt: String?,
        directionOpt: String?,
        windowId: String?,
        client: SocketClient
    ) throws -> [String: Any] {
        var params: [String: Any] = [:]
        if let trimmed = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            params["session_id"] = trimmed
        }
        if let directionOpt {
            let normalized = directionOpt.lowercased()
            guard ["right", "down", "left", "up"].contains(normalized) else {
                throw CLIError(message: "race: invalid --direction '\(directionOpt)' (right|down|left|up)")
            }
            params["direction"] = normalized
        }
        let workspaceRaw = workspaceOpt ?? (windowId == nil ? ProcessInfo.processInfo.environment["PROGRAMA_WORKSPACE_ID"] : nil)
        if let workspaceRaw,
           let workspace = try normalizeWorkspaceHandle(workspaceRaw, client: client, windowHandle: windowId) {
            params["workspace_id"] = workspace
        }
        if let windowId {
            params["window_id"] = windowId
        }
        return try client.sendV2(method: V2MethodNames.raceOpen, params: params)
    }

    // MARK: - Race launch

    private func runRaceLaunch(
        commandArgs: [String],
        client: SocketClient,
        jsonOutput: Bool,
        idFormat: CLIIDFormat
    ) throws {
        let (nOpt, rem0) = parseOption(commandArgs, name: "--n")
        let (agentOpt, rem1) = parseOption(rem0, name: "--agent")
        let (baseOpt, rem2) = parseOption(rem1, name: "--base")
        let (prefixOpt, rem3) = parseOption(rem2, name: "--prefix")
        let (layoutOpt, rem4) = parseOption(rem3, name: "--layout")

        var positional = rem4
        if positional.first == "--" {
            positional.removeFirst()
        }
        if let unknown = positional.first(where: { $0.hasPrefix("--") }) {
            throw CLIError(message: "race: unknown flag '\(unknown)'")
        }

        let prompt = positional.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw CLIError(message: "race requires a <prompt>")
        }

        let n: Int
        if let nOpt {
            guard let parsed = Int(nOpt), parsed >= 1, parsed <= 8 else {
                throw CLIError(message: "race: --n must be between 1 and 8")
            }
            n = parsed
        } else {
            n = 3
        }

        let agent = (agentOpt ?? "claude").lowercased()
        guard Self.raceSupportedAgents.contains(agent) else {
            throw CLIError(message: "race: --agent must be one of claude, opencode, codex")
        }

        let prefix = prefixOpt ?? "race"

        // Fail immediately, before creating anything, if the cwd isn't inside a git repo.
        let repo = try resolveWorktreeRepoRoot(explicit: nil)
        let resolvedBaseRef = resolveRaceBaseRef(repo: repo, explicitBase: baseOpt)

        // Start after whatever `<prefix>/<number>` branches already exist so repeated runs
        // continue the numbering instead of colliding.
        let taken = existingRaceIndexes(repo: repo, prefix: prefix)
        let firstIndex = (taken.max() ?? 0) + 1
        let indexes = Array(firstIndex..<(firstIndex + n))

        var attempts: [CLIRaceAttempt] = []
        var attemptJSONItems: [[String: Any]] = []
        var failures: [[String: Any]] = []
        var failedIndexes: [Int] = []

        for index in indexes {
            let branch = "\(prefix)/\(index)"
            do {
                var params: [String: Any] = ["repo": repo, "branch": branch]
                if let baseOpt { params["base"] = baseOpt }
                if let layoutOpt { params["layout"] = layoutOpt }
                // Deliberately no "focus" key: worktree.create defaults focus to false, and
                // `race` is not a focus-intent command per the socket focus policy in
                // AGENTS.md, so every worktree stays unfocused -- focus is never stolen.
                params["wait_for_setup"] = true

                let payload = try client.sendV2(
                    method: V2MethodNames.worktreeCreate,
                    params: params,
                    minimumReceiveTimeout: Self.worktreeSetupResponseTimeout
                )
                guard let workspaceId = payload["workspace_id"] as? String else {
                    throw CLIError(message: "worktree.create did not return a workspace_id")
                }
                let workspaceRef = formatHandle(payload, kind: "workspace", idFormat: idFormat) ?? workspaceId
                let worktreePath = (payload["worktree"] as? [String: Any])?["path"] as? String
                try Self.requireSetupNotFailed(payload)

                let launchCommand = raceAgentLaunchCommand(agent: agent, prompt: prompt)
                let sendPayload = try client.sendV2(method: V2MethodNames.surfaceSendText, params: [
                    "workspace_id": workspaceId,
                    "text": launchCommand + "\n"
                ])
                let surfaceId = sendPayload["surface_id"] as? String

                let attempt = CLIRaceAttempt(
                    id: "\(index):\(branch)",
                    index: index,
                    branch: branch,
                    agent: agent,
                    workspaceID: workspaceId,
                    surfaceID: surfaceId,
                    worktreePath: worktreePath
                )
                attempts.append(attempt)

                var item = attemptDict(attempt)
                item["workspace_ref"] = workspaceRef
                attemptJSONItems.append(item)

                if !jsonOutput {
                    print("[\(index)] branch=\(branch) workspace=\(workspaceRef)")
                }
            } catch {
                failedIndexes.append(index)
                let message = (error as? CLIError)?.message ?? "\(error)"
                failures.append(["index": index, "branch": branch, "error": message])
                if !jsonOutput {
                    print("[\(index)] branch=\(branch) FAILED: \(message)")
                }
            }
        }

        let session: CLIRaceSession?
        if !attempts.isEmpty {
            let recorded = CLIRaceSession(
                id: UUID(),
                prompt: prompt,
                baseRef: resolvedBaseRef,
                prefix: prefix,
                createdAt: Date(),
                attempts: attempts,
                winnerBranch: nil
            )
            CLIRaceSessionStorage.save(recorded)
            session = recorded
        } else {
            session = nil
        }

        if jsonOutput {
            let formatter = ISO8601DateFormatter()
            var output: [String: Any] = [
                "prompt": prompt,
                "base_ref": resolvedBaseRef,
                "prefix": prefix,
                "agent": agent,
                "requested": n,
                "succeeded": attempts.count,
                "failed_indexes": failedIndexes,
                "attempts": attemptJSONItems,
                "failures": failures
            ]
            if let session {
                output["session_id"] = session.id.uuidString
                output["created_at"] = formatter.string(from: session.createdAt)
            }
            print(jsonString(output))
            if !failedIndexes.isEmpty {
                FileHandle.standardError.write(
                    Data("Error: race: \(failedIndexes.count) of \(n) agent(s) failed to start\n".utf8)
                )
                exit(1)
            }
            return
        }

        print("")
        let sessionHint = session.map { " Compare with: programa race compare \(String($0.id.uuidString.prefix(8)).lowercased())" } ?? ""
        if failedIndexes.isEmpty {
            let range = n == 1
                ? "\(prefix)/\(firstIndex)"
                : "\(prefix)/\(firstIndex)..\(prefix)/\(firstIndex + n - 1)"
            print("race: started \(attempts.count)/\(n) agents on branches \(range).\(sessionHint)")
        } else {
            let failedList = failedIndexes.map(String.init).joined(separator: ", ")
            print("race: started \(attempts.count)/\(n) agents; failed indexes: \(failedList).\(sessionHint)")
            throw CLIError(message: "race: \(failedIndexes.count) of \(n) agent(s) failed to start")
        }
    }

    // MARK: - Git & JSON helpers

    private func resolveRaceBaseRef(repo: String, explicitBase: String?) -> String {
        if let explicitBase = explicitBase?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitBase.isEmpty {
            return explicitBase
        }
        let branchResult = CLIProcessRunner.runProcess(
            executablePath: "/usr/bin/env",
            arguments: ["git", "-C", repo, "rev-parse", "--abbrev-ref", "HEAD"]
        )
        if branchResult.status == 0 {
            let name = branchResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, name != "HEAD" {
                return name
            }
        }
        let shaResult = CLIProcessRunner.runProcess(
            executablePath: "/usr/bin/env",
            arguments: ["git", "-C", repo, "rev-parse", "HEAD"]
        )
        if shaResult.status == 0 {
            let sha = shaResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sha.isEmpty {
                return sha
            }
        }
        return "HEAD"
    }

    private func probeAttemptStats(_ attempt: CLIRaceAttempt, baseRef: String) -> CLIRaceAttemptStats {
        guard let path = attempt.worktreePath,
              !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else {
            return CLIRaceAttemptStats(
                attempt: attempt,
                status: "missing",
                commitCount: 0,
                changedFiles: 0,
                insertions: 0,
                deletions: 0
            )
        }

        let resolvedBase = baseRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "HEAD" : baseRef

        let commitResult = CLIProcessRunner.runProcess(
            executablePath: "/usr/bin/env",
            arguments: ["git", "-C", path, "rev-list", "--count", "\(resolvedBase)..HEAD"]
        )
        let commitCount = commitResult.status == 0
            ? (Int(commitResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
            : 0

        let diffResult = CLIProcessRunner.runProcess(
            executablePath: "/usr/bin/env",
            arguments: ["git", "-C", path, "diff", "--numstat", "--no-ext-diff", "\(resolvedBase)...HEAD"]
        )
        var stats = diffResult.status == 0 ? parseRaceNumstat(diffResult.stdout) : (files: 0, insertions: 0, deletions: 0)

        let status: String
        if commitCount > 0 {
            status = "committed"
        } else if stats.files > 0 {
            status = "in_progress"
        } else {
            let workingResult = CLIProcessRunner.runProcess(
                executablePath: "/usr/bin/env",
                arguments: ["git", "-C", path, "diff", "--numstat", "--no-ext-diff", "HEAD"]
            )
            let workingStats = workingResult.status == 0 ? parseRaceNumstat(workingResult.stdout) : (files: 0, insertions: 0, deletions: 0)
            if workingStats.files > 0 {
                stats = workingStats
                status = "in_progress"
            } else {
                status = "clean"
            }
        }

        return CLIRaceAttemptStats(
            attempt: attempt,
            status: status,
            commitCount: commitCount,
            changedFiles: stats.files,
            insertions: stats.insertions,
            deletions: stats.deletions
        )
    }

    private func parseRaceNumstat(_ raw: String) -> (files: Int, insertions: Int, deletions: Int) {
        var files = 0
        var insertions = 0
        var deletions = 0
        for line in raw.split(whereSeparator: \.isNewline) where !line.isEmpty {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, !parts[2].isEmpty else { continue }
            files += 1
            if let ins = Int(parts[0]) { insertions += ins }
            if let del = Int(parts[1]) { deletions += del }
        }
        return (files: files, insertions: insertions, deletions: deletions)
    }

    private func attemptDict(_ attempt: CLIRaceAttempt) -> [String: Any] {
        var dict: [String: Any] = [
            "id": attempt.id,
            "index": attempt.index,
            "branch": attempt.branch,
            "agent": attempt.agent
        ]
        if let workspaceID = attempt.workspaceID { dict["workspace_id"] = workspaceID }
        if let surfaceID = attempt.surfaceID { dict["surface_id"] = surfaceID }
        if let worktreePath = attempt.worktreePath { dict["worktree_path"] = worktreePath }
        return dict
    }
}
