import Foundation

// Provisioning of a freshly created git worktree: copy the ignored files the repository lists,
// then run its setup script. Both come from the `worktreeSetup` key of the main checkout's
// `programa.json` and run only once that section is approved on its own
// (`ProgramaDirectoryTrust.isWorktreeSetupApproved`), separately from the file's commands.
// Every creation path (socket `worktree.create`, the sidebar's New Worktree Workspace) starts a
// `WorktreeProvisionJob` through `Workspace.beginWorktreeProvisioning`.

/// The `worktreeSetup` section of `programa.json`.
struct WorktreeSetupConfig: Decodable, Equatable, Sendable {
    static let defaultTimeoutSeconds: TimeInterval = 300
    static let maxTimeoutSeconds: TimeInterval = 1800

    /// Paths relative to the main checkout, copied into each new worktree.
    var copyIgnored: [String]
    /// Shell script run in the new worktree after the copy.
    var script: String?
    var timeoutSeconds: TimeInterval

    private enum CodingKeys: String, CodingKey {
        case copyIgnored, script, timeoutSeconds
    }

    init(copyIgnored: [String] = [], script: String? = nil, timeoutSeconds: TimeInterval = defaultTimeoutSeconds) {
        self.copyIgnored = copyIgnored
        self.script = script
        self.timeoutSeconds = timeoutSeconds
    }

    /// A script or path holding an invisible formatting character (Unicode category Cf: bidi
    /// controls, zero-width characters, tag characters), which could make the approval dialog
    /// show something other than what runs.
    struct InvisibleCharacterError: Error {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        copyIgnored = try container.decodeIfPresent([String].self, forKey: .copyIgnored) ?? []
        let rawScript = try container.decodeIfPresent(String.self, forKey: .script)
        // Refused rather than stripped, so the file always holds exactly what runs.
        guard !([rawScript ?? ""] + copyIgnored).contains(where: Self.containsInvisibleFormatting) else {
            throw InvisibleCharacterError()
        }
        script = rawScript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? rawScript : nil
        let rawTimeout = try container.decodeIfPresent(Double.self, forKey: .timeoutSeconds)
        timeoutSeconds = Self.clampedTimeout(rawTimeout)
    }

    static func clampedTimeout(_ raw: Double?) -> TimeInterval {
        guard let raw, raw.isFinite else { return defaultTimeoutSeconds }
        return min(maxTimeoutSeconds, max(1, raw))
    }

    var isEmpty: Bool { copyIgnored.isEmpty && script == nil }

    static func containsInvisibleFormatting(_ text: String) -> Bool {
        // A NUL also cuts the script short when it becomes a C string argument for zsh.
        text.unicodeScalars.contains {
            $0.properties.generalCategory == .format || (0xE0000...0xE007F).contains($0.value)
                || ($0.properties.generalCategory == .control && !["\n", "\t", "\r"].contains($0))
        }
    }
}

/// How a new worktree's branch came to be checked out. Unattended setup runs only on a
/// checkout it can vouch for (`WorktreeProvisionJob.isVetted`).
enum WorktreeCheckout: Equatable, Sendable {
    /// A branch that already existed, so its code is whatever the caller pointed it at.
    case existingBranch
    /// A branch created by this request, whose worktree now sits at commit `head`.
    case newBranch(head: String?)
}

struct WorktreeProvisionPlan: Equatable, Sendable {
    /// Main checkout: where the config is read from and the files are copied from.
    let sourceRoot: String
    let configPath: String
    /// Digest of the `worktreeSetup` section this plan was decoded from.
    let digest: String
    let config: WorktreeSetupConfig

    /// Text for the approval dialog's scrolling view: every listed path and the whole script,
    /// never shortened. Invisible formatting characters are refused when the config is decoded;
    /// any other invisible character in a path or the script is written out as `\u{XXXX}`.
    var approvalText: String {
        var sections: [String] = []
        if !config.copyIgnored.isEmpty {
            let heading = String(
                localized: "worktree.provision.detail.copyHeading",
                defaultValue: "Copy from the main checkout (\(config.copyIgnored.count)):"
            )
            sections.append(([heading] + config.copyIgnored.map { "  " + Self.visible($0, keepingLineBreaks: false) })
                .joined(separator: "\n"))
        }
        if let script = config.script {
            let lineCount = script.split(separator: "\n", omittingEmptySubsequences: false).count
            let heading = String(
                localized: "worktree.provision.detail.scriptHeading",
                defaultValue: "Run in the new worktree (\(lineCount) lines, \(script.utf8.count) bytes):"
            )
            sections.append(heading + "\n" + Self.visible(script, keepingLineBreaks: true))
        }
        return sections.joined(separator: "\n\n")
    }

    private static func visible(_ text: String, keepingLineBreaks: Bool) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            let value = scalar.value
            let hidden = value < 0x20 || (0x7F...0x9F).contains(value) || value == 0x2028 || value == 0x2029
                || WorktreeSetupConfig.containsInvisibleFormatting(String(scalar))
            if hidden && !(keepingLineBreaks && (scalar == "\n" || scalar == "\t")) {
                result += String(format: "\\u{%04X}", value)
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

enum WorktreeProvisionPlanLoad: Equatable, Sendable {
    case notConfigured
    case invalid(String)
    /// Configured, but the config is not trusted (never approved, or edited since).
    case needsApproval(WorktreeProvisionPlan)
    case approved(WorktreeProvisionPlan)

    static func load(
        sourceRoot: String,
        trust: ProgramaDirectoryTrust = .shared
    ) -> WorktreeProvisionPlanLoad {
        let configPath = (sourceRoot as NSString).appendingPathComponent("programa.json")
        guard let data = FileManager.default.contents(atPath: configPath), !data.isEmpty else {
            return .notConfigured
        }
        let file: ProgramaConfigFile
        do {
            file = try ProgramaConfigStore.decodeConfig(data)
        } catch {
            return .invalid(String(
                localized: "worktree.provision.invalidConfig",
                defaultValue: "programa.json could not be read, so worktree setup was skipped."
            ))
        }
        if let message = file.worktreeSetupError { return .invalid(message) }
        guard let config = file.worktreeSetup, !config.isEmpty else { return .notConfigured }
        guard let digest = file.worktreeSetupDigest else {
            return .invalid(String(
                localized: "worktree.provision.noDigest",
                defaultValue: "programa.json could not be verified, so worktree setup was skipped."
            ))
        }
        let plan = WorktreeProvisionPlan(sourceRoot: sourceRoot, configPath: configPath, digest: digest, config: config)
        return trust.isWorktreeSetupApproved(configPath: configPath, digest: digest) ? .approved(plan) : .needsApproval(plan)
    }
}

/// Where a worktree's provisioning is. One value carries each state's data; the job moves
/// through it in order and ends in `done`, `failed` or `skipped`.
enum WorktreeProvisionPhase: Equatable, Sendable {
    enum Skip: Equatable, Sendable {
        case notConfigured
        case invalidConfig(String)
        case notTrusted
        case declined
        /// An unattended caller picked a branch or base whose code is not vetted.
        case untrustedRef
        /// A bare repository, or git could not list the worktrees: no main checkout to read from.
        case noMainCheckout
    }

    enum Failure: Equatable, Sendable {
        case exitStatus(Int32)
        case timedOut(seconds: Int)
        case launch(String)
        case copyLimit(String)
        /// git could not say which files it ignores in the new worktree.
        case ignoreCheckFailed
    }

    case pending
    case skipped(Skip)
    case copying
    case settingUp(script: String, logPath: String)
    case done(copy: WorktreeIgnoredFileCopier.Report, setupSeconds: Int?)
    /// `logPath` is nil when the run failed before the script started. Script output stays in
    /// that file; it is never put in the payload, which socket and MCP callers can read.
    case failed(Failure, copy: WorktreeIgnoredFileCopier.Report, logPath: String?)

    var isTerminal: Bool {
        switch self {
        case .pending, .copying, .settingUp: false
        case .skipped, .done, .failed: true
        }
    }

    /// Result payload for `worktree.create`.
    var payload: [String: Any] {
        func copyPayload(_ report: WorktreeIgnoredFileCopier.Report) -> [String: Any] {
            [
                "copied_files": report.copiedFileCount,
                "copied_entries": report.copiedEntries,
                "skipped_existing_files": report.skippedExistingCount,
                "missing": report.missing,
                "problems": report.problems.map { ["path": $0.path, "reason": $0.reason] },
            ]
        }
        switch self {
        case .pending:
            return ["state": "pending"]
        case .skipped(let reason):
            switch reason {
            case .notConfigured: return ["state": "skipped", "reason": "not_configured"]
            case .invalidConfig(let message): return ["state": "skipped", "reason": "invalid_config", "message": message]
            case .notTrusted: return ["state": "skipped", "reason": "not_trusted"]
            case .declined: return ["state": "skipped", "reason": "declined"]
            case .untrustedRef: return ["state": "skipped", "reason": "untrusted_ref"]
            case .noMainCheckout: return ["state": "skipped", "reason": "no_main_checkout"]
            }
        case .copying:
            return ["state": "copying"]
        case .settingUp(let script, let logPath):
            return ["state": "setting_up", "script": script, "log_path": logPath]
        case .done(let copy, let seconds):
            var payload: [String: Any] = ["state": "done", "copy": copyPayload(copy)]
            if let seconds { payload["setup_seconds"] = seconds }
            return payload
        case .failed(let failure, let copy, let logPath):
            var payload: [String: Any] = ["state": "failed", "copy": copyPayload(copy)]
            if let logPath { payload["log_path"] = logPath }
            switch failure {
            case .exitStatus(let status): payload["reason"] = "exit_status"; payload["exit_status"] = Int(status)
            case .timedOut(let seconds): payload["reason"] = "timed_out"; payload["timeout_seconds"] = seconds
            case .launch(let message): payload["reason"] = "launch_failed"; payload["message"] = message
            case .copyLimit(let message): payload["reason"] = "copy_limit_exceeded"; payload["message"] = message
            case .ignoreCheckFailed: payload["reason"] = "ignore_check_failed"
            }
            return payload
        }
    }
}

/// Runs the copy and the setup script for one new worktree on a background queue. The job is
/// never awaited on the main thread; callers that must know the outcome use `wait`.
final class WorktreeProvisionJob: @unchecked Sendable {
    struct Request: Sendable {
        let repoRoot: String
        /// The created worktree: where files are copied to and the script runs.
        let worktreePath: String
        let branch: String?
        let checkout: WorktreeCheckout
    }

    /// Asked when the config exists but is not trusted. Nil never approves.
    typealias Approver = @Sendable (WorktreeProvisionPlan) -> Bool

    private let lock = NSLock()
    private var current: WorktreeProvisionPhase = .pending
    private let finished = DispatchGroup()
    private let sink: @Sendable (WorktreeProvisionPhase) -> Void

    private static let queue = DispatchQueue(label: "com.darkroom.programa.worktree-provision", qos: .utility, attributes: .concurrent)
    private static let keptLogCount = 50
    private static let excludeLock = NSLock()

    var phase: WorktreeProvisionPhase {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Starts the job. `sink` sees every phase change on a background thread.
    static func start(
        _ request: Request,
        approver: Approver? = nil,
        trust: ProgramaDirectoryTrust = .shared,
        sink: @escaping @Sendable (WorktreeProvisionPhase) -> Void
    ) -> WorktreeProvisionJob {
        let job = WorktreeProvisionJob(sink: sink)
        job.finished.enter()
        queue.async {
            job.run(request, approver: approver, trust: trust)
            job.finished.leave()
        }
        return job
    }

    private init(sink: @escaping @Sendable (WorktreeProvisionPhase) -> Void) {
        self.sink = sink
    }

    /// Blocks until a terminal phase or `timeout`. Returns the phase at that point.
    @discardableResult
    func wait(timeout: TimeInterval) -> WorktreeProvisionPhase {
        _ = finished.wait(timeout: .now() + timeout)
        return phase
    }

    private func move(to next: WorktreeProvisionPhase) {
        lock.lock()
        current = next
        lock.unlock()
        sink(next)
    }

    private func run(_ request: Request, approver: Approver?, trust: ProgramaDirectoryTrust) {
        // The config and the copied files come from the main checkout, which git always lists
        // first. A bare layout has none, and a linked worktree's programa.json is branch content,
        // so it is never read in its place.
        guard let main = GitWorktreeManager.listWorktrees(repoRoot: request.repoRoot)?.first, !main.isBare else {
            move(to: .skipped(.noMainCheckout))
            return
        }
        let plan: WorktreeProvisionPlan
        switch WorktreeProvisionPlanLoad.load(sourceRoot: main.path, trust: trust) {
        case .notConfigured:
            move(to: .skipped(.notConfigured))
            return
        case .invalid(let message):
            move(to: .skipped(.invalidConfig(message)))
            return
        case .needsApproval(let pending):
            guard let approver else {
                move(to: .skipped(.notTrusted))
                return
            }
            guard approver(pending) else {
                move(to: .skipped(.declined))
                return
            }
            plan = pending
        case .approved(let approved):
            // The caller picks the branch, and an approved script runs that branch's code with
            // the copied secrets in place, so an approval covers only code the main checkout
            // already contains. Anything else is skipped unattended, and asked about again in
            // the sidebar.
            if !Self.isVetted(request.checkout, mainCheckout: main.path) {
                guard let approver else {
                    move(to: .skipped(.untrustedRef))
                    return
                }
                guard approver(approved) else {
                    move(to: .skipped(.declined))
                    return
                }
            }
            plan = approved
        }

        var report = WorktreeIgnoredFileCopier.Report()
        if !plan.config.copyIgnored.isEmpty {
            move(to: .copying)
            report = WorktreeIgnoredFileCopier.copy(
                entries: plan.config.copyIgnored,
                sourceRoot: plan.sourceRoot,
                destinationRoot: request.worktreePath,
                ignoredPaths: { GitWorktreeManager.ignoredPaths($0, worktreePath: request.worktreePath) }
            )
            if let limit = report.limitExceeded {
                move(to: .failed(.copyLimit(limit), copy: report, logPath: nil))
                return
            }
            if report.ignoreCheckFailed {
                move(to: .failed(.ignoreCheckFailed, copy: report, logPath: nil))
                return
            }
            if !Self.excludeFromGit(report.copiedPaths, worktreePath: request.worktreePath) {
                report.problems.append(WorktreeIgnoredFileCopier.Problem(
                    path: "info/exclude",
                    reason: "the copied files could not be added to the repository's info/exclude"
                ))
            }
        }
        guard let script = plan.config.script else {
            move(to: .done(copy: report, setupSeconds: nil))
            return
        }

        let logURL: URL
        switch Self.makeLogURL(repoRoot: plan.sourceRoot, branch: request.branch) {
        case .success(let url):
            logURL = url
        case .failure(let error):
            move(to: .failed(.launch(error.message), copy: report, logPath: nil))
            return
        }
        move(to: .settingUp(script: script, logPath: logURL.path))
        let started = Date()
        let result = CanonicalSubprocessRunner.run(
            executable: "/bin/zsh",
            arguments: ["-l", "-c", "exec >|\"$PROGRAMA_SETUP_LOG\" 2>&1\n" + script],
            currentDirectory: request.worktreePath,
            timeout: plan.config.timeoutSeconds,
            stdoutLimit: 64 * 1024,
            stderrLimit: 64 * 1024,
            executableURL: URL(fileURLWithPath: "/bin/zsh"),
            environmentOverrides: [
                "PROGRAMA_SETUP_LOG": logURL.path,
                "PROGRAMA_WORKTREE_PATH": request.worktreePath,
                "PROGRAMA_REPO_ROOT": plan.sourceRoot,
                "PROGRAMA_WORKTREE_BRANCH": request.branch ?? "",
            ]
        )
        let seconds = Int(Date().timeIntervalSince(started).rounded())
        switch result.outcome {
        case .timedOut:
            move(to: .failed(.timedOut(seconds: Int(plan.config.timeoutSeconds)), copy: report, logPath: logURL.path))
        case .launchError(let message):
            move(to: .failed(.launch(message), copy: report, logPath: logURL.path))
        default:
            // Output goes to the log file, so overflowing the pipes (shell startup noise) does
            // not change the script's own exit status.
            if let status = result.exitStatus, status == 0 {
                move(to: .done(copy: report, setupSeconds: seconds))
            } else {
                move(to: .failed(.exitStatus(result.exitStatus ?? -1), copy: report, logPath: logURL.path))
            }
        }
    }

    /// Whether an approved setup may run on `checkout` without asking: a branch created here at
    /// a commit the main checkout's HEAD already contains (resolved in the main checkout, not in
    /// the checkout the request came from). An existing branch, an unmerged local branch, a tag
    /// or remote-tracking base outside that history, and anything git cannot confirm all fail
    /// closed.
    static func isVetted(_ checkout: WorktreeCheckout, mainCheckout: String) -> Bool {
        guard case .newBranch(let head?) = checkout else { return false }
        return GitWorktreeManager.isAncestor(head, of: "HEAD", repoRoot: mainCheckout) == true
    }

    /// Adds each copied file to the repository's shared `info/exclude`, anchored with a leading
    /// `/`, so a later checkout of a branch without the matching `.gitignore` rule cannot stage
    /// it. Lines already present are not added again.
    static func excludeFromGit(_ relativePaths: [String], worktreePath: String) -> Bool {
        guard !relativePaths.isEmpty else { return true }
        guard let commonDirectory = GitWorktreeManager.commonGitDirectory(worktreePath: worktreePath) else { return false }
        let infoDirectory = (commonDirectory as NSString).appendingPathComponent("info")
        let excludePath = (infoDirectory as NSString).appendingPathComponent("exclude")
        excludeLock.lock()
        defer { excludeLock.unlock() }
        do {
            try FileManager.default.createDirectory(atPath: infoDirectory, withIntermediateDirectories: true)
            var text = FileManager.default.contents(atPath: excludePath).map { String(decoding: $0, as: UTF8.self) } ?? ""
            var present = Set(text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init))
            var added = ""
            for path in relativePaths {
                let line = excludePattern(for: path)
                guard present.insert(line).inserted else { continue }
                added += line + "\n"
            }
            guard !added.isEmpty else { return true }
            if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
            try Data((text + added).utf8).write(to: URL(fileURLWithPath: excludePath), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// `relative` as a gitignore pattern matching only that path from the worktree root.
    static func excludePattern(for relative: String) -> String {
        var pattern = "/"
        for character in relative {
            if "\\*?[".contains(character) { pattern.append("\\") }
            pattern.append(character)
        }
        // git drops trailing spaces from a pattern unless each is escaped.
        var trailingSpaces = 0
        while pattern.hasSuffix(" ") {
            pattern.removeLast()
            trailingSpaces += 1
        }
        return pattern + String(repeating: "\\ ", count: trailingSpaces)
    }

    struct LogCreationError: Error {
        let message: String
    }

    /// Creates a new, empty log file that belongs to this job alone: the name carries a UUID and
    /// the file is created with `O_EXCL`, so two jobs never share or truncate one log.
    private static func makeLogURL(repoRoot: String, branch: String?) -> Result<URL, LogCreationError> {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Programa/worktree-setup", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return .failure(LogCreationError(message: "could not create the setup log folder: \(error.localizedDescription)"))
        }
        let stamp = Int(Date().timeIntervalSince1970)
        let unique = UUID().uuidString.prefix(8).lowercased()
        let name = "\(GitWorktreeManager.repoName(forRepoRoot: repoRoot))-\(GitWorktreeManager.branchSlug(branch ?? "worktree"))-\(stamp)-\(unique).log"
        let url = directory.appendingPathComponent(name)
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            return .failure(LogCreationError(message: "could not create the setup log: \(String(cString: strerror(errno)))"))
        }
        close(descriptor)
        pruneLogs(in: directory)
        return .success(url)
    }

    /// Keeps the newest `keptLogCount` logs.
    private static func pruneLogs(in directory: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let logs = urls.filter { $0.pathExtension == "log" }.map { url in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for (url, _) in logs.sorted(by: { $0.1 > $1.1 }).dropFirst(keptLogCount) {
            try? fm.removeItem(at: url)
        }
    }
}

// MARK: - Sidebar reporting

extension Workspace {
    private static let provisionStatusKey = "worktree_setup"

    /// Starts provisioning for the worktree just created at `worktreePath` for this workspace and
    /// reports each phase in the sidebar status and log. `canPrompt` lets an unapproved setup ask
    /// the user (the sidebar flow); socket callers pass false, so nothing unapproved runs
    /// unattended and an approved setup runs only on a vetted `checkout`.
    @discardableResult
    func beginWorktreeProvisioning(
        repoRoot: String,
        worktreePath: String,
        checkout: WorktreeCheckout,
        canPrompt: Bool
    ) -> WorktreeProvisionJob {
        let request = WorktreeProvisionJob.Request(
            repoRoot: repoRoot,
            worktreePath: worktreePath,
            branch: worktreeBranch,
            checkout: checkout
        )
        let approver: WorktreeProvisionJob.Approver?
        if canPrompt {
            approver = { plan in
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { ProgramaConfigExecutor.confirmWorktreeSetup(plan) }
                }
            }
        } else {
            approver = nil
        }
        return WorktreeProvisionJob.start(request, approver: approver) { [weak self] phase in
            DispatchQueue.main.async { self?.recordWorktreeProvision(phase) }
        }
    }

    @MainActor
    func recordWorktreeProvision(_ phase: WorktreeProvisionPhase) {
        let key = Self.provisionStatusKey
        func log(_ message: String, _ level: SidebarLogLevel) {
            appendSidebarLogEntry(SidebarLogEntry(message: message, level: level, source: "worktree", timestamp: Date()))
        }
        func status(_ value: String, icon: String, color: String? = nil) {
            _ = setSidebarStatusEntry(SidebarStatusEntry(key: key, value: value, icon: icon, color: color))
        }
        func copyWarnings(_ report: WorktreeIgnoredFileCopier.Report) {
            for problem in report.problems.prefix(5) {
                log(String(
                    localized: "worktree.provision.copy.problem",
                    defaultValue: "Not copied: \(problem.path) (\(problem.reason))"
                ), .warning)
            }
            if !report.missing.isEmpty {
                log(String(
                    localized: "worktree.provision.copy.missing",
                    defaultValue: "Not found in the main checkout: \(report.missing.joined(separator: ", "))"
                ), .warning)
            }
        }
        func copySummary(_ report: WorktreeIgnoredFileCopier.Report) -> String {
            String(
                localized: "worktree.provision.copy.summary",
                defaultValue: "Copied \(report.copiedFileCount) ignored files (\(report.skippedExistingCount) already present)."
            )
        }

        switch phase {
        case .pending, .skipped(.notConfigured):
            break
        case .skipped(.invalidConfig(let message)):
            log(message, .warning)
        case .skipped(.notTrusted):
            log(String(
                localized: "worktree.provision.skipped.notTrusted",
                defaultValue: "Worktree setup skipped: programa.json is not trusted. Create a worktree from the sidebar once to review and trust it."
            ), .warning)
        case .skipped(.declined):
            log(String(
                localized: "worktree.provision.skipped.declined",
                defaultValue: "Worktree setup skipped at your request."
            ), .info)
        case .skipped(.untrustedRef):
            log(String(
                localized: "worktree.provision.skipped.untrustedRef",
                defaultValue: "Worktree setup skipped: the branch is not part of the main checkout's history, so its code is not vetted. Create the worktree from the sidebar to review and run the setup."
            ), .warning)
        case .skipped(.noMainCheckout):
            log(String(
                localized: "worktree.provision.skipped.noMainCheckout",
                defaultValue: "Worktree setup skipped: the repository has no main checkout to read programa.json from."
            ), .info)
        case .copying:
            status(
                String(localized: "worktree.provision.status.copying", defaultValue: "Copying ignored files"),
                icon: "doc.on.doc"
            )
        case .settingUp(let script, let logPath):
            status(
                String(localized: "worktree.provision.status.settingUp", defaultValue: "Running setup script"),
                icon: "gearshape"
            )
            log(String(
                localized: "worktree.provision.setup.started",
                defaultValue: "Running setup script: \(script). Output: \(logPath)"
            ), .progress)
        case .done(let copy, let seconds):
            statusEntries.removeValue(forKey: key)
            if !copy.isEmpty { log(copySummary(copy), .info) }
            copyWarnings(copy)
            if let seconds {
                log(String(
                    localized: "worktree.provision.setup.finished",
                    defaultValue: "Setup script finished in \(seconds)s."
                ), .success)
            }
        case .failed(let failure, let copy, let logPath):
            if !copy.isEmpty { log(copySummary(copy), .info) }
            copyWarnings(copy)
            let reason: String
            switch failure {
            case .exitStatus(let code):
                reason = String(localized: "worktree.provision.failed.exit", defaultValue: "exited with status \(Int(code))")
            case .timedOut(let seconds):
                reason = String(localized: "worktree.provision.failed.timeout", defaultValue: "timed out after \(seconds)s")
            case .launch(let message):
                reason = message
            case .copyLimit(let message):
                reason = message
            case .ignoreCheckFailed:
                reason = String(
                    localized: "worktree.provision.failed.ignoreCheck",
                    defaultValue: "git could not tell which files the new worktree ignores, so nothing was copied"
                )
            }
            status(
                String(localized: "worktree.provision.status.failed", defaultValue: "Setup failed"),
                icon: "exclamationmark.triangle",
                color: "#E5484D"
            )
            if let logPath {
                log(String(
                    localized: "worktree.provision.setup.failed",
                    defaultValue: "Setup script \(reason). Full output: \(logPath)"
                ), .error)
            } else {
                log(String(
                    localized: "worktree.provision.failed.beforeScript",
                    defaultValue: "Worktree setup failed: \(reason)."
                ), .error)
            }
        }
    }
}
