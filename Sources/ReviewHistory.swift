import Foundation

nonisolated struct ReviewHistory: Decodable, Sendable {
    enum Family: String, Decodable, CaseIterable, Sendable {
        case claude, codex, gemini

        var label: String {
            switch self {
            case .claude: String(localized: "review.history.claude", defaultValue: "Claude")
            case .codex: String(localized: "review.history.codex", defaultValue: "Codex")
            case .gemini: String(localized: "review.history.gemini", defaultValue: "Gemini")
            }
        }
    }

    enum Status: String, Decodable, Sendable {
        case open, confirmed, disputed, conflicted, refuted, superseded
        case claimed = "fix-claimed"
        case verified = "fix-verified"
        case expired = "stale-clearance"

        var label: String {
            switch self {
            case .open: String(localized: "review.history.open", defaultValue: "Open")
            case .confirmed: String(localized: "review.history.confirmed", defaultValue: "Confirmed")
            case .disputed: String(localized: "review.history.disputed", defaultValue: "Disputed")
            case .conflicted: String(localized: "review.history.conflicted", defaultValue: "Reviewers disagree")
            case .claimed: String(localized: "review.history.claimed", defaultValue: "Fix awaiting verification")
            case .refuted: String(localized: "review.history.refuted", defaultValue: "Refuted")
            case .superseded: String(localized: "review.history.superseded", defaultValue: "Replaced by another finding")
            case .verified: String(localized: "review.history.verified", defaultValue: "Fix independently verified")
            case .expired: String(localized: "review.history.expired", defaultValue: "Previous decision is stale")
            }
        }
    }

    struct Finding: Decodable, Identifiable, Sendable {
        let id: String
        let status: Status
        let blocking: Bool
        let regression: Bool
        let line: Int
        let moves: Int
        let lastRevision: String
        let events: Int

        var label: String {
            var parts = [status.label, "#\(id.prefix(8))", "\(String(localized: "review.history.line", defaultValue: "Line")) \(line)"]
            if blocking { parts.insert(String(localized: "review.history.blocker", defaultValue: "Blocks review"), at: 0) }
            if regression { parts.append(String(localized: "review.history.regression", defaultValue: "Reopened")) }
            if moves > 0 { parts.append(String(localized: "review.history.moved", defaultValue: "Moved")) }
            return parts.joined(separator: " · ")
        }
    }

    struct Event: Decodable, Sendable {
        let kind: String
        let family: Family
        let revision: String
        let diffDigest: String
        let at: String
        let path: String?
        let line: Int?
        let sourceRevision: String?
        let verdict: Status?
        let reason: String?
        let supersededBy: String?
        let refs: [String]

        var label: String {
            switch kind {
            case "observed": String(localized: "review.history.observed", defaultValue: "Reported")
            case "fix-claimed": Status.claimed.label
            case "fix-verified": Status.verified.label
            default: verdict?.label ?? String(localized: "review.history.unavailable", defaultValue: "History unavailable. Check that Engine is installed and the repository allows local review history.")
            }
        }
    }

    struct Detail: Decodable, Sendable {
        let version: Int
        let project: String
        let revision: String
        let diffDigest: String
        let id: String
        let status: Status
        let blocking: Bool
        let history: [Event]
        let truncated: Int
    }

    let version: Int
    let project: String
    let revision: String
    let diffDigest: String
    let integrity: String
    let generatedAt: String
    let findings: [Finding]
    let truncated: Int

    static func digest(_ s: String, length: Int = 64) -> Bool {
        s.utf8.count == length && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func commit(_ value: String) -> Bool {
        digest(value, length: 40) || digest(value)
    }

    static func safePath(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 && !value.contains("\\") && !value.contains(":") &&
        value.rangeOfCharacter(from: .controlCharacters) == nil &&
        value.components(separatedBy: "/").allSatisfy { !["", ".", "..", ".git"].contains($0.lowercased()) }
    }

    var valid: Bool {
        version == 1 && integrity == "ok" && Self.digest(project) && Self.digest(diffDigest) &&
        Self.commit(revision) && truncated >= 0 && findings.count <= 200 &&
        Set(findings.map(\.id)).count == findings.count &&
        findings.allSatisfy { Self.digest($0.id) && $0.events > 0 && $0.line > 0 && Self.commit($0.lastRevision) }
    }

    func accepts(_ detail: Detail, for finding: Finding) -> Bool {
        guard valid, detail.version == version, detail.project == project, detail.revision == revision,
              detail.diffDigest == diffDigest, detail.id == finding.id, detail.status == finding.status,
              detail.blocking == finding.blocking, !detail.history.isEmpty, detail.history.count <= 50,
              detail.truncated == finding.events - detail.history.count, detail.truncated >= 0,
              detail.history.last?.revision == finding.lastRevision else { return false }
        return detail.history.allSatisfy { event in
            guard Self.commit(event.revision), Self.digest(event.diffDigest), event.refs.count <= 8,
                  event.refs.allSatisfy({ $0.count <= 256 }), (event.reason?.count ?? 0) <= 512,
                  event.supersededBy.map({ Self.digest($0) }) ?? true else { return false }
            switch event.kind {
            case "observed":
                return event.path.map(Self.safePath) == true && (event.line ?? 0) > 0 && event.verdict == nil &&
                    (event.sourceRevision == nil || event.sourceRevision == event.revision)
            case "verdict":
                return event.path == nil && [.confirmed, .refuted, .superseded, .disputed].contains(event.verdict)
            case "fix-claimed", "fix-verified": return event.path == nil && event.verdict == nil
            default: return false
            }
        }
    }
}

nonisolated struct ReviewHistoryReader: Sendable {
    let root: String
    let base: String?
    let author: ReviewHistory.Family

    private func query<T: Decodable>(_ type: T.Type, detail: String? = nil) -> T? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var roots = [".claude", ".codex/darkroom/source", ".gemini/config/plugins/darkroom"]
            .map { "\(home)/\($0)/src" }
        var buns = ["\(home)/.bun/bin/bun", "/opt/homebrew/bin/bun", "/usr/local/bin/bun"]
#if DEBUG
        // XCUITest walkthroughs install a synthetic Engine (`src/` plus `bin/bun`) in a temporary
        // directory so the real subprocess path runs without the user's Engine or network.
        let env = ProcessInfo.processInfo.environment
        if env["PROGRAMA_UI_TEST_MODE"] == "1", let fixture = env["PROGRAMA_UI_TEST_ENGINE_ROOT"], fixture.hasPrefix("/") {
            roots = ["\(fixture)/src"]
            buns = ["\(fixture)/bin/bun"]
        }
#endif
        guard let source = roots.first(where: {
            FileManager.default.fileExists(atPath: "\($0)/scripts/independent-review.ts") &&
            FileManager.default.fileExists(atPath: "\($0)/bunfig.toml")
        }), let bun = buns.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
            let safeGit = CanonicalSubprocessRunner.automaticGitEnvironment(directory: root) else { return nil }
        var args = ["-i", "HOME=\(home)", "PATH=/usr/bin:/bin", "GIT_NO_LAZY_FETCH=1", "GIT_NO_REPLACE_OBJECTS=1"]
        args += safeGit.map { "\($0.key)=\($0.value)" }
        args += [bun, "--no-install", "--no-env-file", "--config=\(source)/bunfig.toml",
                 "\(source)/scripts/independent-review.ts", "findings", "--author", author.rawValue]
        if let detail {
            guard ReviewHistory.digest(detail) else { return nil }
            args += ["--detail", detail]
        }
        if let base {
            guard !base.isEmpty, !base.hasPrefix("-"), base.utf8.count <= 256 else { return nil }
            args += ["--base", base]
        }
        let result = CanonicalSubprocessRunner.run(
            executable: "/usr/bin/env", arguments: args, currentDirectory: root, timeout: 8,
            stdoutLimit: 512 * 1024, stderrLimit: 8192, stdinPath: "/dev/null"
        )
        guard result.exitStatus == 0 || (detail == nil && result.exitStatus == 1),
              let text = result.stdout else { return nil }
        return try? JSONDecoder().decode(type, from: Data(text.utf8))
    }

    func summary() -> ReviewHistory? {
        guard let result = query(ReviewHistory.self), result.valid else { return nil }
        return result
    }

    func detail(_ finding: ReviewHistory.Finding, in summary: ReviewHistory) -> ReviewHistory.Detail? {
        guard let result = query(ReviewHistory.Detail.self, detail: finding.id),
              summary.accepts(result, for: finding) else { return nil }
        return result
    }

    // Resolve a literal tree entry, never the worktree path. Symlinks and submodules have other modes.
    func source(_ event: ReviewHistory.Event, in detail: ReviewHistory.Detail) -> String? {
        guard event.kind == "observed", let path = event.path, let line = event.line, line > 0,
              event.sourceRevision == event.revision, event.revision == detail.revision,
              event.diffDigest == detail.diffDigest,
              ReviewHistory.commit(event.revision), ReviewHistory.safePath(path) else { return nil }
        func git(_ args: [String]) -> String? {
            let result = CanonicalSubprocessRunner.runAutomaticGit(
                arguments: args, currentDirectory: root, timeout: 4, stdoutLimit: 400_000,
                stderrLimit: 4096, environmentOverrides: ["GIT_NO_LAZY_FETCH": "1", "GIT_NO_REPLACE_OBJECTS": "1"]
            )
            return result.exitStatus == 0 ? result.stdout : nil
        }
        guard git(["cat-file", "-t", event.revision])?.trimmingCharacters(in: .whitespacesAndNewlines) == "commit",
              let entry = git(["ls-tree", "--full-tree", "-z", event.revision, "--", ":(literal)\(path)"]),
              let tab = entry.firstIndex(of: "\t"), String(entry[entry.index(after: tab)...]) == path + "\0" else { return nil }
        let fields = entry[..<tab].split(separator: " ")
        guard fields.count == 3, fields[0] == "100644" || fields[0] == "100755", fields[1] == "blob",
              ReviewHistory.commit(String(fields[2])), let text = git(["cat-file", "blob", String(fields[2])]),
              !text.contains("\0") else { return nil }
        let lines = text.components(separatedBy: "\n")
        guard line <= lines.count else { return nil }
        return (max(1, line - 3)...min(lines.count, line + 3)).map { i in
            "\(i == line ? "›" : " ") \(i)  \(lines[i - 1].prefix(300))"
        }.joined(separator: "\n")
    }
}
