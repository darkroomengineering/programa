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
/// directory are skipped, never followed.
enum WorktreeIgnoredFileCopier {
    struct Problem: Equatable, Sendable {
        let path: String
        let reason: String
    }

    struct Report: Equatable, Sendable {
        /// Files written into the worktree.
        var copiedFileCount = 0
        /// Listed entries that produced at least one copied file.
        var copiedEntries: [String] = []
        /// Files left alone because the worktree already had something at that path.
        var skippedExistingCount = 0
        /// Listed entries that do not exist in the source checkout.
        var missing: [String] = []
        /// Listed entries (or files below them) that were refused or could not be copied.
        var problems: [Problem] = []

        var isEmpty: Bool {
            copiedFileCount == 0 && skippedExistingCount == 0 && missing.isEmpty && problems.isEmpty
        }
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
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return .failure(.invalidCharacter)
        }
        guard !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~"), !trimmed.hasPrefix("\\") else {
            return .failure(.absolute)
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        guard !components.isEmpty else { return .failure(.empty) }
        guard !components.contains("..") else { return .failure(.parentTraversal) }
        guard !components.contains(where: { $0.lowercased() == ".git" }) else { return .failure(.insideGit) }
        return .success(components.joined(separator: "/"))
    }

    /// `isIgnored` is asked, with the worktree-relative path, before each file is written. A file
    /// the new worktree's branch does not ignore is left out, since it would show up as an
    /// untracked file that `git add -A` stages.
    static func copy(
        entries: [String],
        sourceRoot: String,
        destinationRoot: String,
        isIgnored: ((String) -> Bool)? = nil
    ) -> Report {
        var report = Report()
        guard let realSource = realPath(sourceRoot), let realDestination = realPath(destinationRoot) else {
            for entry in entries {
                report.problems.append(Problem(path: entry, reason: "the source or destination folder is missing"))
            }
            return report
        }
        var seen = Set<String>()
        for entry in entries {
            switch normalizedRelativePath(entry) {
            case .failure(let error):
                report.problems.append(Problem(path: entry, reason: error.message))
            case .success(let relative):
                guard seen.insert(relative).inserted else { continue }
                let before = report.copiedFileCount
                copyListedEntry(relative, realSource: realSource, realDestination: realDestination, isIgnored: isIgnored, report: &report)
                if report.copiedFileCount > before { report.copiedEntries.append(relative) }
            }
        }
        return report
    }

    // MARK: - Walking

    private static func copyListedEntry(
        _ relative: String,
        realSource: String,
        realDestination: String,
        isIgnored: ((String) -> Bool)?,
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
        copyResolved(
            sourcePath: resolved,
            relative: relative,
            realDestination: realDestination,
            isIgnored: isIgnored,
            report: &report
        )
    }

    private static func copyResolved(
        sourcePath: String,
        relative: String,
        realDestination: String,
        isIgnored: ((String) -> Bool)?,
        report: inout Report
    ) {
        var info = stat()
        guard stat(sourcePath, &info) == 0 else {
            report.missing.append(relative)
            return
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            copyFile(sourcePath: sourcePath, relative: relative, realDestination: realDestination, isIgnored: isIgnored, report: &report)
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
                var childInfo = stat()
                guard lstat(childSource, &childInfo) == 0 else { continue }
                if childInfo.st_mode & S_IFMT == S_IFLNK {
                    report.problems.append(Problem(path: childRelative, reason: "symlinks inside a folder are skipped"))
                    continue
                }
                copyResolved(
                    sourcePath: childSource,
                    relative: childRelative,
                    realDestination: realDestination,
                    isIgnored: isIgnored,
                    report: &report
                )
            }
        default:
            report.problems.append(Problem(path: relative, reason: "not a regular file or folder"))
        }
    }

    private static func copyFile(
        sourcePath: String,
        relative: String,
        realDestination: String,
        isIgnored: ((String) -> Bool)?,
        report: inout Report
    ) {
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
                    return
                }
            } else if mkdir(directory, 0o755) != 0 && errno != EEXIST {
                report.problems.append(Problem(path: relative, reason: String(cString: strerror(errno))))
                return
            }
        }
        let parent = (destination as NSString).deletingLastPathComponent
        guard let realParent = realPath(parent), isInside(realParent, root: realDestination) else {
            report.problems.append(Problem(path: relative, reason: "the destination resolves outside the worktree"))
            return
        }
        var existing = stat()
        if lstat(destination, &existing) == 0 {
            report.skippedExistingCount += 1
            return
        }
        if let isIgnored, !isIgnored(relative) {
            report.problems.append(Problem(path: relative, reason: "the new worktree's branch does not git-ignore it"))
            return
        }
        do {
            // copyItem fails when the destination appeared in the meantime, so a file created
            // between the check above and this call is never replaced.
            try FileManager.default.copyItem(atPath: sourcePath, toPath: destination)
            report.copiedFileCount += 1
        } catch let error as NSError where error.code == NSFileWriteFileExistsError {
            report.skippedExistingCount += 1
        } catch {
            report.problems.append(Problem(path: relative, reason: error.localizedDescription))
        }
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
