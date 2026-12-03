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

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        copyIgnored = try container.decodeIfPresent([String].self, forKey: .copyIgnored) ?? []
        // Bidi and zero-width scalars are removed here, so the script that runs is exactly the
        // one the approval dialog shows.
        let rawScript = try container.decodeIfPresent(String.self, forKey: .script)
            .map(ProgramaConfigExecutor.strippingDangerousScalars)
        script = rawScript?.isEmpty == false ? rawScript : nil
        let rawTimeout = try container.decodeIfPresent(Double.self, forKey: .timeoutSeconds)
        timeoutSeconds = Self.clampedTimeout(rawTimeout)
    }

    static func clampedTimeout(_ raw: Double?) -> TimeInterval {
        guard let raw, raw.isFinite else { return defaultTimeoutSeconds }
        return min(maxTimeoutSeconds, max(1, raw))
    }

    var isEmpty: Bool { copyIgnored.isEmpty && script == nil }
}

struct WorktreeProvisionPlan: Equatable, Sendable {
    /// Main checkout: where the config is read from and the files are copied from.
    let sourceRoot: String
    let configPath: String
    /// Digest of the `worktreeSetup` section this plan was decoded from.
    let digest: String
    let config: WorktreeSetupConfig

    /// Text for the approval dialog's scrolling view: every listed path and the whole script,
    /// never shortened. Bidi and zero-width scalars are already gone from the script; any other
    /// invisible character in a path or the script is written out as `\u{XXXX}`.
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
                || ProgramaConfigExecutor.dangerousScalars.contains(scalar)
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
    }

    enum Failure: Equatable, Sendable {
        case exitStatus(Int32)
        case timedOut(seconds: Int)
        case launch(String)
    }

    case pending
    case skipped(Skip)
    case copying
    case settingUp(script: String, logPath: String)
    case done(copy: WorktreeIgnoredFileCopier.Report, setupSeconds: Int?)
    case failed(Failure, copy: WorktreeIgnoredFileCopier.Report, logPath: String, outputTail: String)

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
            }
        case .copying:
            return ["state": "copying"]
        case .settingUp(let script, let logPath):
            return ["state": "setting_up", "script": script, "log_path": logPath]
        case .done(let copy, let seconds):
            var payload: [String: Any] = ["state": "done", "copy": copyPayload(copy)]
            if let seconds { payload["setup_seconds"] = seconds }
            return payload
        case .failed(let failure, let copy, let logPath, let tail):
            var payload: [String: Any] = [
                "state": "failed",
                "copy": copyPayload(copy),
                "log_path": logPath,
                "output_tail": tail,
            ]
            switch failure {
            case .exitStatus(let status): payload["reason"] = "exit_status"; payload["exit_status"] = Int(status)
            case .timedOut(let seconds): payload["reason"] = "timed_out"; payload["timeout_seconds"] = seconds
            case .launch(let message): payload["reason"] = "launch_failed"; payload["message"] = message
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
        let worktreePath: String
        let branch: String?
    }

    /// Asked when the config exists but is not trusted. Nil never approves.
    typealias Approver = @Sendable (WorktreeProvisionPlan) -> Bool

    private let lock = NSLock()
    private var current: WorktreeProvisionPhase = .pending
    private let finished = DispatchGroup()
    private let sink: @Sendable (WorktreeProvisionPhase) -> Void

    private static let queue = DispatchQueue(label: "com.darkroom.programa.worktree-provision", qos: .utility, attributes: .concurrent)
    private static let outputTailBytes = 2048

    var phase: WorktreeProvisionPhase {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Starts the job. `sink` sees every phase change on a background thread.
    static func start(
        _ request: Request,
        approver: Approver? = nil,
        sink: @escaping @Sendable (WorktreeProvisionPhase) -> Void
    ) -> WorktreeProvisionJob {
        let job = WorktreeProvisionJob(sink: sink)
        job.finished.enter()
        queue.async {
            job.run(request, approver: approver)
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

    private func run(_ request: Request, approver: Approver?) {
        let sourceRoot = GitWorktreeManager.listWorktrees(repoRoot: request.repoRoot)?
            .first { !$0.isBare }?.path ?? request.repoRoot
        let plan: WorktreeProvisionPlan
        switch WorktreeProvisionPlanLoad.load(sourceRoot: sourceRoot) {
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
            plan = approved
        }

        var report = WorktreeIgnoredFileCopier.Report()
        if !plan.config.copyIgnored.isEmpty {
            move(to: .copying)
            report = WorktreeIgnoredFileCopier.copy(
                entries: plan.config.copyIgnored,
                sourceRoot: plan.sourceRoot,
                destinationRoot: request.worktreePath,
                isIgnored: { GitWorktreeManager.isIgnored(relativePath: $0, worktreePath: request.worktreePath) }
            )
        }
        guard let script = plan.config.script else {
            move(to: .done(copy: report, setupSeconds: nil))
            return
        }

        let logURL = Self.makeLogURL(repoRoot: plan.sourceRoot, branch: request.branch)
        move(to: .settingUp(script: script, logPath: logURL.path))
        let started = Date()
        let result = CanonicalSubprocessRunner.run(
            executable: "/bin/zsh",
            arguments: ["-l", "-c", "exec >\"$PROGRAMA_SETUP_LOG\" 2>&1\n" + script],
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
        let tail = Self.outputTail(of: logURL)
        switch result.outcome {
        case .timedOut:
            move(to: .failed(.timedOut(seconds: Int(plan.config.timeoutSeconds)), copy: report, logPath: logURL.path, outputTail: tail))
        case .launchError(let message):
            move(to: .failed(.launch(message), copy: report, logPath: logURL.path, outputTail: tail))
        default:
            // Output goes to the log file, so overflowing the pipes (shell startup noise) does
            // not change the script's own exit status.
            if let status = result.exitStatus, status == 0 {
                move(to: .done(copy: report, setupSeconds: seconds))
            } else {
                move(to: .failed(.exitStatus(result.exitStatus ?? -1), copy: report, logPath: logURL.path, outputTail: tail))
            }
        }
    }

    private static func makeLogURL(repoRoot: String, branch: String?) -> URL {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Programa/worktree-setup", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let stamp = Int(Date().timeIntervalSince1970)
        let name = "\(GitWorktreeManager.repoName(forRepoRoot: repoRoot))-\(GitWorktreeManager.branchSlug(branch ?? "worktree"))-\(stamp).log"
        let url = directory.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        return url
    }

    private static func outputTail(of url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let offset = size > UInt64(outputTailBytes) ? size - UInt64(outputTailBytes) : 0
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Sidebar reporting

extension Workspace {
    private static let provisionStatusKey = "worktree_setup"

    /// Starts provisioning for this just-created worktree workspace and reports each phase in
    /// the sidebar status and log. `canPrompt` lets an untrusted config ask the user (the
    /// sidebar flow); socket callers pass false, so nothing untrusted runs unattended.
    @discardableResult
    func beginWorktreeProvisioning(repoRoot: String, canPrompt: Bool) -> WorktreeProvisionJob {
        let request = WorktreeProvisionJob.Request(repoRoot: repoRoot, worktreePath: currentDirectory, branch: worktreeBranch)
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
        case .failed(let failure, let copy, let logPath, let tail):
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
            }
            status(
                String(localized: "worktree.provision.status.failed", defaultValue: "Setup failed"),
                icon: "exclamationmark.triangle",
                color: "#E5484D"
            )
            let tailText = tail.isEmpty ? "" : "\n" + tail
            log(String(
                localized: "worktree.provision.setup.failed",
                defaultValue: "Setup script \(reason). Full output: \(logPath)"
            ) + tailText, .error)
        }
    }
}
