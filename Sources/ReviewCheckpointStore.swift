import Foundation

/// One saved working-tree snapshot under `refs/programa/checkpoints/<workspace>/<surface>/<seq>`.
struct ReviewCheckpoint: Equatable, Sendable {
    enum Kind: String, Sendable {
        /// Saved when an agent turn started in the surface.
        case turnStart = "turn start"
        /// Saved by `restore` just before it rewrote the files, so the revert can be undone.
        case beforeRevert = "before revert"
    }

    let ref: String
    let commit: String
    let tree: String
    let kind: Kind
    let expectedCommit: String?
}

enum ReviewCheckpointError: Error, Equatable, Sendable {
    case notGitRepository
    case checkpointNotFound
    case turnEndUnavailable
    case conflicts([String])
    case blockedPaths([String])
    /// The current files could not be saved first (too many changes or a file too large).
    case tooLargeToSave
    case commandFailed(String)
}

/// Per-turn file checkpoints. A checkpoint is a commit whose tree is the working tree
/// (tracked plus untracked, `.gitignore` respected), built in a temporary index file so the
/// repository's real index, `HEAD` and branches are never touched. Submodule contents are not
/// captured and never restored. Every call runs git synchronously: callers dispatch onto `queue`.
enum ReviewCheckpointStore {
    /// Serializes checkpoint git work so two saves never race for the same sequence number.
    static let queue = DispatchQueue(label: "com.darkroom.programa.review-checkpoints", qos: .utility)

    static let refRoot = "refs/programa/checkpoints"
    static let keepCount = 20
    /// More changed paths than this (tracked changes plus untracked files) skips the checkpoint.
    static let maxChangedPaths = ReviewDiffProber.fingerprintHashPathLimit
    /// Any untracked file larger than this skips the checkpoint.
    static let maxUntrackedFileBytes: Int64 = 10 * 1024 * 1024
    /// Checkpoints of other workspaces older than this are deleted on save: workspace ids do not
    /// survive an app restart, so nothing else would ever delete them.
    static let staleAge: TimeInterval = 7 * 24 * 60 * 60

    private static let quickTimeout: TimeInterval = 10
    private static let treeTimeout: TimeInterval = 60
    private static let stdoutLimit = 32 * 1024 * 1024
    private static let stderrLimit = 1024 * 1024
    private static let gitOptions = ["-c", "core.hooksPath=/dev/null", "-c", "core.quotePath=false"]
    /// A repository with no git identity configured can still record checkpoints.
    private static let identityEnvironment = [
        "GIT_AUTHOR_NAME": "Programa",
        "GIT_AUTHOR_EMAIL": "checkpoints@programa.invalid",
        "GIT_COMMITTER_NAME": "Programa",
        "GIT_COMMITTER_EMAIL": "checkpoints@programa.invalid",
    ]
    private static let subjectPrefix = "programa checkpoint: "
    private static let pairedSuffix = " (paired)"
    private static let baselineSubject = "programa checkpoint baseline"
    private static let gitlinkMode = "160000"

    static func refPrefix(workspaceId: UUID, surfaceId: UUID) -> String {
        "\(refRoot)/\(workspaceId.uuidString)/\(surfaceId.uuidString)/"
    }

    // MARK: - Public API

    /// Saves the working tree as a checkpoint and prunes the surface down to `keepCount`. Returns
    /// the ref holding the current state (the newest existing one when the tree is unchanged), or
    /// `nil` when the directory is not a git repo, the change set is over the limits, or git failed.
    @discardableResult
    static func save(
        directory: String,
        workspaceId: UUID,
        surfaceId: UUID,
        kind: ReviewCheckpoint.Kind = .turnStart
    ) -> String? {
        guard let repoRoot = ReviewDiffProber.repositoryRoot(directory: directory) else { return nil }
        let prefix = refPrefix(workspaceId: workspaceId, surfaceId: surfaceId)
        return try? saveStart(repoRoot: repoRoot, prefix: prefix, workspaceId: workspaceId, kind: kind).get().ref
    }

    final class Turn: @unchecked Sendable {
        private let directory: String
        private let workspaceId: UUID
        private let surfaceId: UUID
        private var start: (root: String, checkpoint: ReviewCheckpoint)?

        init(directory: String, workspaceId: UUID, surfaceId: UUID) {
            self.directory = directory
            self.workspaceId = workspaceId
            self.surfaceId = surfaceId
        }

        @discardableResult
        func begin() -> String? {
            dispatchPrecondition(condition: .onQueue(ReviewCheckpointStore.queue))
            guard let root = ReviewDiffProber.repositoryRoot(directory: directory),
                  let checkpoint = try? saveStart(
                    repoRoot: root, prefix: refPrefix(workspaceId: workspaceId, surfaceId: surfaceId),
                    workspaceId: workspaceId, kind: .turnStart
                  ).get() else { return nil }
            start = (root, checkpoint)
            return checkpoint.ref
        }

        @discardableResult
        func finish() -> Bool {
            dispatchPrecondition(condition: .onQueue(ReviewCheckpointStore.queue))
            guard let start else { return false }
            self.start = nil
            return recordTurnEnd(repoRoot: start.root, checkpoint: start.checkpoint)
        }
    }

    private static func recordTurnEnd(repoRoot: String, checkpoint: ReviewCheckpoint) -> Bool {
        guard checkpoint.kind == .turnStart, checkpoint.expectedCommit == nil,
              let tree = try? snapshotTree(repoRoot: repoRoot, hasHead: headCommit(repoRoot: repoRoot) != nil).get(),
              let end = try? makeCommit(repoRoot: repoRoot, tree: tree, subject: baselineSubject).get(),
              let paired = try? makeCommit(
                repoRoot: repoRoot, tree: checkpoint.tree, subject: subjectPrefix + checkpoint.kind.rawValue + pairedSuffix,
                parent: end
              ).get() else { return false }
        return output(repoRoot: repoRoot, ["update-ref", checkpoint.ref, paired, checkpoint.commit]) != nil
    }

    /// The surface's checkpoints in `directory`'s repo, newest first.
    static func list(directory: String, workspaceId: UUID, surfaceId: UUID) -> [ReviewCheckpoint] {
        guard let repoRoot = ReviewDiffProber.repositoryRoot(directory: directory) else { return [] }
        return list(repoRoot: repoRoot, prefix: refPrefix(workspaceId: workspaceId, surfaceId: surfaceId)) ?? []
    }

    static func prune(directory: String, workspaceId: UUID, surfaceId: UUID, keep: Int = keepCount) {
        guard let repoRoot = ReviewDiffProber.repositoryRoot(directory: directory) else { return }
        prune(repoRoot: repoRoot, prefix: refPrefix(workspaceId: workspaceId, surfaceId: surfaceId), keep: keep)
    }

    static func restore(
        ref: String,
        directory: String,
        workspaceId: UUID,
        surfaceId: UUID,
        expectedCommit: String? = nil,
        overwriteConflicts: Bool = false
    ) -> Result<Void, ReviewCheckpointError> {
        guard let repoRoot = ReviewDiffProber.repositoryRoot(directory: directory) else {
            return .failure(.notGitRepository)
        }
        let prefix = refPrefix(workspaceId: workspaceId, surfaceId: surfaceId)
        guard let existing = list(repoRoot: repoRoot, prefix: prefix),
              let target = existing.first(where: { $0.ref == ref }),
              expectedCommit == nil || target.commit == expectedCommit else {
            return .failure(.checkpointNotFound)
        }
        guard let baseline = target.expectedCommit else { return .failure(.turnEndUnavailable) }

        do throws(ReviewCheckpointError) {
            let scope = try treeChanges(repoRoot: repoRoot, from: baseline, to: target.tree).get().filter { !$0.isGitlink }
            guard !scope.isEmpty else { return .success(()) }
            let current = try snapshotTree(repoRoot: repoRoot, hasHead: headCommit(repoRoot: repoRoot) != nil).get()
            let paths = Set(scope.map(\.path))
            let later = try treeChanges(repoRoot: repoRoot, from: baseline, to: current).get()
            let laterPaths = Set(later.map(\.path))
            let laterParents = Set(later.flatMap { parentPaths(of: $0.path) })
            let conflicts = paths.filter { path in
                laterPaths.contains(path) || laterParents.contains(path) ||
                    parentPaths(of: path).contains(where: laterPaths.contains)
            }.sorted()
            guard overwriteConflicts || conflicts.isEmpty else { return .failure(.conflicts(conflicts)) }

            let changes = try treeChanges(repoRoot: repoRoot, from: current, to: target.tree).get()
                .filter { paths.contains($0.path) }
            guard !changes.isEmpty else { return .success(()) }
            let deletes = Set(changes.filter(\.deletesPath).map(\.path))
            let blocked = changes.filter { change in
                change.isGitlink || !canApply(change, repoRoot: repoRoot, deletes: deletes)
            }.map(\.path).sorted()
            guard blocked.isEmpty else { return .failure(.blockedPaths(blocked)) }

            let projected = try projectedTree(repoRoot: repoRoot, current: current, changes: changes).get()
            let projectedChanges = try treeChanges(repoRoot: repoRoot, from: current, to: projected).get()
            guard Set(projectedChanges.map(\.path)) == Set(changes.map(\.path)) else {
                return .failure(.blockedPaths(changes.map(\.path).sorted()))
            }
            let projectedCommit = try makeCommit(repoRoot: repoRoot, tree: projected, subject: baselineSubject).get()
            let saveKind: ReviewCheckpoint.Kind = target.kind == .beforeRevert ? .turnStart : .beforeRevert
            _ = try saveCheckpoint(
                repoRoot: repoRoot, prefix: prefix, workspaceId: workspaceId, existing: existing,
                tree: current, kind: saveKind, parent: projectedCommit, paired: true
            ).get()

            let undeleted = deletes.sorted().filter { !removeFile(repoRoot: repoRoot, path: $0) }
            let writes = changes.filter { !$0.deletesPath }.map(\.path)
            if !writes.isEmpty {
                try checkout(repoRoot: repoRoot, tree: target.tree, paths: writes).get()
            }
            if !undeleted.isEmpty {
                return .failure(.commandFailed("could not remove \(undeleted.joined(separator: ", "))"))
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    /// Deletes every checkpoint the workspace recorded in `directory`'s repo.
    static func deleteAll(workspaceId: UUID, directory: String) {
        guard let repoRoot = ReviewDiffProber.repositoryRoot(directory: directory) else { return }
        let prefix = "\(refRoot)/\(workspaceId.uuidString)/"
        guard let refs = output(repoRoot: repoRoot, ["for-each-ref", "--format=%(refname)", prefix]) else { return }
        for ref in refs.split(separator: "\n") where !ref.isEmpty {
            _ = run(repoRoot: repoRoot, ["update-ref", "-d", String(ref)])
        }
    }

    // MARK: - Save

    private static func headCommit(repoRoot: String) -> String? {
        output(repoRoot: repoRoot, ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func saveStart(
        repoRoot: String,
        prefix: String,
        workspaceId: UUID,
        kind: ReviewCheckpoint.Kind
    ) -> Result<ReviewCheckpoint, ReviewCheckpointError> {
        guard let existing = list(repoRoot: repoRoot, prefix: prefix) else {
            return .failure(.commandFailed("for-each-ref \(prefix)"))
        }
        let head = headCommit(repoRoot: repoRoot)
        return snapshotTree(repoRoot: repoRoot, hasHead: head != nil).flatMap { tree in
            if let newest = existing.first, newest.tree == tree, newest.kind == kind, newest.expectedCommit == nil {
                return .success(newest)
            }
            return saveCheckpoint(
                repoRoot: repoRoot, prefix: prefix, workspaceId: workspaceId, existing: existing,
                tree: tree, kind: kind, parent: head
            )
        }
    }

    private static func makeCommit(
        repoRoot: String, tree: String, subject: String, parent: String? = nil
    ) -> Result<String, ReviewCheckpointError> {
        var arguments = ["commit-tree", tree, "-m", subject]
        if let parent { arguments += ["-p", parent] }
        let result = run(repoRoot: repoRoot, arguments, environment: identityEnvironment)
        guard let commit = succeededOutput(result)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !commit.isEmpty else {
            return .failure(.commandFailed(failureDetail("commit-tree", result)))
        }
        return .success(commit)
    }

    private static func saveCheckpoint(
        repoRoot: String,
        prefix: String,
        workspaceId: UUID,
        existing: [ReviewCheckpoint],
        tree: String,
        kind: ReviewCheckpoint.Kind,
        parent: String?,
        paired: Bool = false
    ) -> Result<ReviewCheckpoint, ReviewCheckpointError> {
        makeCommit(
            repoRoot: repoRoot, tree: tree, subject: subjectPrefix + kind.rawValue + (paired ? pairedSuffix : ""),
            parent: parent
        ).flatMap { commit in
            let nextSequence = (existing.first.flatMap { sequence(of: $0.ref) } ?? 0) + 1
            let ref = prefix + String(format: "%06d", nextSequence)
            let update = run(repoRoot: repoRoot, ["update-ref", ref, commit, ""])
            guard succeededOutput(update) != nil else {
                return .failure(.commandFailed(failureDetail("update-ref", update)))
            }
            prune(repoRoot: repoRoot, prefix: prefix, keep: keepCount)
            pruneStale(repoRoot: repoRoot, keepingWorkspace: workspaceId)
            return .success(ReviewCheckpoint(
                ref: ref, commit: commit, tree: tree, kind: kind, expectedCommit: paired ? parent : nil
            ))
        }
    }

    /// Writes the working tree to a tree object through a temporary index. The temporary index
    /// starts as a copy of the real one (whose stat cache saves rehashing every tracked file),
    /// or `HEAD`'s tree if the copy fails; the real index file is only ever read.
    private static func snapshotTree(repoRoot: String, hasHead: Bool) -> Result<String, ReviewCheckpointError> {
        if let error = limitViolation(repoRoot: repoRoot) {
            return .failure(error)
        }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-checkpoint-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        } catch {
            return .failure(.commandFailed("temporary index directory: \(error.localizedDescription)"))
        }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let indexPath = scratch.appendingPathComponent("index").path
        let environment = ["GIT_INDEX_FILE": indexPath]

        var seeded = false
        if let realIndex = realIndexPath(repoRoot: repoRoot), FileManager.default.fileExists(atPath: realIndex) {
            seeded = (try? FileManager.default.copyItem(atPath: realIndex, toPath: indexPath)) != nil
        }
        if !seeded, hasHead {
            let readTree = run(repoRoot: repoRoot, ["read-tree", "HEAD"], environment: environment)
            guard succeededOutput(readTree) != nil else {
                return .failure(.commandFailed(failureDetail("read-tree", readTree)))
            }
        }
        let add = run(repoRoot: repoRoot, ["add", "-A"], environment: environment, timeout: treeTimeout)
        guard succeededOutput(add) != nil else {
            return .failure(.commandFailed(failureDetail("add -A", add)))
        }
        let writeTree = run(repoRoot: repoRoot, ["write-tree"], environment: environment)
        guard let tree = succeededOutput(writeTree)?.trimmingCharacters(in: .whitespacesAndNewlines), !tree.isEmpty else {
            return .failure(.commandFailed(failureDetail("write-tree", writeTree)))
        }
        return .success(tree)
    }

    private static func limitViolation(repoRoot: String) -> ReviewCheckpointError? {
        guard let changed = ReviewDiffProber.uncommittedChangedPaths(directory: repoRoot),
              let untracked = output(repoRoot: repoRoot, ["ls-files", "-z", "--others", "--exclude-standard"]) else {
            return .commandFailed("listing changed files")
        }
        guard changed.count <= maxChangedPaths else { return .tooLargeToSave }
        for path in untracked.split(separator: "\0") where !path.isEmpty {
            let fullPath = (repoRoot as NSString).appendingPathComponent(String(path))
            let size = (try? FileManager.default.attributesOfItem(atPath: fullPath)[.size] as? NSNumber)?.int64Value ?? 0
            if size > maxUntrackedFileBytes { return .tooLargeToSave }
        }
        return nil
    }

    /// The real index path; `.git` is a file in a linked worktree, so ask git.
    private static func realIndexPath(repoRoot: String) -> String? {
        guard let path = output(repoRoot: repoRoot, ["rev-parse", "--git-path", "index"])?
            .trimmingCharacters(in: .newlines), !path.isEmpty else { return nil }
        return path.hasPrefix("/") ? path : (repoRoot as NSString).appendingPathComponent(path)
    }

    // MARK: - Listing and pruning

    private static func list(repoRoot: String, prefix: String) -> [ReviewCheckpoint]? {
        guard let records = output(repoRoot: repoRoot, [
            "for-each-ref", "--sort=-refname",
            "--format=%(refname)%00%(objectname)%00%(tree)%00%(contents:subject)%00%(parent)",
            prefix,
        ]) else { return nil }
        return records.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 5, sequence(of: fields[0]) != nil else { return nil }
            let subject = fields[3]
            let paired = subject.hasSuffix(pairedSuffix)
            let kindName = paired ? String(subject.dropLast(pairedSuffix.count)) : subject
            let kind = ReviewCheckpoint.Kind(rawValue: String(kindName.dropFirst(subjectPrefix.count))) ?? .turnStart
            let expectedCommit = paired && !fields[4].isEmpty ? fields[4] : nil
            return ReviewCheckpoint(ref: fields[0], commit: fields[1], tree: fields[2], kind: kind, expectedCommit: expectedCommit)
        }
    }

    private static func prune(repoRoot: String, prefix: String, keep: Int) {
        guard let checkpoints = list(repoRoot: repoRoot, prefix: prefix),
              checkpoints.count > keep else { return }
        for checkpoint in checkpoints.dropFirst(max(keep, 0)) {
            _ = run(repoRoot: repoRoot, ["update-ref", "-d", checkpoint.ref])
        }
    }

    private static func pruneStale(repoRoot: String, keepingWorkspace workspaceId: UUID) {
        guard let records = output(repoRoot: repoRoot, [
            "for-each-ref", "--format=%(refname)%00%(committerdate:unix)", "\(refRoot)/",
        ]) else { return }
        let cutoff = Date().addingTimeInterval(-staleAge).timeIntervalSince1970
        let ownPrefix = "\(refRoot)/\(workspaceId.uuidString)/"
        for line in records.split(separator: "\n") {
            let fields = line.split(separator: "\0").map(String.init)
            guard fields.count == 2, !fields[0].hasPrefix(ownPrefix),
                  let timestamp = TimeInterval(fields[1]), timestamp < cutoff else { continue }
            _ = run(repoRoot: repoRoot, ["update-ref", "-d", fields[0]])
        }
    }

    private static func sequence(of ref: String) -> Int? {
        guard let last = ref.split(separator: "/").last, last.count == 6 else { return nil }
        return Int(last)
    }

    // MARK: - Restore

    private struct TreeChange {
        let path: String
        let oldMode: String
        let newMode: String
        let newObject: String

        var deletesPath: Bool { newMode == "000000" }
        var isGitlink: Bool { oldMode == gitlinkMode || newMode == gitlinkMode }
    }

    private static func treeChanges(repoRoot: String, from: String, to: String) -> Result<[TreeChange], ReviewCheckpointError> {
        let result = run(repoRoot: repoRoot, [
            "diff-tree", "-r", "-z", "--raw", "--no-renames", "--no-ext-diff", "--no-abbrev",
            "\(from)^{tree}", "\(to)^{tree}",
        ])
        guard let raw = succeededOutput(result) else {
            return .failure(.commandFailed(failureDetail("diff-tree", result)))
        }
        // Records are `:<old mode> <new mode> <old id> <new id> <status>` NUL `<path>` NUL.
        let fields = raw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var changes: [TreeChange] = []
        var index = 0
        while index + 1 < fields.count {
            let header = fields[index].split(separator: " ")
            let path = fields[index + 1]
            index += 2
            guard header.count == 5, header[0].hasPrefix(":") else { continue }
            changes.append(TreeChange(
                path: path, oldMode: String(header[0].dropFirst()), newMode: String(header[1]),
                newObject: String(header[3])
            ))
        }
        return .success(changes)
    }

    private static func parentPaths(of path: String) -> [String] {
        path.indices.filter { path[$0] == "/" }.map { String(path[..<$0]) }
    }

    private static func canApply(_ change: TreeChange, repoRoot: String, deletes: Set<String>) -> Bool {
        let files = FileManager.default
        for parent in parentPaths(of: change.path) {
            if let type = (try? files.attributesOfItem(atPath: repoRoot + "/" + parent))?[.type] as? FileAttributeType,
               type != .typeDirectory {
                return deletes.contains(parent)
            }
        }
        let fullPath = repoRoot + "/" + change.path
        guard let type = (try? files.attributesOfItem(atPath: fullPath))?[.type] as? FileAttributeType else {
            return true
        }
        if type != .typeDirectory {
            return change.oldMode != "000000"
        }
        guard !change.deletesPath, let entries = try? files.subpathsOfDirectory(atPath: fullPath) else {
            return false
        }
        return entries.allSatisfy { entry in
            let path = change.path + "/" + entry
            if deletes.contains(path) { return true }
            let type = (try? files.attributesOfItem(atPath: repoRoot + "/" + path))?[.type] as? FileAttributeType
            return type == .typeDirectory && deletes.contains { $0.hasPrefix(path + "/") }
        } && !entries.isEmpty
    }

    private static func projectedTree(
        repoRoot: String, current: String, changes: [TreeChange]
    ) -> Result<String, ReviewCheckpointError> {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-checkpoint-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("entries")
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let ordered = changes.filter(\.deletesPath) + changes.filter { !$0.deletesPath }
            let entries = ordered.map { "\($0.newMode) \($0.newObject)\t\($0.path)\0" }.joined()
            try Data(entries.utf8).write(to: input)
        } catch {
            return .failure(.commandFailed(error.localizedDescription))
        }
        let environment = ["GIT_INDEX_FILE": scratch.appendingPathComponent("index").path]
        let read = run(repoRoot: repoRoot, ["read-tree", current], environment: environment)
        guard succeededOutput(read) != nil else {
            return .failure(.commandFailed(failureDetail("read-tree", read)))
        }
        let update = run(repoRoot: repoRoot, ["update-index", "-z", "--index-info"], environment: environment, stdinPath: input.path)
        guard succeededOutput(update) != nil else {
            return .failure(.commandFailed(failureDetail("update-index", update)))
        }
        let write = run(repoRoot: repoRoot, ["write-tree"], environment: environment)
        guard let tree = succeededOutput(write)?.trimmingCharacters(in: .whitespacesAndNewlines), !tree.isEmpty else {
            return .failure(.commandFailed(failureDetail("write-tree", write)))
        }
        return .success(tree)
    }

    /// `git checkout <tree> -- <paths>` against a throwaway index: the files are written with the
    /// repo's checkout rules (modes, symlinks, smudge filters) while the real index stays as is.
    private static func checkout(repoRoot: String, tree: String, paths: [String]) -> Result<Void, ReviewCheckpointError> {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-checkpoint-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try Data(paths.joined(separator: "\0").utf8).write(to: scratch.appendingPathComponent("paths"))
        } catch {
            return .failure(.commandFailed("checkout pathspec file: \(error.localizedDescription)"))
        }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let result = run(
            repoRoot: repoRoot,
            [
                "--literal-pathspecs", "checkout", tree,
                "--pathspec-from-file=\(scratch.appendingPathComponent("paths").path)", "--pathspec-file-nul",
            ],
            environment: ["GIT_INDEX_FILE": scratch.appendingPathComponent("index").path],
            timeout: treeTimeout
        )
        guard succeededOutput(result) != nil else {
            return .failure(.commandFailed(failureDetail("checkout", result)))
        }
        return .success(())
    }

    /// Removes a file or symlink the checkpoint does not have, then any parent directories it
    /// leaves empty, stopping at the repo root. Directories are never removed recursively.
    /// Returns false when the path is still there afterwards; an already-missing path is success.
    private static func removeFile(repoRoot: String, path: String) -> Bool {
        let fileManager = FileManager.default
        let fullPath = (repoRoot as NSString).appendingPathComponent(path)
        guard let type = (try? fileManager.attributesOfItem(atPath: fullPath))?[.type] as? FileAttributeType else {
            return true
        }
        guard type != .typeDirectory, (try? fileManager.removeItem(atPath: fullPath)) != nil else { return false }
        var parent = (fullPath as NSString).deletingLastPathComponent
        while parent.count > repoRoot.count, parent.hasPrefix(repoRoot + "/"),
              (try? fileManager.contentsOfDirectory(atPath: parent))?.isEmpty == true {
            try? fileManager.removeItem(atPath: parent)
            parent = (parent as NSString).deletingLastPathComponent
        }
        return true
    }

    // MARK: - Process plumbing

    private static func run(
        repoRoot: String,
        _ arguments: [String],
        environment: [String: String] = [:],
        timeout: TimeInterval = quickTimeout,
        stdinPath: String? = nil
    ) -> CanonicalSubprocessResult {
        CanonicalSubprocessRunner.runAutomaticGit(
            arguments: gitOptions + arguments,
            currentDirectory: repoRoot,
            timeout: timeout,
            stdoutLimit: stdoutLimit,
            stderrLimit: stderrLimit,
            environmentOverrides: environment,
            stdinPath: stdinPath
        )
    }

    private static func output(repoRoot: String, _ arguments: [String]) -> String? {
        succeededOutput(run(repoRoot: repoRoot, arguments))
    }

    private static func succeededOutput(_ result: CanonicalSubprocessResult) -> String? {
        guard result.exitStatus == 0, result.outcome == .exited else { return nil }
        return result.stdout ?? ""
    }

    private static func failureDetail(_ command: String, _ result: CanonicalSubprocessResult) -> String {
        let stderr = (result.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return "git \(command): " + (stderr.isEmpty ? "exit status \(String(describing: result.exitStatus)), \(result.outcome)" : stderr)
    }
}
