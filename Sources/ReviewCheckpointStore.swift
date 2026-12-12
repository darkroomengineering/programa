import CryptoKit
import Darwin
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
    var createdAt: Date? = nil
    var changedFiles: Int? = nil
    var insertions: Int? = nil
    var deletions: Int? = nil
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
        let directory: String
        private let workspaceId: UUID
        private let surfaceId: UUID
        let startedAt: Date
        private var start: (root: String, checkpoint: ReviewCheckpoint)?

        init(directory: String, workspaceId: UUID, surfaceId: UUID, startedAt: Date = Date()) {
            self.directory = directory
            self.workspaceId = workspaceId
            self.surfaceId = surfaceId
            self.startedAt = startedAt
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
        func finish(at endedAt: Date = Date()) -> Bool {
            dispatchPrecondition(condition: .onQueue(ReviewCheckpointStore.queue))
            guard let start else { return false }
            self.start = nil
            return recordTurnEnd(
                repoRoot: start.root, checkpoint: start.checkpoint, startedAt: startedAt, endedAt: endedAt
            )
        }
    }

    private static func recordTurnEnd(
        repoRoot: String, checkpoint: ReviewCheckpoint, startedAt: Date, endedAt: Date
    ) -> Bool {
        guard checkpoint.kind == .turnStart, checkpoint.expectedCommit == nil, startedAt <= endedAt,
              let captured = try? snapshotTree(repoRoot: repoRoot, hasHead: headCommit(repoRoot: repoRoot) != nil).get(),
              let changes = try? treeChanges(repoRoot: repoRoot, from: checkpoint.tree, to: captured).get()
        else { return false }
        let turnChanges = changes.filter {
            guard !$0.isGitlink else { return false }
            // A deletion leaves no inode to date, and its directory's times move with any later
            // edit beside it, so every deletion since the turn started counts as the turn's.
            if $0.deletesPath { return true }
            guard let timestamp = changeTimestamp($0, repoRoot: repoRoot) else { return false }
            return startedAt <= timestamp && timestamp <= endedAt
        }
        let tree: String
        if turnChanges.count == changes.count {
            tree = captured
        } else if turnChanges.isEmpty {
            tree = checkpoint.tree
        } else {
            guard let filtered = try? projectedTree(repoRoot: repoRoot, current: checkpoint.tree, changes: turnChanges).get(),
                  let recorded = try? treeChanges(repoRoot: repoRoot, from: checkpoint.tree, to: filtered).get(),
                  Set(recorded.map(\.path)) == Set(turnChanges.map(\.path)) else { return false }
            tree = filtered
        }
        guard let end = try? makeCommit(repoRoot: repoRoot, tree: tree, subject: baselineSubject).get(),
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

    /// Convenience overload accepting a repository root URL directly.
    static func list(in repoRoot: URL, workspaceId: UUID, surfaceId: UUID) -> [ReviewCheckpoint] {
        list(directory: repoRoot.path, workspaceId: workspaceId, surfaceId: surfaceId)
    }

    /// Computes a lightweight `(files, insertions, deletions)` diff summary between the checkpoint
    /// start commit and its paired turn-end commit (or `HEAD` if unpaired).
    static func diffSummary(
        in repoRoot: URL,
        checkpoint: ReviewCheckpoint
    ) -> (files: Int, insertions: Int, deletions: Int)? {
        let target = checkpoint.expectedCommit ?? "HEAD"
        guard let raw = output(
            repoRoot: repoRoot.path,
            ["diff", "--numstat", "--no-ext-diff", checkpoint.commit, target]
        ) else {
            return nil
        }
        return parseNumstat(raw)
    }

    private static func parseNumstat(_ raw: String) -> (files: Int, insertions: Int, deletions: Int) {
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

    static func prune(directory: String, workspaceId: UUID, surfaceId: UUID, keep: Int = keepCount) {
        guard let repoRoot = ReviewDiffProber.repositoryRoot(directory: directory) else { return }
        prune(repoRoot: repoRoot, prefix: refPrefix(workspaceId: workspaceId, surfaceId: surfaceId), keep: keep)
    }

    /// `beforeReplacing` runs with each path just before it is written or removed, after the last
    /// check of its content; tests use it to race a save against the revert.
    static func restore(
        ref: String,
        directory: String,
        workspaceId: UUID,
        surfaceId: UUID,
        expectedCommit: String? = nil,
        confirmedConflictPaths: Set<String> = [],
        beforeReplacing: (String) -> Void = { _ in }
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
            let changes = try treeChanges(repoRoot: repoRoot, from: current, to: target.tree).get()
                .filter { paths.contains($0.path) }
            guard !changes.isEmpty else { return .success(()) }

            let later = try treeChanges(repoRoot: repoRoot, from: baseline, to: current).get()
            let laterPaths = Set(later.map(\.path))
            let laterParents = Set(later.flatMap { parentPaths(of: $0.path) })
            let conflicts = changes.map(\.path).filter { path in
                laterPaths.contains(path) || laterParents.contains(path) ||
                    parentPaths(of: path).contains(where: laterPaths.contains)
            }.sorted()
            guard conflicts.allSatisfy(confirmedConflictPaths.contains) else {
                return .failure(.conflicts(conflicts))
            }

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
            let stage = try stageFiles(repoRoot: repoRoot, changes: changes.filter { !$0.deletesPath }).get()
            defer { try? FileManager.default.removeItem(atPath: stage) }
            let projectedCommit = try makeCommit(repoRoot: repoRoot, tree: projected, subject: baselineSubject).get()
            let saveKind: ReviewCheckpoint.Kind = target.kind == .beforeRevert ? .turnStart : .beforeRevert
            let undo = try saveCheckpoint(
                repoRoot: repoRoot, prefix: prefix, workspaceId: workspaceId, existing: existing,
                tree: current, kind: saveKind, parent: projectedCommit, paired: true
            ).get()

            var applied: [TreeChange] = []
            var lateConflicts: [String] = []
            var failures: [String] = []
            // Attribute files go last: replacing one earlier would change how the remaining files are hashed.
            let isAttributesFile: (TreeChange) -> Bool = { $0.path == ".gitattributes" || $0.path.hasSuffix("/.gitattributes") }
            let applyOrder = changes.filter { !isAttributesFile($0) } + changes.filter(isAttributesFile)
            for change in applyOrder.filter(\.deletesPath) + applyOrder.filter({ !$0.deletesPath }) {
                let staged = change.deletesPath ? nil : stage + "/" + change.path
                switch replace(change, with: staged, repoRoot: repoRoot, beforeReplacing: beforeReplacing) {
                case .replaced: applied.append(change)
                case .conflict: lateConflicts.append(change.path)
                case .failed(let detail): failures.append(detail)
                }
            }
            if applied.count != changes.count {
                keepOnly(applied, in: undo, repoRoot: repoRoot)
            }
            if !lateConflicts.isEmpty {
                return .failure(.conflicts(lateConflicts.sorted()))
            }
            if !failures.isEmpty {
                return .failure(.commandFailed(failures.joined(separator: "; ")))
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
                ref: ref, commit: commit, tree: tree, kind: kind, expectedCommit: paired ? parent : nil, createdAt: Date()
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
            "--format=%(refname)%00%(objectname)%00%(tree)%00%(contents:subject)%00%(parent)%00%(committerdate:unix)",
            prefix,
        ]) else { return nil }
        return records.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 6, sequence(of: fields[0]) != nil else { return nil }
            let subject = fields[3]
            let paired = subject.hasSuffix(pairedSuffix)
            let kindName = paired ? String(subject.dropLast(pairedSuffix.count)) : subject
            let kind = ReviewCheckpoint.Kind(rawValue: String(kindName.dropFirst(subjectPrefix.count))) ?? .turnStart
            let expectedCommit = paired && !fields[4].isEmpty ? fields[4] : nil
            let createdAt = TimeInterval(fields[5]).map { Date(timeIntervalSince1970: $0) }
            return ReviewCheckpoint(
                ref: fields[0],
                commit: fields[1],
                tree: fields[2],
                kind: kind,
                expectedCommit: expectedCommit,
                createdAt: createdAt
            )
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
        let oldObject: String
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
                oldObject: String(header[2]), newObject: String(header[3])
            ))
        }
        return .success(changes)
    }

    private static func parentPaths(of path: String) -> [String] {
        path.indices.filter { path[$0] == "/" }.map { String(path[..<$0]) }
    }

    private static func changeTimestamp(_ change: TreeChange, repoRoot: String) -> Date? {
        var info = stat()
        guard lstat(repoRoot + "/" + change.path, &info) == 0 else { return nil }
        func date(_ timestamp: timespec) -> Date {
            Date(timeIntervalSince1970: Double(timestamp.tv_sec) + Double(timestamp.tv_nsec) / 1_000_000_000)
        }
        // ctime also catches replacement and mode changes that kept an old mtime.
        return max(date(info.st_mtimespec), date(info.st_ctimespec))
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

    /// Writes the new content of `changes` into a fresh hidden directory at the repo root, with the
    /// repo's checkout rules (modes, symlinks, smudge filters) and a throwaway index, so the real
    /// index stays as is. Staging inside the work tree keeps the final rename on one file system.
    private static func stageFiles(repoRoot: String, changes: [TreeChange]) -> Result<String, ReviewCheckpointError> {
        let stage = repoRoot + "/.programa-undo-\(UUID().uuidString)"
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("programa-checkpoint-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("entries")
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try Data(changes.map { "\($0.newMode) \($0.newObject)\t\($0.path)\0" }.joined().utf8).write(to: input)
            try FileManager.default.createDirectory(atPath: stage, withIntermediateDirectories: false)
        } catch {
            return .failure(.commandFailed("staging directory: \(error.localizedDescription)"))
        }
        let environment = ["GIT_INDEX_FILE": scratch.appendingPathComponent("index").path]
        let failed: (String, CanonicalSubprocessResult) -> Result<String, ReviewCheckpointError> = { command, result in
            try? FileManager.default.removeItem(atPath: stage)
            return .failure(.commandFailed(failureDetail(command, result)))
        }
        let update = run(repoRoot: repoRoot, ["update-index", "-z", "--index-info"], environment: environment, stdinPath: input.path)
        guard succeededOutput(update) != nil else { return failed("update-index", update) }
        let checkout = run(
            repoRoot: repoRoot, ["checkout-index", "-a", "--prefix=\(stage)/"], environment: environment, timeout: treeTimeout
        )
        guard succeededOutput(checkout) != nil else { return failed("checkout-index", checkout) }
        return .success(stage)
    }

    private enum Replacement {
        case replaced
        case conflict
        case failed(String)
    }

    /// Puts `staged` (nil for a deletion) at the change's path without ever writing over content
    /// the snapshot does not hold. The file there is renamed aside and checked against the snapshot
    /// first: a save that landed before the move fails the check and is moved back, and one that
    /// lands after it is kept, because the final rename refuses to replace an existing file.
    private static func replace(
        _ change: TreeChange, with staged: String?, repoRoot: String, beforeReplacing: (String) -> Void
    ) -> Replacement {
        let path = repoRoot + "/" + change.path
        let directory = (path as NSString).deletingLastPathComponent
        for parent in parentPaths(of: change.path) {
            var info = stat()
            if lstat(repoRoot + "/" + parent, &info) != 0 {
                guard errno == ENOENT, change.oldMode == "000000" else { return .conflict }
                break
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { return .conflict }
        }
        var displaced: String?
        if change.oldMode != "000000" {
            let aside = directory + "/.programa-displaced-\(UUID().uuidString)"
            guard renamex_np(path, aside, UInt32(RENAME_EXCL)) == 0 else { return .conflict }
            guard matchesSnapshot(change, at: aside, repoRoot: repoRoot) else {
                guard renamex_np(aside, path, UInt32(RENAME_EXCL)) == 0 else {
                    return .failed("\(change.path) changed during the revert and was kept as \(aside)")
                }
                return .conflict
            }
            displaced = aside
        } else if (try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)) == nil {
            return .conflict
        }
        beforeReplacing(change.path)
        let placed: Bool
        if let staged {
            placed = renamex_np(staged, path, UInt32(RENAME_EXCL)) == 0
        } else {
            var info = stat()
            placed = lstat(path, &info) != 0 && errno == ENOENT
        }
        // The displaced file matched the snapshot, which the pre-revert checkpoint holds.
        if let displaced { _ = unlink(displaced) }
        guard placed else { return .conflict }
        if staged == nil { removeEmptyParents(of: path, repoRoot: repoRoot) }
        return .replaced
    }

    /// Whether `file` (the change's path, moved aside) still holds the snapshot's content.
    private static func matchesSnapshot(_ change: TreeChange, at file: String, repoRoot: String) -> Bool {
        var before = stat()
        guard lstat(file, &before) == 0 else { return false }
        let object: String?
        switch before.st_mode & S_IFMT {
        case S_IFREG where change.oldMode.hasPrefix("100"):
            object = output(repoRoot: repoRoot, ["hash-object", "--path=\(change.path)", "--", file])?
                .trimmingCharacters(in: .newlines)
        case S_IFLNK where change.oldMode == "120000":
            guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: file) else { return false }
            var blob = Data("blob \(destination.utf8.count)\0".utf8)
            blob.append(contentsOf: destination.utf8)
            if change.oldObject.count == 64 {
                object = SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
            } else {
                object = Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
            }
        default:
            return false
        }
        // Reject a write that was still in progress while the hash was being computed.
        var after = stat()
        return object == change.oldObject && lstat(file, &after) == 0
            && before.st_dev == after.st_dev && before.st_ino == after.st_ino
            && before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec
            && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
    }

    /// Rewrites the pre-revert checkpoint so undoing it covers only the paths the revert changed,
    /// or drops it when none changed. If that fails it keeps every path, and undoing a skipped one
    /// reports a conflict rather than overwriting anything.
    private static func keepOnly(_ applied: [TreeChange], in undo: ReviewCheckpoint, repoRoot: String) {
        guard !applied.isEmpty else {
            _ = run(repoRoot: repoRoot, ["update-ref", "-d", undo.ref, undo.commit])
            return
        }
        guard let baseline = try? projectedTree(repoRoot: repoRoot, current: undo.tree, changes: applied).get(),
              let base = try? makeCommit(repoRoot: repoRoot, tree: baseline, subject: baselineSubject).get(),
              let commit = try? makeCommit(
                repoRoot: repoRoot, tree: undo.tree, subject: subjectPrefix + undo.kind.rawValue + pairedSuffix, parent: base
              ).get() else { return }
        _ = run(repoRoot: repoRoot, ["update-ref", undo.ref, commit, undo.commit])
    }

    /// Removes the parent directories a deletion left empty, stopping at the repo root.
    /// Directories are never removed recursively.
    private static func removeEmptyParents(of fullPath: String, repoRoot: String) {
        var parent = (fullPath as NSString).deletingLastPathComponent
        while parent.count > repoRoot.count, parent.hasPrefix(repoRoot + "/"), rmdir(parent) == 0 {
            parent = (parent as NSString).deletingLastPathComponent
        }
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
