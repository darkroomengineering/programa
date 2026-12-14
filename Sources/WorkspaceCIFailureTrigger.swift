import Foundation

// INC-2659: Event-driven CI failure & external route triggers feeding Workspace Attention.
//
// Core components are pure, deterministic, and Sendable so deduplication, log scrubbing/capping,
// `gh` response parsing, and safe-delivery refusal rules are unit-testable without AppKit or live
// subprocesses. `WorkspaceCIFailureTrigger` wires those primitives to Programa's PR metadata probe,
// `RouteEngine`, `TerminalNotificationStore`, and `CompanionWorkspaceService` without stealing focus.

// MARK: - Models

/// Structured CI failure payload ready for Workspace Attention and 1-tap delivery to an agent.
nonisolated struct CIFailurePacket: Equatable, Sendable {
    let workspaceID: UUID
    let surfaceID: UUID
    let prNumber: Int
    let headSHA: String
    let failingChecks: [String]
    let logExcerpt: String
    let promptText: String
}

/// A non-focus-stealing attention item produced by a CI failure or an event-route trigger.
nonisolated struct WorkspaceAttentionTriggerPayload: Equatable, Sendable, Identifiable {
    let id: UUID
    let workspaceID: UUID
    let surfaceID: UUID?
    let workspaceTitle: String
    let surfaceTitle: String?
    let title: String
    let summary: String
    let actionLabel: String?
    let promptText: String?
    let ciFailure: CIFailurePacket?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        workspaceID: UUID,
        surfaceID: UUID? = nil,
        workspaceTitle: String,
        surfaceTitle: String? = nil,
        title: String,
        summary: String,
        actionLabel: String? = nil,
        promptText: String? = nil,
        ciFailure: CIFailurePacket? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.surfaceID = surfaceID
        self.workspaceTitle = workspaceTitle
        self.surfaceTitle = surfaceTitle
        self.title = title
        self.summary = summary
        self.actionLabel = actionLabel
        self.promptText = promptText
        self.ciFailure = ciFailure
        self.createdAt = createdAt
    }
}

// MARK: - Deduplication

/// Deduplicates failing PR check observations per `(workspaceID, headSHA)`.
///
/// The same failing commit SHA triggers at most once per workspace until a new commit lands,
/// checks transition to passing, or the PR merges/closes/clears.
nonisolated struct CIFailureDeduplicator: Equatable, Sendable {
    enum Decision: Equatable, Sendable {
        case trigger(headSHA: String)
        case deduplicated
        case reset
        case ignore
    }

    private enum WorkspaceState: Equatable, Sendable {
        case triggered(headSHA: String)
    }

    static let maximumTrackedWorkspaces = 256

    private var states: [UUID: WorkspaceState] = [:]
    private var order: [UUID] = []

    func lastTriggeredSHA(for workspaceID: UUID) -> String? {
        guard case let .triggered(headSHA) = states[workspaceID] else { return nil }
        return headSHA
    }

    mutating func evaluate(
        workspaceID: UUID,
        status: SidebarPullRequestStatus,
        checks: SidebarPullRequestChecksStatus?,
        headSHA: String?
    ) -> Decision {
        guard status == .open else {
            return clear(workspaceID: workspaceID) ? .reset : .ignore
        }
        if checks == .pass {
            return clear(workspaceID: workspaceID) ? .reset : .ignore
        }

        let sha = Self.normalizedSHA(headSHA)
        switch checks {
        case .fail:
            guard let sha else { return .ignore }
            if case let .triggered(existing) = states[workspaceID], existing == sha {
                return .deduplicated
            }
            record(headSHA: sha, for: workspaceID)
            return .trigger(headSHA: sha)

        case .pending, nil:
            if case let .triggered(existing) = states[workspaceID], let sha, sha != existing {
                _ = clear(workspaceID: workspaceID)
                return .reset
            }
            return .ignore

        case .pass:
            return clear(workspaceID: workspaceID) ? .reset : .ignore
        }
    }

    @discardableResult
    mutating func reset(workspaceID: UUID) -> Bool {
        clear(workspaceID: workspaceID)
    }

    private mutating func record(headSHA: String, for workspaceID: UUID) {
        states[workspaceID] = .triggered(headSHA: headSHA)
        order.removeAll { $0 == workspaceID }
        order.append(workspaceID)
        while states.count > Self.maximumTrackedWorkspaces, let oldest = order.first {
            order.removeFirst()
            states.removeValue(forKey: oldest)
        }
    }

    private mutating func clear(workspaceID: UUID) -> Bool {
        guard states.removeValue(forKey: workspaceID) != nil else { return false }
        order.removeAll { $0 == workspaceID }
        return true
    }

    static func normalizedSHA(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (7...40).contains(trimmed.utf8.count),
              trimmed.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        return trimmed
    }
}

// MARK: - Log Extraction & Scrubbing

/// Extracts a bounded failure tail from CI logs while stripping ANSI escapes, hidden characters,
/// secrets, API tokens, URLs, and local/runner filesystem paths so sensitive data never leaks.
nonisolated enum CIFailureLogScrubber {
    static let maxLogExcerptBytes = 4 * 1024
    static let maxPromptBytes = 4 * 1024
    static let redactedPlaceholder = "[REDACTED]"

    private static let truncationPrefix = "…\n"
    private static let leadingWrappers = CharacterSet(charactersIn: "([{\"'`<")
    private static let trailingWrappers = CharacterSet(charactersIn: ")]}\"'`>,;:")

    private static let ansiEscapeRegex = try! NSRegularExpression(
        pattern: #"\u001B(?:\[[0-9;?]*[ -/]*[@-~]|\][^\u0007\u001B]*(?:\u0007|\u001B\\))"#
    )
    private static let pemBlockRegex = try! NSRegularExpression(
        pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#
    )
    private static let authHeaderRegex = try! NSRegularExpression(
        pattern: #"(?i)\b((?:authorization\s*[:=]\s*)?(?:bearer|basic|token)\s+)([A-Za-z0-9._~+/=-]{8,})"#
    )
    private static let keyValueSecretRegex = try! NSRegularExpression(
        pattern: #"(?i)("?[A-Za-z0-9_.-]*(?:api[_-]?key|access[_-]?key|secret|token|password|passwd|private[_-]?key|credential|cookie|session[_-]?id|signing[_-]?key)[A-Za-z0-9_.-]*"?\s*[:=]\s*["']?)([^\s"',;}\]]+)(["']?)"#
    )
    private static let knownSecretTokenRegex = try! NSRegularExpression(
        pattern: #"(?:\b(?:gh[pousr]_[A-Za-z0-9_]{12,}|github_pat_[A-Za-z0-9_]{16,}|sk-(?:ant-|proj-)?[A-Za-z0-9_-]{16,}|(?:pk|sk|rk)_(?:live|test)_[A-Za-z0-9]{12,}|(?:AKIA|ASIA)[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{20,}|npm_[A-Za-z0-9]{20,}|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,})\b)"#
    )
    private static let windowsPathRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z]:\\[^\s"'`<>|]+"#
    )

    /// Scrubs ANSI escapes, control/hidden characters, secrets, tokens, URLs, and paths from `raw`.
    static func scrub(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        text = replacingMatches(of: ansiEscapeRegex, in: text, with: "")
        text = stripControlAndHiddenCharacters(text)
        text = replacingMatches(of: pemBlockRegex, in: text, with: redactedPlaceholder)
        text = replacingMatches(of: authHeaderRegex, in: text, with: "$1\(redactedPlaceholder)")
        text = replacingMatches(of: keyValueSecretRegex, in: text, with: "$1\(redactedPlaceholder)$3")
        text = replacingMatches(of: knownSecretTokenRegex, in: text, with: redactedPlaceholder)
        text = replacingMatches(of: windowsPathRegex, in: text, with: redactedPlaceholder)

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            scrubWords(in: line)
        }
        return lines.joined(separator: "\n")
    }

    /// Extracts a scrubbed tail of `rawLog` capped strictly to `maxBytes` UTF-8 bytes.
    static func extractTail(_ rawLog: String, maxBytes: Int = maxLogExcerptBytes) -> String {
        let cap = max(0, maxBytes)
        guard cap > 0 else { return "" }
        let trimmedRaw = rawLog.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty else { return "" }

        // Bound pre-scrubbing input so very large CI logs stay fast while preserving plenty of tail.
        let workingLimit = max(cap * 16, 64 * 1024)
        let workingSlice = trimmedRaw.utf8.count > workingLimit
            ? utf8Suffix(trimmedRaw, maxBytes: workingLimit)
            : trimmedRaw
        let wasPreTruncated = trimmedRaw.utf8.count > workingLimit

        let scrubbed = scrub(workingSlice).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scrubbed.isEmpty else { return "" }

        if !wasPreTruncated && scrubbed.utf8.count <= cap {
            return scrubbed
        }

        let lines = scrubbed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let prefixBytes = truncationPrefix.utf8.count
        let budget = max(0, cap - prefixBytes)

        var collected: [String] = []
        var usedBytes = 0
        for line in lines.reversed() {
            let separatorBytes = collected.isEmpty ? 0 : 1
            let lineBytes = line.utf8.count
            if usedBytes + separatorBytes + lineBytes <= budget {
                collected.append(line)
                usedBytes += separatorBytes + lineBytes
            } else {
                break
            }
        }

        if !collected.isEmpty {
            let body = collected.reversed().joined(separator: "\n")
            let result = truncationPrefix + body
            return result.utf8.count <= cap ? result : utf8Suffix(result, maxBytes: cap)
        }

        // Single line exceeds the cap: keep the trailing UTF-8 scalars with an ellipsis prefix.
        let ellipsis = "…"
        let ellipsisBytes = ellipsis.utf8.count
        guard cap > ellipsisBytes else {
            return utf8Suffix(scrubbed, maxBytes: cap)
        }
        return ellipsis + utf8Suffix(scrubbed, maxBytes: cap - ellipsisBytes)
    }

    /// Builds a bounded, agent-safe prompt from failing checks and the scrubbed log excerpt.
    /// Guarantees `GlobalWorkspaceAccess.acceptsFollowUp(result)` and `result.utf8.count <= maxBytes`.
    static func buildPromptText(
        prNumber: Int,
        headSHA: String,
        failingChecks: [String],
        logExcerpt: String,
        maxBytes: Int = maxPromptBytes
    ) -> String {
        let cap = max(64, maxBytes)
        let shortSHA = String(headSHA.prefix(8))
        let sanitizedChecks = failingChecks
            .map { PhonePushText.summary(scrub($0), limit: 80) }
            .filter { !$0.isEmpty }
        let checksLine = sanitizedChecks.isEmpty
            ? "Failing checks: unknown"
            : "Failing checks: \(sanitizedChecks.prefix(12).joined(separator: ", "))"

        let header = "CI checks failed on PR #\(prNumber) (\(shortSHA)).\n\(checksLine)"
        let footer = "Please diagnose the CI failure and fix the root cause."

        let cleanExcerpt = scrub(logExcerpt).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanExcerpt.isEmpty {
            return utf8Prefix("\(header)\n\(footer)", maxBytes: cap)
        }

        let logHeader = "\n\nFailure log tail:\n"
        let logFooter = "\n\n\(footer)"
        let overhead = header.utf8.count + logHeader.utf8.count + logFooter.utf8.count
        guard overhead < cap else {
            return utf8Prefix("\(header)\n\(footer)", maxBytes: cap)
        }

        let allowedLogBytes = cap - overhead
        let boundedExcerpt = cleanExcerpt.utf8.count <= allowedLogBytes
            ? cleanExcerpt
            : extractTail(cleanExcerpt, maxBytes: allowedLogBytes)
        let prompt = "\(header)\(logHeader)\(boundedExcerpt)\(logFooter)"
        return prompt.utf8.count <= cap ? prompt : utf8Prefix(prompt, maxBytes: cap)
    }

    private static func scrubWords(in line: Substring) -> String {
        let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard !tokens.isEmpty else { return "" }
        var output: [String] = []
        output.reserveCapacity(tokens.count)
        for token in tokens {
            let scrubbed = scrubToken(token)
            if scrubbed == redactedPlaceholder, output.last == redactedPlaceholder {
                continue
            }
            output.append(scrubbed)
        }
        return output.joined(separator: " ")
    }

    private static func scrubToken(_ token: Substring) -> String {
        if token == redactedPlaceholder { return redactedPlaceholder }
        let (leading, core, trailing) = splitWrappers(token)
        guard !core.isEmpty else { return String(token) }
        if isSensitiveWord(core) {
            return leading + redactedPlaceholder + trailing
        }
        return String(token)
    }

    private static func splitWrappers(_ token: Substring) -> (String, Substring, String) {
        var start = token.startIndex
        var end = token.endIndex
        while start < end,
              let scalar = token[start].unicodeScalars.first,
              token[start].unicodeScalars.count == 1,
              leadingWrappers.contains(scalar) {
            start = token.index(after: start)
        }
        while end > start {
            let previous = token.index(before: end)
            if let scalar = token[previous].unicodeScalars.first,
               token[previous].unicodeScalars.count == 1,
               trailingWrappers.contains(scalar) {
                end = previous
            } else {
                break
            }
        }
        return (String(token[..<start]), token[start..<end], String(token[end...]))
    }

    /// Mirrors `PhonePushText`'s word-level path, URL, and opaque-token heuristics.
    private static func isSensitiveWord(_ word: Substring) -> Bool {
        if word == redactedPlaceholder { return false }
        if word.contains("://")
            || word.hasPrefix("~")
            || word.hasPrefix("/")
            || (word.hasPrefix(".") && word.contains("/")) {
            return true
        }
        if word.filter({ $0 == "/" }).count >= 2 { return true }
        if word.count >= 24,
           word.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_+=.".contains($0)) }) {
            return true
        }
        return false
    }

    private static func stripControlAndHiddenCharacters(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                scalars.append(scalar)
            } else if scalar == "\t" {
                scalars.append(" ")
            } else if CharacterSet.controlCharacters.contains(scalar) || GlobalChatController.hidesText(scalar) {
                continue
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    private static func replacingMatches(of regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    /// Trailing UTF-8 slice of at most `maxBytes` bytes, aligned on a valid Unicode scalar boundary.
    static func utf8Suffix(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes { return text }
        var bytes = 0
        var startIndex = text.unicodeScalars.endIndex
        while startIndex > text.unicodeScalars.startIndex {
            let previous = text.unicodeScalars.index(before: startIndex)
            let scalarBytes = text.unicodeScalars[previous].utf8.count
            if bytes + scalarBytes > maxBytes { break }
            bytes += scalarBytes
            startIndex = previous
        }
        return String(text.unicodeScalars[startIndex...])
    }

    /// Leading UTF-8 slice of at most `maxBytes` bytes, aligned on a valid Unicode scalar boundary.
    static func utf8Prefix(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes { return text }
        var bytes = 0
        var endIndex = text.unicodeScalars.startIndex
        while endIndex < text.unicodeScalars.endIndex {
            let scalarBytes = text.unicodeScalars[endIndex].utf8.count
            if bytes + scalarBytes > maxBytes { break }
            bytes += scalarBytes
            endIndex = text.unicodeScalars.index(after: endIndex)
        }
        return String(text.unicodeScalars[..<endIndex])
    }
}

// MARK: - GitHub CI Failure Fetcher

/// Fetches concise failing check details via `gh` with bounded timeouts and output caps.
nonisolated enum CIFailureFetcher {
    typealias SubprocessRunner = @Sendable (
        _ arguments: [String],
        _ directory: String,
        _ timeout: TimeInterval,
        _ stdoutLimit: Int,
        _ stderrLimit: Int
    ) -> CanonicalSubprocessResult

    static let defaultTimeout: TimeInterval = 10
    static let defaultStdoutLimit = 2 * 1024 * 1024
    static let defaultStderrLimit = 64 * 1024

    private struct CheckEntry: Decodable {
        let name: String?
        let bucket: String?
        let state: String?
        let link: String?
    }

    static let liveRunner: SubprocessRunner = { arguments, directory, timeout, stdoutLimit, stderrLimit in
        CanonicalSubprocessRunner.run(
            executable: "gh",
            arguments: arguments,
            currentDirectory: directory,
            timeout: timeout,
            stdoutLimit: stdoutLimit,
            stderrLimit: stderrLimit,
            environmentOverrides: CanonicalSubprocessRunner.automaticGitEnvironment
        )
    }

    /// Fetches failing check names and a scrubbed, capped failure log excerpt off-main.
    static func fetchPacket(
        workspaceID: UUID,
        surfaceID: UUID,
        prNumber: Int,
        repoSlug: String,
        headSHA: String,
        directory: String,
        maxLogBytes: Int = CIFailureLogScrubber.maxLogExcerptBytes,
        runner: SubprocessRunner = liveRunner
    ) -> CIFailurePacket {
        var failingChecks: [String] = []
        var runIDs: [String] = []

        if isRepositorySlug(repoSlug) {
            let checksResult = runner(
                ["pr", "checks", String(prNumber), "--repo", repoSlug, "--json", "name,bucket,state,link"],
                directory,
                defaultTimeout,
                defaultStdoutLimit,
                defaultStderrLimit
            )
            if checksResult.outcome == .exited,
               let status = checksResult.exitStatus,
               status == 0 || status == 8,
               let stdout = checksResult.stdout {
                let parsed = parseFailingChecks(fromChecksJSON: stdout)
                failingChecks = parsed.names
                runIDs = parsed.runIDs
            }
        }

        var rawLog = ""
        if isRepositorySlug(repoSlug), let runID = runIDs.first {
            let logResult = runner(
                ["run", "view", runID, "--repo", repoSlug, "--log-failed"],
                directory,
                defaultTimeout,
                defaultStdoutLimit,
                defaultStderrLimit
            )
            if logResult.outcome == .exited, logResult.exitStatus == 0, let stdout = logResult.stdout {
                rawLog = stdout
            }
        }

        let logExcerpt: String
        let extracted = CIFailureLogScrubber.extractTail(rawLog, maxBytes: maxLogBytes)
        if !extracted.isEmpty {
            logExcerpt = extracted
        } else if !failingChecks.isEmpty {
            let summary = "Failing checks: \(failingChecks.joined(separator: ", ")). Failed run log unavailable."
            logExcerpt = CIFailureLogScrubber.extractTail(summary, maxBytes: maxLogBytes)
        } else {
            logExcerpt = CIFailureLogScrubber.extractTail(
                "CI checks reported failing on PR #\(prNumber). Failed run log unavailable.",
                maxBytes: maxLogBytes
            )
        }

        let promptText = CIFailureLogScrubber.buildPromptText(
            prNumber: prNumber,
            headSHA: headSHA,
            failingChecks: failingChecks,
            logExcerpt: logExcerpt
        )
        return CIFailurePacket(
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            prNumber: prNumber,
            headSHA: headSHA,
            failingChecks: failingChecks,
            logExcerpt: logExcerpt,
            promptText: promptText
        )
    }

    /// Parses `gh pr checks --json name,bucket,state,link` into unique failing check names and Actions run IDs.
    static func parseFailingChecks(fromChecksJSON json: String) -> (names: [String], runIDs: [String]) {
        guard let data = json.data(using: .utf8),
              let entries = try? JSONDecoder().decode([CheckEntry].self, from: data) else {
            return ([], [])
        }
        var names: [String] = []
        var runIDs: [String] = []
        for entry in entries {
            let bucket = entry.bucket?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let state = entry.state?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard isFailingCheck(bucket: bucket, state: state) else { continue }
            let rawName = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = rawName.isEmpty ? "Unnamed check" : rawName
            if !names.contains(name) {
                names.append(name)
            }
            if let link = entry.link, let runID = extractRunID(from: link), !runIDs.contains(runID) {
                runIDs.append(runID)
            }
        }
        return (names, runIDs)
    }

    /// Extracts a strictly numeric GitHub Actions run ID from a check's `link` URL.
    static func extractRunID(from link: String) -> String? {
        guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.isEmpty == false else {
            return nil
        }
        let parts = url.pathComponents.filter { $0 != "/" }
        for index in parts.indices where index + 2 < parts.count {
            if parts[index] == "actions", parts[index + 1] == "runs" {
                let candidate = parts[index + 2]
                guard (1...20).contains(candidate.count),
                      candidate.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                    return nil
                }
                return candidate
            }
        }
        return nil
    }

    static func isRepositorySlug(_ slug: String) -> Bool {
        let parts = slug.split(separator: "/", omittingEmptySubsequences: false)
        func allowed(_ part: Substring, extra: String) -> Bool {
            !part.isEmpty && part.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || extra.unicodeScalars.contains(scalar))
            }
        }
        return parts.count == 2 && allowed(parts[0], extra: "-") && allowed(parts[1], extra: "._-")
    }

    private static func isFailingCheck(bucket: String?, state: String?) -> Bool {
        switch bucket ?? state ?? "" {
        case "fail", "failure", "failed", "error", "timed_out", "timedout",
             "cancel", "cancelled", "canceled", "action_required", "startup_failure":
            return true
        default:
            return false
        }
    }
}

// MARK: - Safe Delivery Guard

/// Snapshot of the target terminal's safety state right before typing a trigger prompt.
nonisolated struct CIFailureDeliveryReadiness: Equatable, Sendable {
    let isPrivateWorkspace: Bool
    let surfaceExists: Bool
    let isShowingAuthPrompt: Bool
    let hasOtherPromptHold: Bool
    let agentState: AgentActivityState?
    let canAutoSubmit: Bool
    let hasUnsentDraft: Bool
    let isShellPromptIdle: Bool

    static let unavailable = CIFailureDeliveryReadiness(
        isPrivateWorkspace: false,
        surfaceExists: false,
        isShowingAuthPrompt: false,
        hasOtherPromptHold: false,
        agentState: nil,
        canAutoSubmit: false,
        hasUnsentDraft: false,
        isShellPromptIdle: false
    )
}

nonisolated enum CIFailureDeliveryRefusal: String, Equatable, Sendable {
    case privateWorkspace
    case surfaceUnavailable
    case authPromptShowing
    case promptHoldShowing
    case agentBusy
    case agentNotReady
    case draftInProgress
    case invalidPrompt
}

nonisolated enum CIFailureDeliveryOutcome: Equatable, Sendable {
    case delivered
    case refused(CIFailureDeliveryRefusal)
}

/// Pure safe-delivery gate: allows typing a CI/trigger prompt ONLY when the target workspace is
/// non-private, no auth or approval prompt is showing, the agent is idle/waiting at its prompt,
/// the user has no unsent draft, and the prompt obeys `GlobalWorkspaceAccess.acceptsFollowUp`.
nonisolated enum CIFailureDeliveryGuard {
    static func refusal(for readiness: CIFailureDeliveryReadiness, promptText: String) -> CIFailureDeliveryRefusal? {
        guard !readiness.isPrivateWorkspace else { return .privateWorkspace }
        guard readiness.surfaceExists else { return .surfaceUnavailable }
        guard !readiness.isShowingAuthPrompt else { return .authPromptShowing }
        guard !readiness.hasOtherPromptHold else { return .promptHoldShowing }
        guard readiness.agentState != .working else { return .agentBusy }
        guard readiness.agentState == .idle, readiness.canAutoSubmit, !readiness.isShellPromptIdle else {
            return .agentNotReady
        }
        guard !readiness.hasUnsentDraft else { return .draftInProgress }
        guard GlobalWorkspaceAccess.acceptsFollowUp(promptText) else { return .invalidPrompt }
        return nil
    }
}

// MARK: - macOS Trigger Coordinator

/// Coordinates CI failure triggers and external event-route attention items on macOS.
///
/// Enqueues non-focus-stealing Workspace Attention items (surfaced in `CompanionWorkspaceService`
/// and `TerminalNotificationStore`) and safely delivers 1-tap **"Feed CI failure to agent"**
/// prompts only when `CIFailureDeliveryGuard` approves.
@MainActor
final class WorkspaceCIFailureTrigger {
    static let shared = WorkspaceCIFailureTrigger()

    static let maximumPendingItems = 32
    static var defaultFeedActionLabel: String {
        String(localized: "ciTrigger.action.feedToAgent", defaultValue: "Feed CI failure to agent")
    }

    struct Environment {
        var isPrivateWorkspace: @MainActor (UUID) -> Bool
        var workspaceTitle: @MainActor (UUID) -> String?
        var surfaceTitle: @MainActor (UUID, UUID) -> String?
        var deliveryReadiness: @MainActor (UUID, UUID) -> CIFailureDeliveryReadiness
        var deliverPrompt: @MainActor (UUID, UUID, String) -> Bool
        var postNotification: @MainActor (_ workspaceID: UUID, _ surfaceID: UUID?, _ title: String, _ subtitle: String, _ body: String) -> Void
        var emitRouteEvent: @MainActor (RouteEvent) -> Void
        var noteChange: @MainActor () -> Void
        var fetchPacket: @Sendable (UUID, UUID, Int, String, String, String) -> CIFailurePacket
        var now: @MainActor () -> Date = Date.init

        @MainActor
        static func live() -> Environment {
            Environment(
                isPrivateWorkspace: { GlobalWorkspaceAccess.shared.isPrivate(workspaceID: $0) },
                workspaceTitle: { workspaceID in
                    guard let workspace = AppDelegate.shared?.workspaceFor(tabId: workspaceID),
                          !workspace.isWorktreeFolder else { return nil }
                    return workspace.title
                },
                surfaceTitle: { workspaceID, surfaceID in
                    guard let workspace = AppDelegate.shared?.workspaceFor(tabId: workspaceID),
                          let panel = workspace.terminalPanel(for: surfaceID) else { return nil }
                    return workspace.panelTitle(panelId: panel.id) ?? panel.title
                },
                deliveryReadiness: { WorkspaceCIFailureTrigger.liveDeliveryReadiness(workspaceID: $0, surfaceID: $1) },
                deliverPrompt: { WorkspaceCIFailureTrigger.liveDeliverPrompt(workspaceID: $0, surfaceID: $1, promptText: $2) },
                postNotification: { workspaceID, surfaceID, title, subtitle, body in
                    TerminalNotificationStore.shared.addNotification(
                        tabId: workspaceID,
                        surfaceId: surfaceID,
                        title: title,
                        subtitle: subtitle,
                        body: body,
                        deliversBanner: true
                    )
                },
                emitRouteEvent: { RouteEngine.shared.ingest($0) },
                noteChange: { MobileChatChangeSignal.shared.note(.workspaces, .global) },
                fetchPacket: { workspaceID, surfaceID, prNumber, repoSlug, headSHA, directory in
                    CIFailureFetcher.fetchPacket(
                        workspaceID: workspaceID,
                        surfaceID: surfaceID,
                        prNumber: prNumber,
                        repoSlug: repoSlug,
                        headSHA: headSHA,
                        directory: directory
                    )
                }
            )
        }
    }

    private let environment: Environment
    private var deduplicator = CIFailureDeduplicator()
    private var items: [WorkspaceAttentionTriggerPayload] = []
    private var inFlightFetches: [UUID: Task<Void, Never>] = [:]

    init(environment: Environment? = nil) {
        self.environment = environment ?? .live()
    }

    var pendingItems: [WorkspaceAttentionTriggerPayload] { items }

    func hasPendingItem(_ id: UUID) -> Bool {
        items.contains { $0.id == id }
    }

    func lastTriggeredSHA(for workspaceID: UUID) -> String? {
        deduplicator.lastTriggeredSHA(for: workspaceID)
    }

    // MARK: - PR Probe Integration

    /// Observes the latest PR probe state for `(workspaceID, surfaceID)`.
    /// Triggers off-main CI log fetching at most once per `(workspaceID, headSHA)` until a new
    /// commit lands or checks pass. Private workspaces are ignored and purged.
    func observePullRequest(
        workspaceID: UUID,
        surfaceID: UUID,
        pullRequest: SidebarPullRequestState?
    ) {
        if environment.isPrivateWorkspace(workspaceID) {
            cancelAndClear(workspaceID: workspaceID)
            return
        }

        guard let pullRequest else {
            let cleared = deduplicator.reset(workspaceID: workspaceID)
            if cleared || removeCIFailureItems(for: workspaceID) {
                cancelInFlight(for: workspaceID)
                environment.noteChange()
            }
            return
        }

        let decision = deduplicator.evaluate(
            workspaceID: workspaceID,
            status: pullRequest.status,
            checks: pullRequest.checks,
            headSHA: pullRequest.headSHA
        )
        switch decision {
        case .deduplicated, .ignore:
            return
        case .reset:
            cancelInFlight(for: workspaceID)
            if removeCIFailureItems(for: workspaceID) {
                environment.noteChange()
            }
        case let .trigger(headSHA):
            guard case let .probe(repoSlug, directory) = pullRequest.source,
                  CIFailureFetcher.isRepositorySlug(repoSlug) else {
                _ = deduplicator.reset(workspaceID: workspaceID)
                return
            }
            cancelInFlight(for: workspaceID)
            let prNumber = pullRequest.number
            let fetch = environment.fetchPacket
            inFlightFetches[workspaceID] = Task { [weak self] in
                let packet = await Task.detached(priority: .utility) {
                    fetch(workspaceID, surfaceID, prNumber, repoSlug, headSHA, directory)
                }.value
                guard !Task.isCancelled, let self else { return }
                self.completeCIFailureFetch(packet)
            }
        }
    }

    /// Synchronous entry point for tests and already-built CI failure packets.
    @discardableResult
    func completeCIFailureFetch(_ packet: CIFailurePacket) -> Bool {
        inFlightFetches.removeValue(forKey: packet.workspaceID)
        guard !environment.isPrivateWorkspace(packet.workspaceID) else {
            cancelAndClear(workspaceID: packet.workspaceID)
            return false
        }
        if let expectedSHA = deduplicator.lastTriggeredSHA(for: packet.workspaceID),
           expectedSHA != packet.headSHA.lowercased() {
            return false
        }

        let workspaceTitle = environment.workspaceTitle(packet.workspaceID) ?? ""
        let surfaceTitle = environment.surfaceTitle(packet.workspaceID, packet.surfaceID)
        let checksList = packet.failingChecks.isEmpty
            ? String(localized: "ciTrigger.checks.fallback", defaultValue: "CI checks")
            : packet.failingChecks.prefix(3).joined(separator: ", ")
        let title = String(
            localized: "ciTrigger.notification.title",
            defaultValue: "PR #\(packet.prNumber) CI failed"
        )
        let summarySource = "\(checksList): \(packet.logExcerpt)"
        let summary = PhonePushText.summary(summarySource, limit: 240)
        let payload = WorkspaceAttentionTriggerPayload(
            id: UUID(),
            workspaceID: packet.workspaceID,
            surfaceID: packet.surfaceID,
            workspaceTitle: workspaceTitle,
            surfaceTitle: surfaceTitle,
            title: title,
            summary: summary.isEmpty ? title : summary,
            actionLabel: Self.defaultFeedActionLabel,
            promptText: packet.promptText,
            ciFailure: packet,
            createdAt: environment.now()
        )

        // Replace any older CI failure attention item for this workspace so only the latest SHA shows.
        items.removeAll { $0.workspaceID == packet.workspaceID && $0.ciFailure != nil }
        guard enqueueExternalTrigger(payload, postNotification: true) else { return false }

        // Emit into Programa's event route engine so user routes can also react to CI failures.
        let event = RouteEvent(
            topic: "ci/\(packet.workspaceID.uuidString)/failed",
            fields: [
                "workspace_id": packet.workspaceID.uuidString,
                "surface_id": packet.surfaceID.uuidString,
                "pr_number": String(packet.prNumber),
                "head_sha": packet.headSHA,
                "failing_checks": packet.failingChecks.joined(separator: ", "),
                "title": title,
                "body": summary,
                "ts": String(environment.now().timeIntervalSince1970),
            ],
            writer: nil,
            trusted: true
        )
        environment.emitRouteEvent(event)
        return true
    }

    // MARK: - External & Route Trigger Enqueue

    /// Enqueues a non-focus-stealing attention item from a CI trigger or event route payload.
    /// Refuses private workspaces and scrubs display text before storing or notifying.
    @discardableResult
    func enqueueExternalTrigger(
        _ payload: WorkspaceAttentionTriggerPayload,
        postNotification: Bool = true
    ) -> Bool {
        guard !environment.isPrivateWorkspace(payload.workspaceID) else { return false }

        let scrubbedTitle = PhonePushText.summary(payload.title, limit: 120)
        let scrubbedSummary = PhonePushText.summary(payload.summary, limit: 320)
        let resolvedTitle = scrubbedTitle.isEmpty
            ? String(localized: "ciTrigger.external.titleFallback", defaultValue: "Workspace trigger")
            : scrubbedTitle
        let resolvedSummary = scrubbedSummary.isEmpty ? resolvedTitle : scrubbedSummary
        let resolvedWorkspaceTitle = payload.workspaceTitle.isEmpty
            ? (environment.workspaceTitle(payload.workspaceID) ?? "")
            : payload.workspaceTitle
        let resolvedSurfaceTitle = payload.surfaceTitle
            ?? payload.surfaceID.flatMap { environment.surfaceTitle(payload.workspaceID, $0) }
        let resolvedActionLabel = payload.actionLabel.map { PhonePushText.summary($0, limit: 64) }
            .flatMap { $0.isEmpty ? nil : $0 }

        let sanitized = WorkspaceAttentionTriggerPayload(
            id: payload.id,
            workspaceID: payload.workspaceID,
            surfaceID: payload.surfaceID,
            workspaceTitle: resolvedWorkspaceTitle,
            surfaceTitle: resolvedSurfaceTitle,
            title: resolvedTitle,
            summary: resolvedSummary,
            actionLabel: resolvedActionLabel,
            promptText: payload.promptText,
            ciFailure: payload.ciFailure,
            createdAt: payload.createdAt
        )

        items.removeAll { $0.id == sanitized.id }
        items.insert(sanitized, at: 0)
        if items.count > Self.maximumPendingItems {
            items = Array(items.prefix(Self.maximumPendingItems))
        }

        if postNotification {
            environment.postNotification(
                sanitized.workspaceID,
                sanitized.surfaceID,
                sanitized.title,
                sanitized.surfaceTitle ?? "",
                sanitized.summary
            )
        }
        environment.noteChange()
        return true
    }

    // MARK: - Workspace Attention Projection

    /// Builds `WorkspaceAttentionItem`s for `CompanionWorkspaceService` without mutating UI focus.
    /// Drops any items belonging to workspaces that became private or closed.
    func attentionItems(
        visibleWorkspaceIDs: Set<UUID>,
        fallbackSurfaceIDs: [UUID: UUID] = [:]
    ) -> [WorkspaceAttentionItem] {
        items.removeAll { item in
            environment.isPrivateWorkspace(item.workspaceID) || !visibleWorkspaceIDs.contains(item.workspaceID)
        }

        return items.map { item -> WorkspaceAttentionItem in
            let resolvedSurfaceID = item.surfaceID ?? fallbackSurfaceIDs[item.workspaceID]
            let options: [String]
            if item.surfaceID != nil, item.promptText != nil {
                options = [item.actionLabel ?? Self.defaultFeedActionLabel]
            } else {
                options = []
            }
            let question = item.summary.isEmpty ? item.title : "\(item.title)\n\(item.summary)"
            let ask = GlobalChatAsk(
                workspaceID: item.workspaceID,
                surfaceID: resolvedSurfaceID ?? item.workspaceID,
                workspaceTitle: item.workspaceTitle,
                surfaceTitle: item.surfaceTitle ?? "",
                provider: nil,
                question: question,
                options: options
            )
            return WorkspaceAttentionItem(
                id: item.id,
                kind: .ask,
                workspaceID: item.workspaceID,
                surfaceID: resolvedSurfaceID,
                workspaceTitle: item.workspaceTitle,
                surfaceTitle: item.surfaceTitle,
                date: item.createdAt,
                ask: ask
            )
        }
    }

    // MARK: - 1-Tap Delivery & Dismissal

    /// Delivers the attention item's prompt (e.g. "Feed CI failure to agent") to its target agent
    /// only when `CIFailureDeliveryGuard` approves. Never types into busy turns, auth prompts, or
    /// private workspaces, and never steals UI focus.
    func feedToAgent(itemID: UUID) -> CIFailureDeliveryOutcome {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else {
            return .refused(.surfaceUnavailable)
        }
        let item = items[index]
        guard let surfaceID = item.surfaceID, let promptText = item.promptText else {
            return .refused(.invalidPrompt)
        }

        let readiness = environment.deliveryReadiness(item.workspaceID, surfaceID)
        if let refusal = CIFailureDeliveryGuard.refusal(for: readiness, promptText: promptText) {
            if refusal == .privateWorkspace || refusal == .surfaceUnavailable {
                items.remove(at: index)
                environment.noteChange()
            }
            return .refused(refusal)
        }

        guard environment.deliverPrompt(item.workspaceID, surfaceID, promptText) else {
            return .refused(.surfaceUnavailable)
        }
        items.remove(at: index)
        environment.noteChange()
        return .delivered
    }

    /// Handles a 1-tap option selection from Workspace Attention (`chooseAsk`).
    func handleAskOption(itemID: UUID, option: Int) -> CIFailureDeliveryOutcome {
        guard option == 0 else { return .refused(.invalidPrompt) }
        return feedToAgent(itemID: itemID)
    }

    func dismiss(_ id: UUID) {
        let beforeCount = items.count
        items.removeAll { $0.id == id }
        if items.count != beforeCount {
            environment.noteChange()
        }
    }

    func workspaceClosed(_ workspaceID: UUID) {
        cancelAndClear(workspaceID: workspaceID)
    }

    private func cancelAndClear(workspaceID: UUID) {
        cancelInFlight(for: workspaceID)
        let resetDedup = deduplicator.reset(workspaceID: workspaceID)
        let beforeCount = items.count
        items.removeAll { $0.workspaceID == workspaceID }
        if resetDedup || items.count != beforeCount {
            environment.noteChange()
        }
    }

    private func cancelInFlight(for workspaceID: UUID) {
        inFlightFetches.removeValue(forKey: workspaceID)?.cancel()
    }

    private func removeCIFailureItems(for workspaceID: UUID) -> Bool {
        let beforeCount = items.count
        items.removeAll { $0.workspaceID == workspaceID && $0.ciFailure != nil }
        return items.count != beforeCount
    }

    // MARK: - Live macOS Delivery Helpers

    /// Evaluates target readiness in one main-actor read.
    static func liveDeliveryReadiness(workspaceID: UUID, surfaceID: UUID) -> CIFailureDeliveryReadiness {
        if GlobalWorkspaceAccess.shared.isPrivate(workspaceID: workspaceID) {
            return CIFailureDeliveryReadiness(
                isPrivateWorkspace: true,
                surfaceExists: false,
                isShowingAuthPrompt: false,
                hasOtherPromptHold: false,
                agentState: nil,
                canAutoSubmit: false,
                hasUnsentDraft: false,
                isShellPromptIdle: false
            )
        }
        guard let workspace = AppDelegate.shared?.workspaceFor(tabId: workspaceID),
              !workspace.isWorktreeFolder,
              let panel = workspace.terminalPanel(for: surfaceID),
              panel.workspaceId == workspaceID else {
            return .unavailable
        }

        let promptHold = panel.surface.activePromptHold()
        let isAuth = promptHold?.kind == .auth || panel.programStatus.root?.kind == .auth
        let hasOtherPrompt = (promptHold != nil && !isAuth)
            || panel.surface.promptReporter != nil
            || GlobalWorkspaceAccess.shared.hasPromptUp(workspaceID: workspaceID, surfaceID: surfaceID)
        let hasDraft = panel.surface.draftGate.draft != nil || panel.surface.activeDraftHold() != nil
        let isShellPromptIdle = workspace.panelShellActivityStates[panel.id] == .promptIdle

        return CIFailureDeliveryReadiness(
            isPrivateWorkspace: false,
            surfaceExists: true,
            isShowingAuthPrompt: isAuth,
            hasOtherPromptHold: hasOtherPrompt,
            agentState: workspace.routeAgentState(panelId: panel.id),
            canAutoSubmit: workspace.canAutoSubmitRouteText(panelId: panel.id),
            hasUnsentDraft: hasDraft,
            isShellPromptIdle: isShellPromptIdle
        )
    }

    /// Re-verifies every guard in the same main hop as the paste. Never activates the app or moves focus.
    static func liveDeliverPrompt(workspaceID: UUID, surfaceID: UUID, promptText: String) -> Bool {
        let readiness = liveDeliveryReadiness(workspaceID: workspaceID, surfaceID: surfaceID)
        guard CIFailureDeliveryGuard.refusal(for: readiness, promptText: promptText) == nil,
              let workspace = AppDelegate.shared?.workspaceFor(tabId: workspaceID),
              let panel = workspace.terminalPanel(for: surfaceID),
              panel.workspaceId == workspaceID else {
            return false
        }
        workspace.deliverTextToAgent(promptText, terminalPanel: panel)
        panel.surface.noteDraftEvent(.socketWriteDelivered)
        TerminalController.shared.v2NoteSocketSubmit(text: "", keys: ["enter"], terminalPanel: panel)
        return true
    }
}
