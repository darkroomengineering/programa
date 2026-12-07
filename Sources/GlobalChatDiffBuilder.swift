import CryptoKit
import Foundation

/// Turns the Review panel's diff of a terminal's repository into the capped, read-only form the phone shows.
enum GlobalChatDiffBuilder {
    static let maximumFiles = 40
    static let maximumLineBytes = 300
    static let maximumFileBytes = 16 * 1024
    static let maximumTotalBytes = 120 * 1024
    /// The encoded diff stays under this, with room in the 256 KB response for JSON escaping.
    static let maximumEncodedBytes = 200 * 1024

    nonisolated static func build(
        workspaceID: UUID, surfaceID: UUID, snapshot: ReviewDiffSnapshot
    ) -> GlobalChatDiff {
        var diff = GlobalChatDiff(workspaceID: workspaceID, surfaceID: surfaceID, files: [], omittedFiles: 0, note: nil)
        if let error = snapshot.error {
            diff.note = error == .notGitRepository ? .notRepository : .failed
            return diff
        }
        var total = 0
        for (index, file) in snapshot.files.enumerated() {
            guard index < maximumFiles, total < maximumTotalBytes else {
                diff.omittedFiles = snapshot.files.count - index
                break
            }
            let converted = convert(file, budget: min(maximumFileBytes, maximumTotalBytes - total))
            total += converted.bytes
            diff.files.append(converted.file)
        }
        return fit(diff)
    }

    /// Drops hunks from the last files until the encoded diff fits, so a frame of control characters or
    /// multi-byte text never reaches the response cap and turns into an error on the phone.
    nonisolated private static func fit(_ diff: GlobalChatDiff) -> GlobalChatDiff {
        var result = diff
        while let size = try? JSONEncoder().encode(result).count, size > maximumEncodedBytes {
            guard let index = result.files.lastIndex(where: { !$0.hunks.isEmpty }) else { break }
            result.files[index].hunks = []
            result.files[index].skip = .truncated
        }
        return result
    }

    nonisolated private static func convert(_ file: ReviewFileDiff, budget: Int) -> (file: GlobalChatDiff.File, bytes: Int) {
        var additions = 0
        var deletions = 0
        var hunks: [GlobalChatDiff.Hunk] = []
        var bytes = 0
        var skip: GlobalChatDiff.Skip?
        switch file.notDiffableReason {
        case .binary?: skip = .binary
        case .tooLarge?: skip = .tooLarge
        case .newUntrackedFile?: skip = .untracked
        case nil: break
        }
        for hunk in file.hunks where skip == nil || skip == .truncated {
            var lines: [String] = []
            for line in hunk.lines {
                switch line.kind {
                case .addition: additions += 1
                case .deletion: deletions += 1
                case .context: break
                }
                guard skip == nil else { continue }
                let prefix = switch line.kind {
                case .addition: "+"
                case .deletion: "-"
                case .context: " "
                }
                let text = prefix + GlobalWorkspaceAccess.revealed(line.text, limit: maximumLineBytes)
                if bytes + text.utf8.count > budget {
                    skip = .truncated
                    continue
                }
                bytes += text.utf8.count
                lines.append(text)
            }
            if !lines.isEmpty {
                hunks.append(.init(header: GlobalWorkspaceAccess.revealed(hunk.header, limit: maximumLineBytes), lines: lines))
            }
        }
        let status = GlobalChatDiff.Status(rawValue: file.status.rawValue) ?? .modified
        let path = GlobalWorkspaceAccess.revealed(file.displayPath, limit: 1024)
        let old = file.oldPath.map { GlobalWorkspaceAccess.revealed($0, limit: 1024) }
        return (
            .init(
                path: path, oldPath: old, status: status, additions: additions, deletions: deletions, hunks: hunks, skip: skip,
                revision: revision(of: file)
            ),
            bytes
        )
    }

    /// A digest of the file's whole change, capped lines included, so a revert can tell the file changed again.
    nonisolated static func revision(of file: ReviewFileDiff) -> String {
        var hasher = SHA256()
        func add(_ text: String) {
            hasher.update(data: Data(text.utf8))
            hasher.update(data: Data([0]))
        }
        add(file.status.rawValue)
        add(file.oldPath ?? "")
        add(file.newPath ?? "")
        for hunk in file.hunks {
            add(hunk.header)
            for line in hunk.lines {
                add("\(line.kind)")
                add(line.text)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
