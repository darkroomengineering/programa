import Darwin
import Foundation

/// Which base the review panel diffs the worktree against.
enum ReviewDiffMode: String, Codable, Equatable, Sendable {
    /// Worktree vs `HEAD`, including uncommitted + untracked changes.
    case uncommitted
    /// `HEAD` vs the merge-base with a base branch (default `origin/main`, falling back to
    /// local `main`/`master` -- see docs/plans/diff-review-panel.md §5 risk 6).
    case branch
}

enum ReviewDiffError: Error, Equatable, Sendable {
    case notGitRepository
    case unknownBaseBranch(String)
    /// A git subprocess needed to build the diff (or its binary/numstat override pass) exited
    /// non-zero, timed out, or otherwise didn't run to completion. Surfaced explicitly instead
    /// of being folded into an empty diff, so a failed probe never reads as "no changes" -- see
    /// M12 in docs/audits/codebase-audit-2026-09-11.md.
    case commandFailed(String)
}

struct ReviewDiffSnapshot: Equatable, Sendable {
    var files: [ReviewFileDiff] = []
    var generatedAt: Date = Date()
    var repositoryRoot: String?
    var resolvedBaseBranch: String?
    var error: ReviewDiffError?
    /// What the Pierre diff viewer renders: one `diff --git` entry per element of `files`, in the
    /// same order, so the viewer can address a file by index. A file with a `notDiffableReason`
    /// keeps only its header, and the viewer labels it with that reason.
    var viewerPatch: String = ""

    var diffableFileCount: Int {
        files.filter { $0.notDiffableReason == nil }.count
    }
}

/// Uncommitted changes at one moment: which paths differ and, under the hashing cap, what each
/// holds. The review nudge compares a turn's start and end fingerprints.
struct ReviewChangeFingerprint: Equatable, Sendable {
    let paths: Set<String>
    /// `nil` past `ReviewDiffProber.fingerprintHashPathLimit` or when hashing failed.
    let contentHashes: [String: String]?

    /// Paths always compare; contents only when both sides were hashed.
    func differs(from baseline: ReviewChangeFingerprint) -> Bool {
        if paths != baseline.paths { return true }
        guard let contentHashes, let baselineHashes = baseline.contentHashes else { return false }
        return contentHashes != baselineHashes
    }
}

/// Result of probing a directory's current git identity and uncommitted change fingerprint.
nonisolated struct ReviewPendingProbeResult: Equatable, Sendable {
    let repositoryRoot: String
    let gitCommonDir: String?
    let headRevision: PendingReviewHeadRevision
    let fingerprint: ReviewChangeFingerprint
}

/// Stateless git-subprocess probing for the diff review panel.
struct ReviewDiffProber {
    /// Files whose diff hunk text exceeds this many bytes are treated as "not diffable -- too
    /// large" rather than rendered in full, to keep the SwiftUI diff view responsive.
    static let maxDiffBytesPerFile: Int64 = 400_000

    private static let defaultTimeout: TimeInterval = 5.0
    private static let commandStdoutLimit = 32 * 1024 * 1024
    private static let commandStderrLimit = 1024 * 1024

    // MARK: - Public entry point

    nonisolated static func diffSnapshot(
        directory: String,
        mode: ReviewDiffMode,
        baseBranch: String,
        inspectUntracked: Bool = true
    ) -> ReviewDiffSnapshot {
        guard let repoRoot = repositoryRoot(directory: directory) else {
            return ReviewDiffSnapshot(repositoryRoot: nil, resolvedBaseBranch: nil, error: .notGitRepository)
        }

        switch mode {
        case .uncommitted:
            return uncommittedSnapshot(repoRoot: repoRoot, inspectUntracked: inspectUntracked)
        case .branch:
            return branchSnapshot(repoRoot: repoRoot, baseBranch: baseBranch)
        }
    }

    /// The Git worktree `directory` is in, by its resolved path, nil outside one or when the folder is gone. Pending
    /// comments are kept under it. It reads folders instead of running git, so the main actor may ask before it
    /// opens a review.
    nonisolated static func worktreeRoot(containing directory: String) -> String? {
        guard let resolved = realpath(directory, nil) else { return nil }
        defer { free(resolved) }
        return ProgramaDirectoryTrust.findGitRoot(from: String(cString: resolved))
    }

    /// Cheap standalone "is this a git repo" check, used by `review.open` to fail fast with an
    /// `unavailable` error before creating a split (see docs/plans/diff-review-panel.md §2).
    nonisolated static func repositoryRoot(directory: String) -> String? {
        guard let output = runCommand(directory: directory, executable: "git", arguments: ["rev-parse", "--show-toplevel"]) else {
            return nil
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Paths the `.uncommitted` review would list, without building hunks: tracked changes vs
    /// `HEAD` plus untracked files. `nil` when `directory` is not in a git repo or a git command
    /// failed, so a failed probe never reads as "no changes".
    nonisolated static func uncommittedChangedPaths(directory: String) -> Set<String>? {
        guard let repoRoot = repositoryRoot(directory: directory) else { return nil }
        return changedPaths(repoRoot: repoRoot)
    }

    nonisolated static func uncommittedFileCount(directory: String) -> Int? {
        uncommittedChangedPaths(directory: directory)?.count
    }

    /// Above this many changed paths the fingerprint skips content hashes.
    static let fingerprintHashPathLimit = 500

    /// The changed paths plus the current content hash of each, so a second edit to an
    /// already-dirty file reads as a change. `nil` under the same conditions as
    /// `uncommittedChangedPaths`.
    nonisolated static func uncommittedChangeFingerprint(directory: String) -> ReviewChangeFingerprint? {
        pendingReviewProbe(directory: directory)?.fingerprint
    }

    /// Probes repository identity (`repoRoot`, `--git-common-dir`), current `HEAD` revision, and
    /// uncommitted change fingerprint off-main in one pass.
    nonisolated static func pendingReviewProbe(directory: String) -> ReviewPendingProbeResult? {
        guard let repoRoot = repositoryRoot(directory: directory),
              let headRevision = headRevision(repoRoot: repoRoot),
              let paths = changedPaths(repoRoot: repoRoot, headRevision: headRevision) else {
            return nil
        }
        let commonDir = commonGitDirectory(repoRoot: repoRoot)
        // SHORTCUT: no content hashes past `fingerprintHashPathLimit` paths, so the paths fit one
        // `git hash-object` argv (CanonicalSubprocessRunner has no stdin for `--stdin-paths`).
        // ceiling: in a diff of 500+ files, re-editing an already-dirty file shows no nudge.
        // upgrade: feed `--stdin-paths` once the runner can write stdin, or when large-diff
        // workspaces report missed nudges.
        let fingerprint: ReviewChangeFingerprint
        if paths.count > fingerprintHashPathLimit {
            fingerprint = ReviewChangeFingerprint(paths: paths, contentHashes: nil)
        } else {
            fingerprint = ReviewChangeFingerprint(paths: paths, contentHashes: contentHashes(repoRoot: repoRoot, paths: paths))
        }
        return ReviewPendingProbeResult(
            repositoryRoot: repoRoot,
            gitCommonDir: commonDir,
            headRevision: headRevision,
            fingerprint: fingerprint
        )
    }

    nonisolated static func headRevision(repoRoot: String) -> PendingReviewHeadRevision? {
        let verify = CanonicalSubprocessRunner.runAutomaticGit(
            arguments: diffGitOptions + ["rev-parse", "--verify", "--quiet", "HEAD"],
            currentDirectory: repoRoot,
            timeout: defaultTimeout,
            stdoutLimit: commandStdoutLimit,
            stderrLimit: commandStderrLimit
        )
        if verify.outcome == .exited, verify.exitStatus == 0,
           let sha = verify.stdout?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sha.isEmpty {
            return .commit(sha)
        }
        // Distinguish an unborn branch (HEAD points to an unborn ref) from a broken git invocation.
        let symbolic = CanonicalSubprocessRunner.runAutomaticGit(
            arguments: diffGitOptions + ["symbolic-ref", "--quiet", "HEAD"],
            currentDirectory: repoRoot,
            timeout: defaultTimeout,
            stdoutLimit: commandStdoutLimit,
            stderrLimit: commandStderrLimit
        )
        if symbolic.outcome == .exited, symbolic.exitStatus == 0 {
            return .unborn
        }
        return nil
    }

    nonisolated static func commonGitDirectory(repoRoot: String) -> String? {
        guard let output = runCommand(
            directory: repoRoot,
            executable: "git",
            arguments: ["rev-parse", "--path-format=absolute", "--git-common-dir"]
        ) else {
            return nil
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("/") ? trimmed : nil
    }

    /// Worktree mode + content identity per path: regular files include git file mode (`100644`
    /// or `100755`) plus `git hash-object` blob id; symlinks include `120000` plus their link
    /// target; deleted files map to `""` (preserving the `ReviewChangeFingerprint` contract).
    /// Directories/submodules (gitlinks) or unreadable entries return `nil` so callers treat
    /// the content digest as `.unverified` and never collapse them as identical mirrors.
    private nonisolated static func contentHashes(repoRoot: String, paths: Set<String>) -> [String: String]? {
        var hashes: [String: String] = [:]
        var hashable: [(path: String, mode: String)] = []
        for path in paths.sorted() {
            let fullPath = (repoRoot as NSString).appendingPathComponent(path)
            var st = stat()
            if lstat(fullPath, &st) != 0 {
                if errno == ENOENT {
                    hashes[path] = ""
                    continue
                }
                return nil
            }
            let fileType = st.st_mode & S_IFMT
            switch fileType {
            case S_IFREG:
                let gitMode = (st.st_mode & 0o111) != 0 ? "100755" : "100644"
                hashable.append((path: path, mode: gitMode))
            case S_IFLNK:
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: fullPath) else {
                    return nil
                }
                hashes[path] = "120000:\(target)"
            default:
                // Submodule/gitlink directory or special file: mark digest unverified.
                return nil
            }
        }
        guard !hashable.isEmpty else { return hashes }
        // `--no-filters` hashes the bytes on disk without running clean/LFS filter processes.
        guard case .success(let output) = runCommandResult(
            directory: repoRoot,
            executable: "git",
            arguments: ["hash-object", "--no-filters", "--"] + hashable.map(\.path)
        ) else {
            return nil
        }
        let ids = output.split(separator: "\n").map(String.init)
        guard ids.count == hashable.count else { return nil }
        for (entry, id) in zip(hashable, ids) {
            hashes[entry.path] = "\(entry.mode):\(id)"
        }
        return hashes
    }

    private nonisolated static func changedPaths(repoRoot: String, headRevision: PendingReviewHeadRevision? = nil) -> Set<String>? {
        let diffRangeArgs: [String]
        switch headRevision {
        case .commit:
            diffRangeArgs = ["HEAD"]
        case .unborn:
            diffRangeArgs = emptyTreeRangeArgs(repoRoot: repoRoot)
        case nil:
            diffRangeArgs = headDiffRangeArgs(repoRoot: repoRoot)
        }
        guard case .success(let tracked) = runCommandResult(
            directory: repoRoot,
            executable: "git",
            arguments: ["diff", "--name-only", "-z", "--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty", "--find-renames"] + diffRangeArgs
        ), case .success(let untracked) = runCommandResult(
            directory: repoRoot,
            executable: "git",
            arguments: ["ls-files", "-z", "--others", "--exclude-standard"]
        ) else {
            return nil
        }
        return Set((tracked + untracked).split(separator: "\0").map(String.init))
    }

    // MARK: - Snapshot modes

    private nonisolated static func uncommittedSnapshot(repoRoot: String, inspectUntracked: Bool) -> ReviewDiffSnapshot {
        // `HEAD` doesn't resolve on an unborn branch (a repo with commits never made yet). Diff
        // against the empty tree in that case so staged files before the first commit still show
        // up as added, instead of `git diff HEAD` failing and reading as clean.
        let diffRangeArgs = headDiffRangeArgs(repoRoot: repoRoot)
        switch diffAndOverrides(repoRoot: repoRoot, diffRangeArgs: diffRangeArgs) {
        case .failure(let error):
            // A failed diff must never look clean: skip the untracked-file merge and surface the
            // error instead of returning a partial (or empty) file list.
            return ReviewDiffSnapshot(files: [], repositoryRoot: repoRoot, resolvedBaseBranch: nil, error: error)
        case .success(let diff):
            let untracked = untrackedFileDiffs(repoRoot: repoRoot, inspectUntracked: inspectUntracked)
            // Every untracked file carries a `notDiffableReason`, so the viewer gets its header only.
            let viewerPatch = diff.viewerPatch + untracked.map { newFileHeader(path: $0.displayPath) }.joined()
            return ReviewDiffSnapshot(
                files: diff.files + untracked,
                repositoryRoot: repoRoot,
                resolvedBaseBranch: nil,
                error: nil,
                viewerPatch: viewerPatch
            )
        }
    }

    private nonisolated static func branchSnapshot(repoRoot: String, baseBranch: String) -> ReviewDiffSnapshot {
        for candidate in candidateBaseBranches(preferred: baseBranch) {
            let mergeBaseOutput = runCommand(directory: repoRoot, executable: "git", arguments: ["merge-base", "HEAD", candidate])
            guard let mergeBase = mergeBaseOutput?.trimmingCharacters(in: .whitespacesAndNewlines), !mergeBase.isEmpty else {
                continue
            }
            switch diffAndOverrides(repoRoot: repoRoot, diffRangeArgs: ["\(mergeBase)..HEAD"]) {
            case .failure(let error):
                return ReviewDiffSnapshot(files: [], repositoryRoot: repoRoot, resolvedBaseBranch: candidate, error: error)
            case .success(let diff):
                return ReviewDiffSnapshot(files: diff.files, repositoryRoot: repoRoot, resolvedBaseBranch: candidate, error: nil, viewerPatch: diff.viewerPatch)
            }
        }
        return ReviewDiffSnapshot(repositoryRoot: repoRoot, resolvedBaseBranch: nil, error: .unknownBaseBranch(baseBranch))
    }

    private nonisolated static func emptyTreeRangeArgs(repoRoot: String) -> [String] {
        guard let emptyTreeOutput = runCommand(directory: repoRoot, executable: "git", arguments: ["hash-object", "-t", "tree", "/dev/null"]) else {
            return ["HEAD"]
        }
        let emptyTree = emptyTreeOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return emptyTree.isEmpty ? ["HEAD"] : [emptyTree]
    }

    /// `["HEAD"]` normally. On an unborn branch (`git rev-parse --verify --quiet HEAD` fails --
    /// no commits yet) returns `[<empty-tree-id>]` instead, so a diff against it still enumerates
    /// staged files. Falls back to `["HEAD"]` if the empty-tree id can't be obtained, matching
    /// prior behavior (the subsequent diff will then fail and surface `.commandFailed`).
    private nonisolated static func headDiffRangeArgs(repoRoot: String) -> [String] {
        let verify = CanonicalSubprocessRunner.runAutomaticGit(
            arguments: diffGitOptions + ["rev-parse", "--verify", "--quiet", "HEAD"],
            currentDirectory: repoRoot,
            timeout: defaultTimeout,
            stdoutLimit: commandStdoutLimit,
            stderrLimit: commandStderrLimit
        )
        if verify.exitStatus == 0, verify.outcome == .exited {
            return ["HEAD"]
        }
        return emptyTreeRangeArgs(repoRoot: repoRoot)
    }

    /// Fallback chain for the "branch" mode base ref: the caller's requested base first, then
    /// local `main`, then `master`. See docs/plans/diff-review-panel.md §5 risk 6.
    private nonisolated static func candidateBaseBranches(preferred: String) -> [String] {
        var candidates = [preferred]
        if preferred != "main" { candidates.append("main") }
        if preferred != "master" { candidates.append("master") }
        return candidates
    }

    // MARK: - Diff + binary/size overrides

    private nonisolated static func diffAndOverrides(repoRoot: String, diffRangeArgs: [String]) -> Result<(files: [ReviewFileDiff], viewerPatch: String), ReviewDiffError> {
        switch runCommandResult(
            directory: repoRoot,
            executable: "git",
            arguments: ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty", "--find-renames"] + diffRangeArgs
        ) {
        case .failure(let error):
            return .failure(error)
        case .success(let diffText):
            let entries = ReviewDiffParser.parseEntries(diffText)
            var files = entries.map(\.file)
            switch binaryFilePaths(repoRoot: repoRoot, diffRangeArgs: diffRangeArgs) {
            case .failure(let error):
                return .failure(error)
            case .success(let binaryPaths):
                applyOverrides(files: &files, binaryPaths: binaryPaths)
                let viewerPatch = zip(files, entries).map { file, entry in
                    file.notDiffableReason == nil ? entry.patch : headerOnly(entry.patch)
                }.joined()
                return .success((files: files, viewerPatch: viewerPatch))
            }
        }
    }

    /// `git diff --numstat` reports `-\t-\t<path>` for binary files -- a cheap single extra
    /// invocation builds a binary-file set before the unified-diff parse.
    private nonisolated static func binaryFilePaths(repoRoot: String, diffRangeArgs: [String]) -> Result<Set<String>, ReviewDiffError> {
        switch runCommandResult(
            directory: repoRoot,
            executable: "git",
            arguments: ["diff", "--numstat", "--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty", "--find-renames"] + diffRangeArgs
        ) {
        case .failure(let error):
            return .failure(error)
        case .success(let output):
            var paths: Set<String> = []
            for line in output.split(separator: "\n") {
                let columns = line.split(separator: "\t")
                guard columns.count >= 3, columns[0] == "-", columns[1] == "-" else { continue }
                paths.insert(String(columns[2]))
            }
            return .success(paths)
        }
    }

    private nonisolated static func applyOverrides(files: inout [ReviewFileDiff], binaryPaths: Set<String>) {
        for index in files.indices {
            let path = files[index].newPath ?? files[index].oldPath
            if let path, binaryPaths.contains(path) {
                files[index].notDiffableReason = .binary
                files[index].hunks = []
                continue
            }
            let hunkByteCount = files[index].hunks.reduce(0) { total, hunk in
                total + hunk.lines.reduce(0) { $0 + $1.text.utf8.count }
            }
            if Int64(hunkByteCount) > maxDiffBytesPerFile {
                files[index].notDiffableReason = .tooLarge(sizeBytes: Int64(hunkByteCount))
                files[index].hunks = []
            }
        }
    }

    /// A file entry cut before its first hunk, so the viewer shows the file without its content.
    private nonisolated static func headerOnly(_ patch: String) -> String {
        guard let firstHunk = patch.range(of: "\n@@") else { return patch }
        return String(patch[..<firstHunk.lowerBound]) + "\n"
    }

    // MARK: - Untracked files

    /// `inspectUntracked: false` lists names only: sizing and binary sniffing open each file, which blocks on a named pipe.
    private nonisolated static func untrackedFileDiffs(repoRoot: String, inspectUntracked: Bool) -> [ReviewFileDiff] {
        guard let output = runCommand(directory: repoRoot, executable: "git", arguments: ["ls-files", "-z", "--others", "--exclude-standard"]) else {
            return []
        }
        // NUL-separated so a path with a tab, quote or newline arrives verbatim, not C-quoted.
        let paths = output.split(separator: "\0").map(String.init).filter { !$0.isEmpty }
        if !inspectUntracked {
            return paths.map { ReviewFileDiff(oldPath: nil, newPath: $0, status: .added, hunks: [], notDiffableReason: .newUntrackedFile) }
        }
        return paths.map { untrackedFileDiff(repoRoot: repoRoot, path: $0) }
    }

    private nonisolated static func untrackedFileDiff(repoRoot: String, path: String) -> ReviewFileDiff {
        let fullPath = (repoRoot as NSString).appendingPathComponent(path)
        let attributes = try? FileManager.default.attributesOfItem(atPath: fullPath)
        let size: Int64
        if let number = attributes?[.size] as? NSNumber {
            size = number.int64Value
        } else {
            size = 0
        }

        if size > maxDiffBytesPerFile {
            return ReviewFileDiff(oldPath: nil, newPath: path, status: .added, hunks: [], notDiffableReason: .tooLarge(sizeBytes: size))
        }
        if isLikelyBinary(fullPath: fullPath) {
            return ReviewFileDiff(oldPath: nil, newPath: path, status: .added, hunks: [], notDiffableReason: .binary)
        }
        return ReviewFileDiff(oldPath: nil, newPath: path, status: .added, hunks: [], notDiffableReason: .newUntrackedFile)
    }

    /// The header `git diff` would write for a new file, with no hunks.
    private nonisolated static func newFileHeader(path: String) -> String {
        let newPath = gitQuotedPath("b/" + path)
        return "diff --git \(gitQuotedPath("a/" + path)) \(newPath)\nnew file mode 100644\n--- /dev/null\n+++ \(newPath)\n"
    }

    /// Quotes a path the way git does with `core.quotePath=false`, so a quote, backslash or
    /// control character (a newline above all) cannot break the patch into extra lines.
    private nonisolated static func gitQuotedPath(_ path: String) -> String {
        let needsQuoting = path.unicodeScalars.contains { $0 == "\"" || $0 == "\\" || $0.value < 0x20 || $0.value == 0x7f }
        guard needsQuoting else { return path }
        var quoted = "\""
        for scalar in path.unicodeScalars {
            switch scalar {
            case "\"": quoted += "\\\""
            case "\\": quoted += "\\\\"
            case "\t": quoted += "\\t"
            case "\n": quoted += "\\n"
            case "\r": quoted += "\\r"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7f {
                    quoted += String(format: "\\%03o", scalar.value)
                } else {
                    quoted.unicodeScalars.append(scalar)
                }
            }
        }
        return quoted + "\""
    }

    private nonisolated static func isLikelyBinary(fullPath: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: fullPath) else { return false }
        defer { handle.closeFile() }
        let sample = handle.readData(ofLength: 8000)
        return sample.contains(0)
    }

    // MARK: - Process plumbing

    /// Neutralizes user git config the parser cannot cope with: octal-quoted non-ASCII paths
    /// (`core.quotePath`), `a/`/`b/` prefixes removed or renamed (`diff.noprefix`,
    /// `diff.mnemonicPrefix`). External diff drivers and textconv filters are disabled per
    /// command with `--no-ext-diff --no-textconv`. Every call also gets the automatic-git
    /// hardening (`CanonicalSubprocessRunner.automaticGitOptions`).
    private static let diffGitOptions: [String] = [
        "-c", "core.quotePath=false",
        "-c", "diff.noprefix=false",
        "-c", "diff.mnemonicPrefix=false",
    ]

    /// Runs `git` (the only executable this prober uses) with the hardening above.
    private nonisolated static func runGit(directory: String, arguments: [String]) -> CanonicalSubprocessResult {
        CanonicalSubprocessRunner.runAutomaticGit(
            arguments: diffGitOptions + arguments,
            currentDirectory: directory,
            timeout: defaultTimeout,
            stdoutLimit: commandStdoutLimit,
            stderrLimit: commandStderrLimit
        )
    }

    private nonisolated static func runCommand(directory: String, executable: String, arguments: [String]) -> String? {
        let result = runGit(directory: directory, arguments: arguments)
        guard result.exitStatus == 0, result.outcome == .exited else {
            return nil
        }
        return result.stdout
    }

    /// Like `runCommand`, but surfaces failure as `.commandFailed` instead of substituting an
    /// empty string -- used everywhere a command failure must not be silently read as "no
    /// changes". See M12 in docs/audits/codebase-audit-2026-09-11.md.
    private nonisolated static func runCommandResult(directory: String, executable: String, arguments: [String]) -> Result<String, ReviewDiffError> {
        let result = runGit(directory: directory, arguments: arguments)
        guard result.exitStatus == 0, result.outcome == .exited else {
            let stderrText = (result.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let commandDescription = ([executable] + arguments).joined(separator: " ")
            let detail = stderrText.isEmpty ? "exit status \(result.exitStatus), outcome \(result.outcome)" : stderrText
            return .failure(.commandFailed("\(commandDescription): \(detail)"))
        }
        return .success(result.stdout ?? "")
    }
}
