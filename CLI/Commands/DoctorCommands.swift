import AppKit
import Darwin
import Foundation
import SQLite3

private struct DoctorCheckResult: Encodable {
    let id: String
    let status: String
    let detail: String
    let fix: String
}

private struct DoctorEnvironmentInfo: Encodable {
    let insidePrograma: Bool
    let workspaceId: String
    let surfaceId: String
}

private struct DoctorTaskQueueCounts: Encodable {
    var working: Int = 0
    var waiting_for_human: Int = 0
    var blocked: Int = 0
    var done: Int = 0
    var failed: Int = 0

    var total: Int {
        working + waiting_for_human + blocked + done + failed
    }

    mutating func increment(state raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "working", "in_progress", "running":
            working += 1
        case "waiting_for_human", "waiting", "needs_input":
            waiting_for_human += 1
        case "blocked":
            blocked += 1
        case "done", "completed":
            done += 1
        case "failed", "error":
            failed += 1
        default:
            break
        }
    }
}

private struct DoctorRuntimeInfo: Encodable {
    let socketPath: String
    let socketReachable: Bool
    let appVersion: String
    let sseUrl: String
    let sseHealthy: Bool
    let taskQueuePath: String
    let taskQueueCounts: DoctorTaskQueueCounts
    let activeSeats: Int
    let environment: DoctorEnvironmentInfo
}

private struct DoctorReport: Encodable {
    let app: String
    let version: String
    let status: String
    let checks: [DoctorCheckResult]
    let runtime: DoctorRuntimeInfo
    let mcpRegistrations: [MCPHostHealthReport]
}

private struct UltronSSEDiscovery {
    let url: String?
    let bundleId: String?
}

extension ProgramaCLI {
    /// Prints Darkroom App Link v1 status JSON without launching UI or touching Keychain.
    func printAppLinkStatus(socketPath: String) throws {
        if socketPath == CLISocketPathResolver.defaultSocketPath {
            try printAppLinkIdentity()
            return
        }
        let bundle = resolvedExecutableURL()
            .map { $0.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
            .flatMap { Bundle(url: $0) }
        let bundleID = bundle?.bundleIdentifier ?? "com.darkroom.programa"
        let state = appLinkState(bundle: bundle, bundleID: bundleID, socketPath: socketPath)
        let identity = DarkroomPeer.Identity(
            contract: 1,
            app: "programa",
            bundleID: bundleID,
            version: bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            state: state,
            capabilities: ["mcp.stdio"]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(identity), as: UTF8.self))
    }

    private func appLinkState(bundle: Bundle?, bundleID: String, socketPath: String) -> String {
        guard let bundle, bundle.bundleIdentifier == bundleID else { return "incompatible" }
        let url = bundle.bundleURL.resolvingSymlinksInPath()
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.bundleURL?.resolvingSymlinksInPath() == url && !$0.isTerminated }
            .map(\.processIdentifier))
        guard !pids.isEmpty else { return "not_running" }
        let client = SocketClient(path: socketPath)
        defer { client.close() }
        do {
            try client.connect()
            guard let pid = client.peerProcessIdentifier(), pids.contains(pid) else { return "incompatible" }
            _ = try client.sendV2(method: V2MethodNames.systemPing, receiveTimeout: 0.25)
            return "ready"
        } catch let error as SocketConnectError where error.errnoValue == EACCES || error.errnoValue == EPERM {
            return "denied"
        } catch let error as SocketConnectError where error.isTransient {
            return "not_running"
        } catch let error as CLIError where error.message.hasPrefix("auth_required:") || error.message.hasPrefix("ERROR: Access denied") {
            return "denied"
        } catch {
            return "incompatible"
        }
    }

    func doctorDescriptors() -> [CommandDescriptor] {
        [
            CommandDescriptor(
                names: ["doctor"],
                helpLines: ["doctor [--json]"],
                connectionPolicy: .local,
                detailedUsage: """
                Usage: programa doctor [--json]

                Run diagnostic checks on Programa's socket, app identity, Ultron task queue,
                local SSE endpoint, agent hook integrations, multi-CLI MCP registrations,
                and worktrees root.

                Works even when the Programa app or socket is unavailable. Exits with status 1
                if any check reports an error.

                Flags:
                  --json    Print structured JSON diagnostics

                Examples:
                  programa doctor
                  programa doctor --json
                """,
                grammar: CLIArgumentGrammar(booleanOptions: ["json"]),
                execute: nil
            ),
        ]
    }

    func runDoctor(
        commandArgs: [String],
        socketPath: String,
        explicitPassword: String?,
        jsonOutput: Bool
    ) throws {
        let emitJSON = jsonOutput || hasFlag(commandArgs, name: "--json")
        let cliVersion = resolvedVersionInfo()["CFBundleShortVersionString"] ?? versionSummary()
        let env = ProcessInfo.processInfo.environment
        let workspaceId = env["PROGRAMA_WORKSPACE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let surfaceId = env["PROGRAMA_SURFACE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let insidePrograma = !workspaceId.isEmpty || !surfaceId.isEmpty

        let probeTimeout: TimeInterval = 1.5
        var checks: [DoctorCheckResult] = []

        // 1. socket.path
        let socketExists = FileManager.default.fileExists(atPath: socketPath)
        if socketExists {
            checks.append(DoctorCheckResult(
                id: "socket.path",
                status: "ok",
                detail: "Socket exists at \(socketPath)",
                fix: ""
            ))
        } else {
            checks.append(DoctorCheckResult(
                id: "socket.path",
                status: "error",
                detail: "Socket not found at \(socketPath)",
                fix: "Launch Programa or pass --socket <path>."
            ))
        }

        // 2. socket.ping
        let client = SocketClient(path: socketPath)
        defer { client.close() }
        var socketReachable = false

        do {
            try client.connect()
            try authenticateClientIfNeeded(
                client,
                explicitPassword: explicitPassword,
                socketPath: socketPath
            )
            _ = try client.sendV2(method: V2MethodNames.systemPing, receiveTimeout: probeTimeout)
            socketReachable = true
            checks.append(DoctorCheckResult(
                id: "socket.ping",
                status: "ok",
                detail: "Socket responded to system.ping",
                fix: ""
            ))
        } catch {
            checks.append(DoctorCheckResult(
                id: "socket.ping",
                status: "error",
                detail: "Socket ping failed: \(error)",
                fix: "Launch Programa, verify socket password/permissions, or pass --socket <path>."
            ))
        }

        // 3. app.identify
        var appVersion = ""
        var capabilitiesSSEUrl: String? = nil

        if socketReachable {
            do {
                let identify = try client.sendV2(method: V2MethodNames.systemIdentify, receiveTimeout: probeTimeout)
                appVersion = Self.extractAppVersion(from: identify)
                var methodCount = 0
                if let capabilities = try? client.sendV2(method: V2MethodNames.systemCapabilities, receiveTimeout: probeTimeout) {
                    capabilitiesSSEUrl = Self.extractSSEUrl(from: capabilities)
                    if let methods = capabilities["methods"] as? [Any] {
                        methodCount = methods.count
                    }
                }
                let versionPart = appVersion.isEmpty ? "unknown version" : "v\(appVersion)"
                let methodsPart = methodCount > 0 ? ", \(methodCount) v2 methods" : ""
                checks.append(DoctorCheckResult(
                    id: "app.identify",
                    status: "ok",
                    detail: "Connected to Programa (\(versionPart)\(methodsPart))",
                    fix: ""
                ))
            } catch {
                checks.append(DoctorCheckResult(
                    id: "app.identify",
                    status: "degraded",
                    detail: "system.identify failed: \(error)",
                    fix: "Restart Programa and re-run: programa doctor"
                ))
            }
        } else {
            checks.append(DoctorCheckResult(
                id: "app.identify",
                status: "degraded",
                detail: "Skipped because socket is unreachable",
                fix: "Launch Programa and re-run: programa doctor"
            ))
        }

        let sseDiscovery = Self.discoverUltronSSEFromDisk(environment: env)

        // 4. ultron.queue (and activeSeats)
        let queuePath = Self.resolveUltronTaskQueuePath(
            preferredBundleId: sseDiscovery.bundleId,
            environment: env
        )
        var taskCounts = DoctorTaskQueueCounts()
        var activeSeats = 0
        var queueLoadedFromSocket = false

        if socketReachable {
            if let seatsResponse = try? client.sendV2(method: V2MethodNames.ultronSeatsList, receiveTimeout: probeTimeout),
               let seats = seatsResponse["seats"] as? [[String: Any]] {
                activeSeats = seats.count
            }
            if let tasksResponse = try? client.sendV2(method: V2MethodNames.ultronTasksList, receiveTimeout: probeTimeout),
               let tasks = tasksResponse["tasks"] as? [[String: Any]] {
                for task in tasks {
                    if let state = (task["status"] as? String) ?? (task["state"] as? String) {
                        taskCounts.increment(state: state)
                    }
                }
                queueLoadedFromSocket = true
            }
        }

        if queueLoadedFromSocket {
            checks.append(DoctorCheckResult(
                id: "ultron.queue",
                status: "ok",
                detail: "Task queue reachable via socket (\(taskCounts.total) tasks: working=\(taskCounts.working), waiting_for_human=\(taskCounts.waiting_for_human), blocked=\(taskCounts.blocked), done=\(taskCounts.done), failed=\(taskCounts.failed))",
                fix: ""
            ))
        } else if FileManager.default.fileExists(atPath: queuePath) {
            if let diskCounts = Self.readSQLiteTaskQueueCounts(atPath: queuePath) {
                taskCounts = diskCounts
                checks.append(DoctorCheckResult(
                    id: "ultron.queue",
                    status: "ok",
                    detail: "SQLite queue readable at \(queuePath) (\(taskCounts.total) tasks)",
                    fix: ""
                ))
            } else {
                checks.append(DoctorCheckResult(
                    id: "ultron.queue",
                    status: "degraded",
                    detail: "SQLite queue exists at \(queuePath) but could not read task counts",
                    fix: "Verify file permissions on \(queuePath) or restart Programa."
                ))
            }
        } else {
            checks.append(DoctorCheckResult(
                id: "ultron.queue",
                status: "degraded",
                detail: "Ultron task queue not yet created at \(queuePath)",
                fix: "Start Programa or create a task with ultron.tasks.create to initialize the queue."
            ))
        }

        // 5. ultron.sse
        let sseUrl = capabilitiesSSEUrl ?? sseDiscovery.url ?? ""
        var sseHealthy = false
        if !sseUrl.isEmpty {
            if Self.probeLoopbackURL(sseUrl, timeoutSeconds: 1.0) {
                sseHealthy = true
                checks.append(DoctorCheckResult(
                    id: "ultron.sse",
                    status: "ok",
                    detail: "Ultron SSE endpoint active at \(sseUrl)",
                    fix: ""
                ))
            } else {
                checks.append(DoctorCheckResult(
                    id: "ultron.sse",
                    status: "degraded",
                    detail: "Ultron SSE endpoint configured at \(sseUrl) but not accepting connections",
                    fix: "Start Programa to bring up the local Ultron SSE server."
                ))
            }
        } else {
            checks.append(DoctorCheckResult(
                id: "ultron.sse",
                status: "degraded",
                detail: "No active Ultron SSE URL discovered",
                fix: "Start Programa so the local Ultron SSE server publishes its endpoint."
            ))
        }

        // 6. hooks.integrations
        let installedHooks = Self.detectInstalledHookIntegrations(environment: env)
        if !installedHooks.isEmpty {
            checks.append(DoctorCheckResult(
                id: "hooks.integrations",
                status: "ok",
                detail: "Installed integrations: \(installedHooks.joined(separator: ", "))",
                fix: ""
            ))
        } else {
            checks.append(DoctorCheckResult(
                id: "hooks.integrations",
                status: "degraded",
                detail: "No Programa hook integrations detected (checked Claude, Codex, OpenCode)",
                fix: "Run: programa setup"
            ))
        }

        // 6b. Per-host CLI integration health (detected CLIs only)
        for host in detectHostCLIIntegrations() where host.detected {
            checks.append(DoctorCheckResult(
                id: host.id,
                status: host.installed ? "ok" : "degraded",
                detail: host.detail,
                fix: host.fix
            ))
        }

        // 6c. Per-detected-CLI MCP registration health across all 7 supported CLIs
        let mcpRegistrations = evaluateMCPHostRegistrations()
        for host in mcpRegistrations where host.detected {
            let detail = "\(host.displayName): programa-mcp=\(host.programaMcp.status), browsee-mcp=\(host.browseeMcp.status) (\(host.configPath))"
            let fix = host.status == "ok" ? "" : (host.fix.isEmpty ? "Run: programa setup --yes" : host.fix)
            checks.append(DoctorCheckResult(
                id: "mcp.\(host.id)",
                status: host.status,
                detail: detail,
                fix: fix
            ))
        }

        // 7. worktrees.root
        checks.append(Self.checkWorktreesRoot())

        let overallStatus: String
        if checks.contains(where: { $0.status == "error" }) {
            overallStatus = "error"
        } else if checks.contains(where: { $0.status == "degraded" }) {
            overallStatus = "degraded"
        } else {
            overallStatus = "ok"
        }

        let report = DoctorReport(
            app: "programa",
            version: cliVersion,
            status: overallStatus,
            checks: checks,
            runtime: DoctorRuntimeInfo(
                socketPath: socketPath,
                socketReachable: socketReachable,
                appVersion: appVersion,
                sseUrl: sseUrl,
                sseHealthy: sseHealthy,
                taskQueuePath: queuePath,
                taskQueueCounts: taskCounts,
                activeSeats: activeSeats,
                environment: DoctorEnvironmentInfo(
                    insidePrograma: insidePrograma,
                    workspaceId: workspaceId,
                    surfaceId: surfaceId
                )
            ),
            mcpRegistrations: mcpRegistrations
        )

        if emitJSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(report)
            print(String(decoding: data, as: UTF8.self))
        } else {
            print("Programa Doctor: \(overallStatus.uppercased()) (v\(cliVersion))")
            for check in checks {
                print("  [\(check.status.uppercased())] \(check.id): \(check.detail)")
                if !check.fix.isEmpty {
                    print("    fix: \(check.fix)")
                }
            }
        }

        fflush(stdout)
        if overallStatus == "error" {
            Darwin.exit(1)
        }
    }

    // MARK: - Doctor Helpers

    static func extractAppVersion(from identify: [String: Any]) -> String {
        for key in ["app_version", "version", "server_version"] {
            if let value = identify[key] as? String, !value.isEmpty {
                return value
            }
        }
        for nestedKey in ["app", "server"] {
            if let nested = identify[nestedKey] as? [String: Any],
               let value = nested["version"] as? String, !value.isEmpty {
                return value
            }
        }
        return ""
    }

    static func extractSSEUrl(from capabilities: [String: Any]) -> String? {
        for key in ["sse_url", "sseUrl"] {
            if let value = capabilities[key] as? String, !value.isEmpty {
                return value
            }
        }
        if let ultron = capabilities["ultron"] as? [String: Any] {
            for key in ["sse_url", "sseUrl", "url"] {
                if let value = ultron[key] as? String, !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    private static func applicationSupportDirectory() -> String {
        integrationExpandTilde("~/Library/Application Support")
    }

    private static func candidateBundleIds(preferred: String?, environment: [String: String]) -> [String] {
        var ids: [String] = []
        func appendUnique(_ id: String?) {
            guard let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  !ids.contains(trimmed) else { return }
            ids.append(trimmed)
        }

        appendUnique(environment["PROGRAMA_BUNDLE_ID"])
        appendUnique(preferred)
        appendUnique("com.darkroom.programa")

        let appSupport = applicationSupportDirectory()
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: appSupport) {
            for entry in entries.sorted() where entry.hasPrefix("com.darkroom.programa") {
                appendUnique(entry)
            }
        }
        return ids
    }

    private static func discoverUltronSSEFromDisk(environment: [String: String]) -> UltronSSEDiscovery {
        let appSupport = applicationSupportDirectory()
        let fileManager = FileManager.default

        for bundleId in candidateBundleIds(preferred: nil, environment: environment) {
            let sseFile = ((appSupport as NSString).appendingPathComponent(bundleId) as NSString)
                .appendingPathComponent("ultron-sse.json")
            guard fileManager.fileExists(atPath: sseFile),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: sseFile)),
                  let dict = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
                continue
            }

            let fileBundleId = (dict["bundle_id"] as? String) ?? (dict["bundleId"] as? String) ?? bundleId
            for key in ["sse_url", "sseUrl", "url"] {
                if let value = dict[key] as? String, !value.isEmpty {
                    return UltronSSEDiscovery(url: value, bundleId: fileBundleId)
                }
            }
            if let port = dict["port"] as? Int, port > 0 {
                let host = (dict["host"] as? String) ?? "127.0.0.1"
                return UltronSSEDiscovery(url: "http://\(host):\(port)/events", bundleId: fileBundleId)
            }
        }

        return UltronSSEDiscovery(url: nil, bundleId: nil)
    }

    private static func resolveUltronTaskQueuePath(
        preferredBundleId: String?,
        environment: [String: String]
    ) -> String {
        let appSupport = applicationSupportDirectory()
        let fileManager = FileManager.default
        let candidates = candidateBundleIds(preferred: preferredBundleId, environment: environment)

        for bundleId in candidates {
            let path = ((appSupport as NSString).appendingPathComponent(bundleId) as NSString)
                .appendingPathComponent("ultron-tasks.sqlite")
            if fileManager.fileExists(atPath: path) {
                return path
            }
        }

        let fallbackBundle = candidates.first ?? "com.darkroom.programa"
        return ((appSupport as NSString).appendingPathComponent(fallbackBundle) as NSString)
            .appendingPathComponent("ultron-tasks.sqlite")
    }

    private static func readSQLiteTaskQueueCounts(atPath path: String) -> DoctorTaskQueueCounts? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        let tableQueries = [
            "SELECT state, COUNT(*) FROM ultron_tasks GROUP BY state",
            "SELECT status, COUNT(*) FROM ultron_tasks GROUP BY status",
            "SELECT state, COUNT(*) FROM tasks GROUP BY state",
            "SELECT status, COUNT(*) FROM tasks GROUP BY status",
        ]

        for sql in tableQueries {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                continue
            }
            defer { sqlite3_finalize(stmt) }
            var counts = DoctorTaskQueueCounts()
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 0) {
                    let state = String(cString: cStr)
                    let count = Int(sqlite3_column_int64(stmt, 1))
                    for _ in 0..<max(0, count) {
                        counts.increment(state: state)
                    }
                }
            }
            return counts
        }

        return DoctorTaskQueueCounts()
    }

    private static func probeLoopbackURL(_ rawURL: String, timeoutSeconds: TimeInterval) -> Bool {
        guard let url = URL(string: rawURL),
              let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1" else {
            return false
        }
        let port = url.port ?? (url.scheme == "https" ? 443 : 80)
        guard port > 0, port <= Int(UInt16.max) else { return false }

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        let existingFlags = fcntl(fd, F_GETFL, 0)
        guard existingFlags >= 0, fcntl(fd, F_SETFL, existingFlags | O_NONBLOCK) == 0 else {
            return false
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectResult == 0 {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let timeoutMs = Int32(max(50, min(2000, timeoutSeconds * 1000)))
        guard Darwin.poll(&pfd, 1, timeoutMs) > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
            return false
        }

        var socketError: Int32 = 0
        var errorLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLen) == 0 else {
            return false
        }
        return socketError == 0
    }

    private static func detectInstalledHookIntegrations(environment: [String: String]) -> [String] {
        var installed: [String] = []
        let fileManager = FileManager.default

        // Claude Code: ~/.claude/settings.json (or $CLAUDE_CONFIG_DIR/settings.json)
        let claudeDir = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : integrationExpandTilde($0) }
            ?? integrationExpandTilde("~/.claude")
        let claudeSettings = (claudeDir as NSString).appendingPathComponent("settings.json")
        if fileManager.fileExists(atPath: claudeSettings),
           let content = try? String(contentsOfFile: claudeSettings, encoding: .utf8),
           content.contains("programa claude-hook") {
            installed.append("claude")
        }

        // Codex: ~/.codex/hooks.json or ~/.codex/config.toml (or $CODEX_HOME/...)
        let codexDir = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : integrationExpandTilde($0) }
            ?? integrationExpandTilde("~/.codex")
        let codexHooks = (codexDir as NSString).appendingPathComponent("hooks.json")
        let codexConfig = (codexDir as NSString).appendingPathComponent("config.toml")
        let hasCodexHooks = fileManager.fileExists(atPath: codexHooks)
            && ((try? String(contentsOfFile: codexHooks, encoding: .utf8))?.contains("programa codex-hook") ?? false)
        let hasCodexConfig = fileManager.fileExists(atPath: codexConfig)
            && ((try? String(contentsOfFile: codexConfig, encoding: .utf8))?.contains("programa") ?? false)
        if hasCodexHooks || hasCodexConfig {
            installed.append("codex")
        }

        // OpenCode: ~/.config/opencode/plugins/programa.js (or $OPENCODE_CONFIG_DIR/...)
        let openCodeDir = environment["OPENCODE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : integrationExpandTilde($0) }
            ?? integrationExpandTilde("~/.config/opencode")
        let openCodePlugin = ((openCodeDir as NSString).appendingPathComponent("plugins") as NSString)
            .appendingPathComponent("programa.js")
        let openCodeConfig = (openCodeDir as NSString).appendingPathComponent("opencode.json")
        let hasOpenCodePlugin = fileManager.fileExists(atPath: openCodePlugin)
        let hasOpenCodeConfig = fileManager.fileExists(atPath: openCodeConfig)
            && ((try? String(contentsOfFile: openCodeConfig, encoding: .utf8))?.contains("programa") ?? false)
        if hasOpenCodePlugin || hasOpenCodeConfig {
            installed.append("opencode")
        }

        return installed
    }

    private static func checkWorktreesRoot() -> DoctorCheckResult {
        let fileManager = FileManager.default
        let worktreesRoot = integrationExpandTilde("~/.programa/worktrees")
        let parentDir = integrationExpandTilde("~/.programa")
        let homeDir = integrationExpandTilde("~")

        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: worktreesRoot, isDirectory: &isDir) {
            if isDir.boolValue && fileManager.isWritableFile(atPath: worktreesRoot) {
                return DoctorCheckResult(
                    id: "worktrees.root",
                    status: "ok",
                    detail: "Worktrees root writable at \(worktreesRoot)",
                    fix: ""
                )
            }
            return DoctorCheckResult(
                id: "worktrees.root",
                status: "error",
                detail: "Worktrees root at \(worktreesRoot) is not a writable directory",
                fix: "Ensure \(worktreesRoot) is a writable directory (chmod u+rwx ~/.programa/worktrees)."
            )
        }

        var parentIsDir: ObjCBool = false
        if fileManager.fileExists(atPath: parentDir, isDirectory: &parentIsDir) {
            if parentIsDir.boolValue && fileManager.isWritableFile(atPath: parentDir) {
                return DoctorCheckResult(
                    id: "worktrees.root",
                    status: "degraded",
                    detail: "Worktrees root not yet created at \(worktreesRoot) (parent ~/.programa is writable)",
                    fix: "Run: mkdir -p ~/.programa/worktrees (or run 'programa worktree create')"
                )
            }
            return DoctorCheckResult(
                id: "worktrees.root",
                status: "error",
                detail: "Parent directory \(parentDir) is not writable",
                fix: "Fix permissions on \(parentDir) (chmod u+rwx ~/.programa)."
            )
        }

        if fileManager.isWritableFile(atPath: homeDir) {
            return DoctorCheckResult(
                id: "worktrees.root",
                status: "degraded",
                detail: "Worktrees root not yet created at \(worktreesRoot) (home directory is writable)",
                fix: "Run: mkdir -p ~/.programa/worktrees (or run 'programa worktree create')"
            )
        }

        return DoctorCheckResult(
            id: "worktrees.root",
            status: "error",
            detail: "Cannot create worktrees root at \(worktreesRoot): home directory is not writable",
            fix: "Check permissions on \(homeDir)."
        )
    }
}
