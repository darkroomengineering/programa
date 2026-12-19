import Foundation
import Darwin

/// Copies the paths a repository lists in `worktreeSetup.copyIgnored` from its main checkout into
/// a new worktree, so ignored files such as `.env` exist before an agent starts.
///
/// Every listed path is untrusted text. A path is copied only when
///  - it is relative, has no `..` component and does not enter `.git`;
///  - its real location (symlinks resolved) is inside the real source root;
///  - its destination, and every directory created on the way, stays inside the real
///    destination root, which a tracked symlink in the new worktree could otherwise redirect.
/// Nothing in the destination is ever overwritten. Symlinks found while walking a listed
/// directory are skipped, never followed. The destination checks are path-based; see the
/// `SHORTCUT:` in `copyFile` for the race they leave open.
enum WorktreeIgnoredFileCopier {
    struct Problem: Equatable, Sendable {
        let path: String
        let reason: String
    }

    struct Report: Equatable, Sendable {
        /// Worktree-relative paths of the files written into the worktree.
        var copiedPaths: [String] = []
        /// Listed entries that produced at least one copied file.
        var copiedEntries: [String] = []
        /// Files left alone because the worktree already had something at that path.
        var skippedExistingCount = 0
        /// Listed entries that do not exist in the source checkout.
        var missing: [String] = []
        /// Listed entries (or files below them) that were refused or could not be copied.
        var problems: [Problem] = []
        /// Set when the listed entries exceed `Limits`; nothing is copied then.
        var limitExceeded: String?
        /// Set when git could not say which files it ignores; nothing is copied then. Kept apart
        /// from "git ignores none of them", which leaves each file out with a problem.
        var ignoreCheckFailed = false

        var copiedFileCount: Int { copiedPaths.count }

        var isEmpty: Bool {
            copiedPaths.isEmpty && skippedExistingCount == 0 && missing.isEmpty && problems.isEmpty
                && limitExceeded == nil && !ignoreCheckFailed
        }
    }

    struct Limits: Sendable {
        var files = 10_000
        var bytes: Int64 = 1 << 30
    }

    enum PathError: Error, Equatable {
        case empty
        case absolute
        case parentTraversal
        case insideGit
        case invalidCharacter

        var message: String {
            switch self {
            case .empty: "the path is empty"
            case .absolute: "the path must be relative to the repository"
            case .parentTraversal: "the path must not contain \"..\""
            case .insideGit: "the path must not be inside .git"
            case .invalidCharacter: "the path contains a control character"
            }
        }
    }

    /// The listed path as clean `a/b/c` components, or the reason it is refused.
    static func normalizedRelativePath(_ raw: String) -> Result<String, PathError> {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard !containsControlCharacter(trimmed) else { return .failure(.invalidCharacter) }
        guard !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~"), !trimmed.hasPrefix("\\") else {
            return .failure(.absolute)
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        guard !components.isEmpty else { return .failure(.empty) }
        guard !components.contains("..") else { return .failure(.parentTraversal) }
        guard !components.contains(where: { $0.lowercased() == ".git" }) else { return .failure(.insideGit) }
        return .success(components.joined(separator: "/"))
    }

    /// Collects every file first, refuses the whole copy past `limits`, drops files whose
    /// destination is unsafe or already taken, asks `ignoredPaths` once with the remaining
    /// worktree-relative paths, then copies. A file the new worktree's branch does not ignore is
    /// left out, since it would show up as an untracked file that `git add -A` stages.
    /// `ignoredPaths` returning nil (git could not answer) sets `ignoreCheckFailed` and copies
    /// nothing.
    static func copy(
        entries: [String],
        sourceRoot: String,
        destinationRoot: String,
        limits: Limits = Limits(),
        ignoredPaths: (([String]) -> GitWorktreeManager.IgnoreCheck?)? = nil
    ) -> Report {
        var report = Report()
        guard let realSource = realPath(sourceRoot), let realDestination = realPath(destinationRoot) else {
            for entry in entries {
                report.problems.append(Problem(path: entry, reason: "the source or destination folder is missing"))
            }
            return report
        }
        var walk = Walk(limits: limits)
        var seen = Set<String>()
        for entry in entries {
            switch normalizedRelativePath(entry) {
            case .failure(let error):
                report.problems.append(Problem(path: entry, reason: error.message))
            case .success(let relative):
                guard seen.insert(relative).inserted else { continue }
                collectListedEntry(relative, realSource: realSource, walk: &walk, report: &report)
            }
            if walk.overLimit { break }
        }
        if walk.overLimit {
            report.limitExceeded = "the listed files exceed \(limits.files) files or \(ByteCountFormatter.string(fromByteCount: limits.bytes, countStyle: .file)), so nothing was copied"
            return report
        }

        // Unsafe destinations go first: git refuses a whole check-ignore batch that holds a path
        // through a symlink, which would fail every other file with it.
        var candidates: [Walk.File] = []
        for file in walk.files {
            switch checkDestination(relative: file.relative, realDestination: realDestination) {
            case .clear: candidates.append(file)
            case .exists: report.skippedExistingCount += 1
            case .refused(let reason): report.problems.append(Problem(path: file.relative, reason: reason))
            }
        }
        if let ignoredPaths, !candidates.isEmpty {
            guard let check = ignoredPaths(candidates.map(\.relative)) else {
                report.ignoreCheckFailed = true
                return report
            }
            candidates.removeAll { file in
                if check.insideSubmodule.contains(file.relative) {
                    report.problems.append(Problem(path: file.relative, reason: "the path is inside a submodule"))
                    return true
                }
                guard !check.ignored.contains(file.relative) else { return false }
                report.problems.append(Problem(path: file.relative, reason: "the new worktree's branch does not git-ignore it"))
                return true
            }
        }
        var entriesWithCopies = Set<String>()
        for file in candidates {
            if copyFile(sourcePath: file.source, relative: file.relative, realDestination: realDestination, report: &report) {
                entriesWithCopies.insert(file.entry)
            }
        }
        report.copiedEntries = walk.entryOrder.filter { entriesWithCopies.contains($0) }
        return report
    }

    // MARK: - Walking

    private struct Walk {
        struct File {
            let source: String
            let relative: String
            /// The listed entry this file came from.
            let entry: String
        }

        let limits: Limits
        var files: [File] = []
        var entryOrder: [String] = []
        var bytes: Int64 = 0
        var overLimit = false

        mutating func add(_ file: File, size: Int64) {
            files.append(file)
            bytes += size
            overLimit = files.count > limits.files || bytes > limits.bytes
        }
    }

    private static func collectListedEntry(
        _ relative: String,
        realSource: String,
        walk: inout Walk,
        report: inout Report
    ) {
        let listed = realSource + "/" + relative
        var info = stat()
        guard lstat(listed, &info) == 0 else {
            report.missing.append(relative)
            return
        }
        // A listed symlink is followed once, and only when it lands inside the repository.
        guard let resolved = realPath(listed) else {
            report.missing.append(relative)
            return
        }
        guard isInside(resolved, root: realSource), !isInsideGitDirectory(resolved, root: realSource) else {
            report.problems.append(Problem(path: relative, reason: "the path resolves outside the repository"))
            return
        }
        walk.entryOrder.append(relative)
        collectResolved(sourcePath: resolved, relative: relative, entry: relative, walk: &walk, report: &report)
    }

    private static func collectResolved(
        sourcePath: String,
        relative: String,
        entry: String,
        walk: inout Walk,
        report: inout Report
    ) {
        guard !walk.overLimit else { return }
        var info = stat()
        guard stat(sourcePath, &info) == 0 else {
            report.missing.append(relative)
            return
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            walk.add(Walk.File(source: sourcePath, relative: relative, entry: entry), size: Int64(info.st_size))
        case S_IFDIR:
            let children: [String]
            do {
                children = try FileManager.default.contentsOfDirectory(atPath: sourcePath).sorted()
            } catch {
                report.problems.append(Problem(path: relative, reason: error.localizedDescription))
                return
            }
            for child in children where child.lowercased() != ".git" {
                let childSource = sourcePath + "/" + child
                let childRelative = relative + "/" + child
                // A name with a newline would forge lines in `info/exclude` and the dialog.
                guard !containsControlCharacter(child) else {
                    report.problems.append(Problem(path: relative, reason: PathError.invalidCharacter.message))
                    continue
                }
                var childInfo = stat()
                guard lstat(childSource, &childInfo) == 0 else { continue }
                if childInfo.st_mode & S_IFMT == S_IFLNK {
                    report.problems.append(Problem(path: childRelative, reason: "symlinks inside a folder are skipped"))
                    continue
                }
                collectResolved(sourcePath: childSource, relative: childRelative, entry: entry, walk: &walk, report: &report)
            }
        default:
            report.problems.append(Problem(path: relative, reason: "not a regular file or folder"))
        }
    }

    private enum DestinationCheck {
        case clear
        case exists
        case refused(String)
    }

    /// Checks a destination without creating anything: every folder on the way that already
    /// exists must be a real folder, and the file itself must not exist yet.
    private static func checkDestination(relative: String, realDestination: String) -> DestinationCheck {
        var directory = realDestination
        for component in relative.split(separator: "/").dropLast() {
            directory += "/" + component
            var info = stat()
            guard lstat(directory, &info) == 0 else { return .clear }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                return .refused(info.st_mode & S_IFMT == S_IFLNK
                    ? "the worktree has a symlink at \(directory.dropFirst(realDestination.count + 1))"
                    : "the worktree has a file where a folder is needed")
            }
        }
        var existing = stat()
        return lstat(realDestination + "/" + relative, &existing) == 0 ? .exists : .clear
    }

    /// Copies one file. True when it was written.
    private static func copyFile(
        sourcePath: String,
        relative: String,
        realDestination: String,
        report: inout Report
    ) -> Bool {
        let destination = realDestination + "/" + relative
        let parentComponents = relative.split(separator: "/").dropLast()
        var directory = realDestination
        for component in parentComponents {
            directory += "/" + component
            var info = stat()
            if lstat(directory, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR else {
                    let reason = info.st_mode & S_IFMT == S_IFLNK
                        ? "the worktree has a symlink at \(directory.dropFirst(realDestination.count + 1))"
                        : "the worktree has a file where a folder is needed"
                    report.problems.append(Problem(path: relative, reason: reason))
                    return false
                }
            } else if mkdir(directory, 0o755) != 0 && errno != EEXIST {
                report.problems.append(Problem(path: relative, reason: String(cString: strerror(errno))))
                return false
            }
        }
        // SHORTCUT: path-based checks, then a path-based copy. ceiling: a process that swaps a
        // checked folder for a symlink between the realpath below and copyItem can redirect the
        // write. upgrade: walk with openat(O_NOFOLLOW | O_DIRECTORY) from the destination root
        // and create the file with openat(O_CREAT | O_EXCL | O_NOFOLLOW) when worktrees are
        // created in folders other users or untrusted processes can write.
        let parent = (destination as NSString).deletingLastPathComponent
        // A file at the top of the worktree has the root itself as its parent.
        guard let realParent = realPath(parent),
              realParent == realDestination || isInside(realParent, root: realDestination) else {
            report.problems.append(Problem(path: relative, reason: "the destination resolves outside the worktree"))
            return false
        }
        var existing = stat()
        if lstat(destination, &existing) == 0 {
            report.skippedExistingCount += 1
            return false
        }
        do {
            // copyItem fails when the destination appeared in the meantime, so a file created
            // between the check above and this call is never replaced.
            try FileManager.default.copyItem(atPath: sourcePath, toPath: destination)
            report.copiedPaths.append(relative)
            return true
        } catch let error as NSError where error.code == NSFileWriteFileExistsError {
            report.skippedExistingCount += 1
        } catch {
            report.problems.append(Problem(path: relative, reason: error.localizedDescription))
        }
        return false
    }

    private static func containsControlCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }
    }

    // MARK: - Paths

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func isInside(_ path: String, root: String) -> Bool {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix)
    }

    private static func isInsideGitDirectory(_ path: String, root: String) -> Bool {
        let git = (root.hasSuffix("/") ? root : root + "/") + ".git"
        return path == git || path.hasPrefix(git + "/")
    }
}
