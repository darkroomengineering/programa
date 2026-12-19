import Foundation

// MARK: - GitWorktreeManager
//
// Stateless git worktree lifecycle helper: given a repo root, shells out to `git worktree
// add/list/remove` and parses the results. Mirrors `Sources/GitMetadataProber.swift`'s
// Process+Pipe+semaphore-timeout `runCommandResult` pattern so this stays independently
// testable and has no dependency on TabManager/TerminalController state. All git I/O here
// is synchronous/blocking by construction -- callers (TerminalController+Worktree.swift)
// are responsible for keeping it off the main thread.
struct GitWorktreeManager {
    struct WorktreeEntry: Equatable {
        let path: String
        let headSHA: String?
        let branch: String?
        let isBare: Bool
        let isDetached: Bool
    }

    enum AddOutcome {
        case success(WorktreeEntry)
        case worktreePathExists
        case gitCommandFailed(message: String)
    }

    enum RemoveOutcome {
        case success
        case worktreeNotFound
        case worktreeDirty(message: String)
        case gitCommandFailed(message: String)
    }

    private static let defaultTimeout: TimeInterval = 15.0
    private static let commandStdoutLimit = 4 * 1024 * 1024
    private static let commandStderrLimit = 1024 * 1024

    // MARK: - Repo resolution

    /// Resolves the top-level directory of the git repository containing `directory`, via
    /// `git rev-parse --show-toplevel`. Returns nil if `directory` is not inside a git repo
    /// (or `git` itself could not be run).
    nonisolated static func resolveRepoRoot(from directory: String) -> String? {
        let result = runGitCommand(directory: directory, arguments: ["rev-parse", "--show-toplevel"])
        guard let result, result.exitStatus == 0, !result.timedOut,
              let stdout = result.stdout?.trimmingCharacters(in: .whitespacesAndNewlines),
              !stdout.isEmpty else {
            return nil
        }
        return stdout
    }

    nonisolated static func repoName(forRepoRoot repoRoot: String) -> String {
        (repoRoot as NSString).lastPathComponent
    }

    /// Filesystem-safe slug for a branch name, used to derive the default worktree directory
    /// name (`feature/foo` -> `feature-foo`).
    nonisolated static func branchSlug(_ branch: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let mapped = branch.unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(scalar) : "-"
        }
        let slug = String(mapped)
        return slug.isEmpty ? "worktree" : slug
    }

    // MARK: - Listing

    /// Parses `git worktree list --porcelain` for `repoRoot`.
    nonisolated static func listWorktrees(repoRoot: String) -> [WorktreeEntry]? {
        let result = runGitCommand(directory: repoRoot, arguments: ["worktree", "list", "--porcelain"])
        guard let result, result.exitStatus == 0, !result.timedOut, let stdout = result.stdout else {
            return nil
        }
        return parsePorcelainWorktreeList(stdout)
    }

    nonisolated static func parsePorcelainWorktreeList(_ output: String) -> [WorktreeEntry] {
        var entries: [WorktreeEntry] = []
        var path: String?
        var headSHA: String?
        var branch: String?
        var isBare = false
        var isDetached = false

        func flush() {
            guard let path else { return }
            entries.append(WorktreeEntry(path: path, headSHA: headSHA, branch: branch, isBare: isBare, isDetached: isDetached))
        }

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.isEmpty {
                flush()
                path = nil
                headSHA = nil
                branch = nil
                isBare = false
                isDetached = false
                continue
            }
            if line.hasPrefix("worktree ") {
                path = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("HEAD ") {
                headSHA = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                let ref = String(line.dropFirst("branch ".count))
                branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            } else if line == "bare" {
                isBare = true
            } else if line == "detached" {
                isDetached = true
            }
        }
        flush()
        return entries
    }

    /// Finds the worktree entry (if any) whose branch matches `branch` exactly, excluding
    /// bare repo entries. Used for the pre-`git worktree add` "branch already checked out"
    /// check -- must run before calling `add`, not inferred from git's own error text.
    nonisolated static func worktreeCheckedOut(branch: String, repoRoot: String) -> WorktreeEntry? {
        listWorktrees(repoRoot: repoRoot)?.first { $0.branch == branch && !$0.isBare }
    }

    nonisolated static func worktreeEntry(atPath path: String, repoRoot: String) -> WorktreeEntry? {
        let standardizedTarget = (path as NSString).standardizingPath
        return listWorktrees(repoRoot: repoRoot)?.first {
            ($0.path as NSString).standardizingPath == standardizedTarget
        }
    }

    nonisolated static func worktreeEntry(forBranch branch: String, repoRoot: String) -> WorktreeEntry? {
        listWorktrees(repoRoot: repoRoot)?.first { $0.branch == branch }
    }

    /// nil when git could not answer (refused, timed out, or failed for another reason than the
    /// ref being absent). Callers must treat nil as "unknown", never as "absent": acting on a
    /// false "absent" can delete a branch the user created.
    nonisolated static func branchExistsLocally(_ branch: String, repoRoot: String) -> Bool? {
        guard let result = runGitCommand(
            directory: repoRoot,
            arguments: ["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"]
        ), !result.timedOut else { return nil }
        switch result.exitStatus {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }

    // MARK: - Add

    /// Adds a worktree at `path` for `branch`. If `branch` already exists locally, checks it
    /// out (`git worktree add <path> <branch>`); otherwise creates it from `base` (default
    /// `HEAD`) via `git worktree add -b <branch> <path> <base>`. Callers must have already
    /// checked `worktreeCheckedOut` themselves if they want a `branch_checked_out` error --
    /// this method does not re-derive that check so it can be unit-tested against a plain
    /// "does this succeed" contract.
    nonisolated static func add(
        repoRoot: String,
        branch: String,
        base: String?,
        path: String,
        runCheckoutHooks: Bool = true
    ) -> AddOutcome {
        if FileManager.default.fileExists(atPath: path) {
            return .worktreePathExists
        }

        // `--` ends option parsing, so a caller-supplied path or base such as `--detach` is
        // read as a path or ref name, never as an option. `-b <branch>` is an option value and
        // is safe before it.
        let gitConfiguration = runCheckoutHooks ? [] : ["-c", "core.hooksPath=/dev/null"]
        var arguments = gitConfiguration + ["worktree", "add"]
        guard let branchExisted = branchExistsLocally(branch, repoRoot: repoRoot) else {
            return .gitCommandFailed(message: "Could not determine whether branch '\(branch)' already exists")
        }
        if branchExisted {
            arguments.append(contentsOf: ["--", path, branch])
        } else {
            arguments.append(contentsOf: ["-b", branch, "--", path, base ?? "HEAD"])
        }

        let result = runGitCommand(directory: repoRoot, arguments: arguments)
        guard let result else {
            return .gitCommandFailed(message: "Failed to run git")
        }
        guard !result.timedOut, result.exitStatus == 0 else {
            if !branchExisted {
                _ = deleteBranchIfUnused(branch, repoRoot: repoRoot, gitConfiguration: gitConfiguration)
            }
            if result.timedOut {
                return .gitCommandFailed(message: "git worktree add timed out")
            }
            let message = (result.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .gitCommandFailed(message: message.isEmpty ? "git worktree add failed" : message)
        }

        guard let entry = worktreeEntry(atPath: path, repoRoot: repoRoot) else {
            return .gitCommandFailed(message: "git worktree add succeeded but the new worktree could not be found")
        }
        return .success(entry)
    }

    /// Deletes local branch `branch` when no worktree has it checked out. Used to undo a
    /// branch that this process created with `worktree add -b` when the add (or the caller's
    /// follow-up) failed. Callers must only pass a branch they created: this does not check
    /// whether the branch holds commits. Returns whether the branch is gone afterwards; false
    /// without touching anything when git cannot say whether the branch exists.
    @discardableResult
    nonisolated static func deleteBranchIfUnused(_ branch: String, repoRoot: String) -> Bool {
        deleteBranchIfUnused(branch, repoRoot: repoRoot, gitConfiguration: [])
    }

    private nonisolated static func deleteBranchIfUnused(_ branch: String, repoRoot: String, gitConfiguration: [String]) -> Bool {
        guard let exists = branchExistsLocally(branch, repoRoot: repoRoot) else { return false }
        guard exists else { return true }
        guard worktreeEntry(forBranch: branch, repoRoot: repoRoot) == nil else { return false }
        let result = runGitCommand(
            directory: repoRoot,
            arguments: gitConfiguration + ["update-ref", "-d", "refs/heads/\(branch)"]
        )
        return result?.exitStatus == 0 && result?.timedOut == false
    }

    struct IgnoreCheck {
        let ignored: Set<String>
        let insideSubmodule: Set<String>
    }

    /// Git can emit partial results before a path beneath a gitlink aborts the batch.
    /// Only trust the output of a complete check against the destination index.
    nonisolated static func ignoredPaths(_ relativePaths: [String], worktreePath: String) -> IgnoreCheck? {
        guard !relativePaths.isEmpty else { return IgnoreCheck(ignored: [], insideSubmodule: []) }
        guard var result = checkIgnore(relativePaths, worktreePath: worktreePath) else { return nil }
        var skipped = Set<String>()
        if result.exitStatus == 128 {
            guard let roots = submoduleRoots(worktreePath: worktreePath) else { return nil }
            skipped = Set(relativePaths.filter { path in
                path.indices.contains { path[$0] == "/" && roots.contains(String(path[..<$0])) }
            })
            guard !skipped.isEmpty else { return nil }
            let remaining = relativePaths.filter { !skipped.contains($0) }
            guard let retry = checkIgnore(remaining, worktreePath: worktreePath) else { return nil }
            result = retry
        }
        switch result.exitStatus {
        case 0:
            guard let output = result.stdout, output.hasSuffix("\0") else { return nil }
            return IgnoreCheck(ignored: Set(output.split(separator: "\0").map(String.init)), insideSubmodule: skipped)
        case 1: return IgnoreCheck(ignored: [], insideSubmodule: skipped)
        default: return nil
        }
    }

    private nonisolated static func submoduleRoots(worktreePath: String) -> Set<String>? {
        guard let index = runGitCommand(directory: worktreePath, arguments: ["ls-files", "--stage", "-z"]),
              index.outcome == .exited, index.exitStatus == 0,
              let output = index.stdout, output.hasSuffix("\0") else { return nil }
        var roots = Set<String>()
        for entry in output.dropLast().split(separator: "\0", omittingEmptySubsequences: false) {
            guard let tab = entry.firstIndex(of: "\t"), entry.index(after: tab) != entry.endIndex else { return nil }
            let fields = entry[..<tab].split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count == 3, ["100644", "100755", "120000", "160000"].contains(fields[0]),
                  [40, 64].contains(fields[1].utf8.count), fields[1].allSatisfy(\.isHexDigit),
                  fields[2] == "0" else { return nil }
            if fields[0] == "160000" {
                roots.insert(String(entry[entry.index(after: tab)...]))
            }
        }
        return roots
    }

    private nonisolated static func checkIgnore(_ relativePaths: [String], worktreePath: String) -> CanonicalSubprocessResult? {
        let input = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-check-ignore-\(UUID().uuidString)")
        let joined = relativePaths.map { $0 + "\0" }.joined()
        guard FileManager.default.createFile(atPath: input.path, contents: Data(joined.utf8), attributes: [.posixPermissions: 0o600]) else {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: input) }
        guard let result = runGitCommand(
            directory: worktreePath,
            arguments: ["check-ignore", "--stdin", "-z"],
            stdinPath: input.path
        ), result.outcome == .exited else { return nil }
        return result
    }

    /// Absolute path of the repository's shared git directory (`--git-common-dir`), which holds
    /// `info/exclude` for every worktree.
    nonisolated static func commonGitDirectory(worktreePath: String) -> String? {
        guard let result = runGitCommand(
            directory: worktreePath,
            arguments: ["rev-parse", "--path-format=absolute", "--git-common-dir"]
        ), result.exitStatus == 0, !result.timedOut,
              let path = result.stdout?.trimmingCharacters(in: .whitespacesAndNewlines),
              path.hasPrefix("/") else { return nil }
        return path
    }

    // MARK: - Create

    enum CreateOutcome {
        case success(WorktreeEntry, branchExisted: Bool)
        case branchCheckedOut(path: String)
        case worktreePathExists
        case gitCommandFailed(message: String)
    }

    /// The one creation path for user-facing worktrees: refuses a branch that is already checked
    /// out, then adds the worktree. Callers start provisioning (`Workspace.beginWorktreeProvisioning`)
    /// once the workspace exists.
    nonisolated static func create(repoRoot: String, branch: String, base: String?, path: String) -> CreateOutcome {
        if let existing = worktreeCheckedOut(branch: branch, repoRoot: repoRoot) {
            return .branchCheckedOut(path: existing.path)
        }
        guard let branchExisted = branchExistsLocally(branch, repoRoot: repoRoot) else {
            return .gitCommandFailed(message: "Could not determine whether branch '\(branch)' already exists")
        }
        switch add(repoRoot: repoRoot, branch: branch, base: base, path: path) {
        case .success(let entry): return .success(entry, branchExisted: branchExisted)
        case .worktreePathExists: return .worktreePathExists
        case .gitCommandFailed(let message): return .gitCommandFailed(message: message)
        }
    }

    // MARK: - Remove

    /// Removes the worktree at `path`. With `force: false`, git refuses a worktree with
    /// modified or untracked files and that refusal surfaces as `.worktreeDirty`, so the caller
    /// can ask for an explicit second confirmation instead of discarding uncommitted work.
    /// With `force: true`, `--force` is passed to git and a dirty worktree is removed. This
    /// function never deletes the underlying branch.
    nonisolated static func remove(repoRoot: String, path: String, force: Bool) -> RemoveOutcome {
        guard worktreeEntry(atPath: path, repoRoot: repoRoot) != nil else {
            return .worktreeNotFound
        }

        var arguments = ["worktree", "remove"]
        if force {
            arguments.append("--force")
        }
        arguments.append(contentsOf: ["--", path])

        let result = runGitCommand(directory: repoRoot, arguments: arguments)
        guard let result else {
            return .gitCommandFailed(message: "Failed to run git")
        }
        if result.timedOut {
            return .gitCommandFailed(message: "git worktree remove timed out")
        }
        guard result.exitStatus == 0 else {
            let message = (result.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !force, isDirtyWorktreeRefusal(message) {
                return .worktreeDirty(message: message)
            }
            return .gitCommandFailed(message: message.isEmpty ? "git worktree remove failed" : message)
        }
        return .success
    }

    nonisolated static func isDirtyWorktreeRefusal(_ stderr: String) -> Bool {
        let lowered = stderr.lowercased()
        return lowered.contains("contains modified or untracked files")
            || lowered.contains("is dirty")
            || lowered.contains("use --force")
    }

    // MARK: - Storage queries (WorktreeStorage)
    //
    // Local-only: none of these fetch. A nil return means git could not answer, which callers
    // must treat as "unknown" and keep the worktree.

    /// The remote default branch ref: `refs/remotes/origin/HEAD`'s target, else `origin/main`,
    /// else `origin/master`. nil when the repo has none of them.
    nonisolated static func defaultRemoteBranch(repoRoot: String) -> String? {
        if let result = runGitCommand(
            directory: repoRoot,
            arguments: ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"]
        ), result.exitStatus == 0, !result.timedOut,
           let ref = result.stdout?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty {
            return ref
        }
        for candidate in ["refs/remotes/origin/main", "refs/remotes/origin/master"] {
            let result = runGitCommand(directory: repoRoot, arguments: ["show-ref", "--verify", "--quiet", candidate])
            if result?.exitStatus == 0, result?.timedOut == false {
                return candidate
            }
        }
        return nil
    }

    /// Whether `commit` is reachable from `ref` (`git merge-base --is-ancestor`). nil when git
    /// fails for any reason other than a plain "no".
    nonisolated static func isAncestor(_ commit: String, of ref: String, repoRoot: String) -> Bool? {
        guard let result = runGitCommand(
            directory: repoRoot,
            arguments: ["merge-base", "--is-ancestor", commit, ref]
        ), !result.timedOut else { return nil }
        switch result.exitStatus {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }

    /// Whether local `branch` has an upstream configured that no longer exists (`[gone]`),
    /// which is what a squash-merged and deleted remote branch looks like after a prune.
    nonisolated static func upstreamIsGone(branch: String, repoRoot: String) -> Bool? {
        guard let result = runGitCommand(
            directory: repoRoot,
            arguments: ["for-each-ref", "--format=%(upstream:track)", "refs/heads/\(branch)"]
        ), result.exitStatus == 0, !result.timedOut, let stdout = result.stdout else { return nil }
        return stdout.contains("[gone]")
    }

    /// Whether `commit` has commits that no remote-tracking ref contains. nil when git fails.
    nonisolated static func hasCommitsMissingFromRemotes(_ commit: String, repoRoot: String) -> Bool? {
        guard let result = runGitCommand(
            directory: repoRoot,
            arguments: ["rev-list", "--count", commit, "--not", "--remotes"]
        ), result.exitStatus == 0, !result.timedOut,
              let count = Int(result.stdout?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") else {
            return nil
        }
        return count > 0
    }

    /// Whether the worktree at `path` has modified or untracked (not ignored) files. nil when
    /// git could not answer; output over the stdout limit counts as dirty.
    nonisolated static func workingTreeIsDirty(path: String) -> Bool? {
        guard let result = runGitCommand(
            directory: path,
            arguments: ["status", "--porcelain", "--untracked-files=normal"]
        ) else { return nil }
        if result.outcome == .stdoutLimitExceeded { return true }
        guard result.outcome == .exited, result.exitStatus == 0, let stdout = result.stdout else { return nil }
        return !stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the worktree at `path` holds ignored `.env*` files outside `node_modules/`.
    /// `git worktree remove` deletes ignored files, and these are often the only copy of local
    /// secrets. Lists files one by one, so a `.env` inside a fully ignored folder (`build/.env`)
    /// counts. nil when git could not answer.
    nonisolated static func ignoredEnvFiles(path: String) -> Bool? {
        guard let result = runGitCommand(
            directory: path,
            arguments: [
                "ls-files", "--others", "--ignored", "--exclude-standard", "-z", "--",
                ":(glob)**/.env*", ":(exclude,glob)**/node_modules/**",
            ]
        ), result.outcome == .exited, result.exitStatus == 0, let stdout = result.stdout else { return nil }
        // git lists every nested repository as `dir/` whatever the pathspec says, so only
        // entries that are themselves `.env*` files count.
        return stdout.split(separator: "\0").contains { entry in
            guard !entry.hasSuffix("/") else { return false }
            let components = entry.split(separator: "/")
            return components.last?.hasPrefix(".env") == true && !components.dropLast().contains("node_modules")
        }
    }

    /// Ignored directories whose contents a build or package install recreates. Matched against
    /// every directory component of an ignored path.
    nonisolated static let rebuildableIgnoredDirectoryNames: Set<String> = [
        "node_modules", ".build", "build", "dist", ".next", ".nuxt", ".turbo", ".cache", "target",
        "Pods", "DerivedData", ".gradle", "coverage", "__pycache__", ".venv", "venv",
    ]

    /// Whether the worktree at `path` holds ignored files outside the
    /// `rebuildableIgnoredDirectoryNames` directories (`.dev.vars`, keys, local databases, a
    /// nested clone), which `git worktree remove` would delete. Output over the stdout limit
    /// counts as true; nil when git could not answer.
    nonisolated static func ignoredFilesOutsideRebuildableDirectories(path: String) -> Bool? {
        // The pathspecs only keep the output small. git still lists a nested repository inside an
        // excluded directory (as `dir/`), so the component check below decides.
        let exclusions = rebuildableIgnoredDirectoryNames.sorted().map { ":(exclude,glob)**/\($0)/**" }
        guard let result = runGitCommand(
            directory: path,
            arguments: ["ls-files", "--others", "--ignored", "--exclude-standard", "-z", "--"] + exclusions
        ) else { return nil }
        if result.outcome == .stdoutLimitExceeded { return true }
        guard result.outcome == .exited, result.exitStatus == 0, let stdout = result.stdout else { return nil }
        return stdout.split(separator: "\0").contains { entry in
            !entry.split(separator: "/").dropLast().contains { rebuildableIgnoredDirectoryNames.contains(String($0)) }
        }
    }

    // MARK: - Process plumbing

    private nonisolated static func runGitCommand(
        directory: String,
        arguments: [String],
        timeout: TimeInterval = defaultTimeout,
        stdinPath: String? = nil
    ) -> CanonicalSubprocessResult? {
        CanonicalSubprocessRunner.runAutomaticGit(
            arguments: arguments,
            currentDirectory: directory,
            timeout: timeout,
            stdoutLimit: commandStdoutLimit,
            stderrLimit: commandStderrLimit,
            executableURL: resolvedGitExecutablePath().map { URL(fileURLWithPath: $0) },
            stdinPath: stdinPath
        )
    }

    private nonisolated static func resolvedGitExecutablePath() -> String? {
        let candidates = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

// MARK: - StorageSettings

struct StorageSettings: Sendable {
    let directory: String
    let autoRemoveMerged: Bool
    let autoRemoveAfterHours: Double
    let autoCleanCaches: Bool
    let lowDiskWarningGB: Double

    /// UserDefaults keys written by the Settings window. A key set in settings.json wins: the
    /// file is read first, and the settings file store mirrors its values into these keys.
    static let directoryKey = "worktreesDirectory"
    static let autoRemoveMergedKey = "worktreesAutoRemoveMerged"
    static let autoRemoveAfterHoursKey = "worktreesAutoRemoveAfterHours"
    static let autoCleanCachesKey = "storageAutoCleanCaches"
    static let lowDiskWarningGBKey = "storageLowDiskWarningGB"

    static let defaultAutoRemoveMerged = true
    static let defaultAutoRemoveAfterHours: Double = 24
    static let defaultAutoCleanCaches = true
    static let defaultLowDiskWarningGB: Double = 20

    static let defaultDirectory: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return (home as NSString).appendingPathComponent(".programa/worktrees")
    }()

    private static let settingsFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/programa/settings.json")

    static func read(settingsURL: URL = settingsFileURL, defaults: UserDefaults = .standard) -> Self {
        guard let data = FileManager.default.contents(atPath: settingsURL.path), !data.isEmpty,
              let sanitized = try? JSONCParser.preprocess(data: data),
              let root = try? JSONSerialization.jsonObject(with: sanitized, options: []) as? [String: Any] else {
            return Self(root: [:], defaults: defaults)
        }
        return Self(root: root, defaults: defaults)
    }

    private init(root: [String: Any], defaults: UserDefaults) {
        let worktrees = root["worktrees"] as? [String: Any]
        let storage = root["storage"] as? [String: Any]
        directory = Self.validDirectory(worktrees?["directory"])
            ?? Self.validDirectory(defaults.object(forKey: Self.directoryKey))
            ?? Self.defaultDirectory
        autoRemoveMerged = Self.validBool(worktrees?["autoRemoveMerged"])
            ?? Self.validBool(defaults.object(forKey: Self.autoRemoveMergedKey))
            ?? Self.defaultAutoRemoveMerged
        autoCleanCaches = Self.validBool(storage?["autoCleanCaches"])
            ?? Self.validBool(defaults.object(forKey: Self.autoCleanCachesKey))
            ?? Self.defaultAutoCleanCaches
        autoRemoveAfterHours = Self.validAutoRemoveAfterHours(worktrees?["autoRemoveAfterHours"])
            ?? Self.validAutoRemoveAfterHours(defaults.object(forKey: Self.autoRemoveAfterHoursKey))
            ?? Self.defaultAutoRemoveAfterHours
        lowDiskWarningGB = Self.validLowDiskWarningGB(storage?["lowDiskWarningGB"])
            ?? Self.validLowDiskWarningGB(defaults.object(forKey: Self.lowDiskWarningGBKey))
            ?? Self.defaultLowDiskWarningGB
    }

    /// The value settings.json `worktrees.directory` resolves to, or nil when it is not a
    /// non-empty string and the next source applies.
    static func validDirectory(_ raw: Any?) -> String? {
        guard let string = raw as? String,
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return resolvedDirectory(string)
    }

    /// Also accepts `0` and `1`: a file that turned cleanup off with `0` must keep it off.
    static func validBool(_ raw: Any?) -> Bool? {
        raw as? Bool
    }

    /// Values below 1 hour are treated as 1.
    static func validAutoRemoveAfterHours(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return max(1, number.doubleValue)
    }

    /// `0` turns the warning off; negative values are invalid.
    static func validLowDiskWarningGB(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
        return number.doubleValue
    }

    private static func resolvedDirectory(_ raw: String?) -> String {
        guard let raw else { return defaultDirectory }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultDirectory }
        if trimmed.hasPrefix("~/") || trimmed == "~" {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            return trimmed == "~" ? home : (home as NSString).appendingPathComponent(String(trimmed.dropFirst(2)))
        }
        return trimmed
    }
}
