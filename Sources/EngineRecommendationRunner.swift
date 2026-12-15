import Darwin
import Foundation

/// Runs the locally installed Engine routing CLI (`audit-route.ts --explain`) off-main and read-only
/// to produce a live recommendation for the active workspace without starting any provider agent.
enum EngineRecommendationRunner {
    static let defaultTimeout: TimeInterval = 10
    static let localPreviewRevision = "local-preview"
    static let localPreviewTTL: Int64 = 3_600_000

    enum Source: Equatable, Sendable {
        case liveLocalPreview
        case savedPolicyReport(label: String)
    }

    struct Resolved: Equatable, Sendable {
        let report: EngineRecommendation
        let source: Source
        let fileURL: URL?
    }

    enum UnavailableReason: Equatable, Sendable {
        case engineNotInstalled
        case executionFailed
    }

    enum LiveResult: Equatable, Sendable {
        case loaded(Resolved)
        case unavailable(UnavailableReason)
    }

    struct Runtime: Equatable, Sendable {
        let root: URL
        let scriptURL: URL
        let bunfigURL: URL?
    }

    struct Destination: Codable, Equatable, Sendable {
        let harness: String
        let account: String
        let models: [String]
    }

    struct CapacityReading: Codable, Equatable, Sendable {
        let pool: String
        let account: String
        let observedAt: Int64
        let remaining: Double
    }

    struct LocalPreviewPolicy: Encodable, Equatable, Sendable {
        let project: String
        let revision: String
        let profile: String
        let expiresAt: Int64
        let allowed: [Destination]
        let fallback: Bool
    }

    struct LocalPreviewInput: Encodable, Equatable, Sendable {
        let project: String
        let now: Int64
        let performance: Bool
        let available: [Destination]
        let capacity: [CapacityReading]?
        let expectedRevision: String
        let policy: LocalPreviewPolicy
    }

    struct PublicAuditHeader: Equatable, Sendable {
        let project: String
        let revision: String
    }

    private struct CapacityFile: Decodable {
        let capacity: [CapacityReading]
    }

    private struct PublicAuditFile: Decodable {
        struct PolicyHeader: Decodable {
            let revision: String
        }
        let project: String
        let policy: PolicyHeader?
    }

    private static let validPools: Set<String> = ["codex", "claude", "agy-gemini", "agy-claude"]
    private static let knownHarnesses: [String] = ["codex", "claude", "agy"]

    /// Engine v1 standard model catalog per harness.
    static func standardModels(for harness: String) -> [String] {
        switch harness {
        case "codex":
            ["gpt-6.3-astra", "gpt-6.2-sol"]
        case "claude":
            ["claude-opus-5-5", "claude-sonnet-5-5"]
        case "agy":
            [
                "gemini-4-hydrogen-medium",
                "gemini-4-neon-high",
                "claude-opus-5-5-medium",
                "claude-sonnet-5-5-medium",
            ]
        default:
            []
        }
    }

    static func standardDestinations(for harnesses: [String]) -> [Destination] {
        var seen: Set<String> = []
        return harnesses.compactMap { harness in
            let models = standardModels(for: harness)
            guard !models.isEmpty, seen.insert(harness).inserted else { return nil }
            return Destination(harness: harness, account: "current", models: models)
        }
    }

    static func allStandardDestinations() -> [Destination] {
        standardDestinations(for: knownHarnesses)
    }

    /// Strict allowlist for launching a confirmed harness in a workspace split.
    static func launchCommand(for harness: String) -> String? {
        switch harness {
        case "claude", "codex", "agy":
            harness
        default:
            nil
        }
    }

    /// Sanitizes an arbitrary workspace title into a valid Engine `Id` (`^\S+$`, <= 128 UTF-16 chars, no hidden scalars).
    static func sanitizeProjectName(_ raw: String?) -> String {
        guard let raw else { return "workspace" }
        var output = ""
        var pendingDash = false
        for scalar in raw.unicodeScalars {
            if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" {
                if !output.isEmpty { pendingDash = true }
                continue
            }
            if GlobalChatController.hidesText(scalar) { continue }
            if scalar.properties.isWhitespace {
                if !output.isEmpty { pendingDash = true }
                continue
            }
            if pendingDash {
                output.append("-")
                pendingDash = false
            }
            output.unicodeScalars.append(scalar)
            if output.utf16.count >= 128 { break }
        }
        while output.hasSuffix("-") {
            output.removeLast()
        }
        return output.isEmpty ? "workspace" : output
    }

    static func candidateRuntimeRoots(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        let codexHome: URL
        if let rawCodexHome = environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawCodexHome.isEmpty {
            codexHome = URL(fileURLWithPath: rawCodexHome, isDirectory: true)
        } else {
            codexHome = home.appendingPathComponent(".codex", isDirectory: true)
        }
        return [
            home.appendingPathComponent(".claude", isDirectory: true),
            codexHome.appendingPathComponent("darkroom/source", isDirectory: true),
            home.appendingPathComponent(".gemini/config/plugins/darkroom", isDirectory: true),
            home.appendingPathComponent(".gemini/config/cc-settings-runtime", isDirectory: true),
        ]
    }

    static func discoverRuntime(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> Runtime? {
        for root in candidateRuntimeRoots(home: home, environment: environment) {
            let scriptURL = root.appendingPathComponent("src/scripts/audit-route.ts")
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: scriptURL.path, isDirectory: &isDir), !isDir.boolValue else {
                continue
            }
            let bunfigCandidate = root.appendingPathComponent("src/bunfig.toml")
            var bunfigIsDir: ObjCBool = false
            let bunfigURL = (fileManager.fileExists(atPath: bunfigCandidate.path, isDirectory: &bunfigIsDir) && !bunfigIsDir.boolValue)
                ? bunfigCandidate
                : nil
            return Runtime(root: root, scriptURL: scriptURL, bunfigURL: bunfigURL)
        }
        return nil
    }

    static func resolveBun(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        var candidates: [String] = [
            home.appendingPathComponent(".bun/bin/bun").path,
            "/opt/homebrew/bin/bun",
            "/usr/local/bin/bun",
        ]
        if let path = environment["PATH"] {
            candidates.append(contentsOf: path.split(separator: ":").map { "\($0)/bun" })
        }
        var seen: Set<String> = []
        for candidate in candidates where seen.insert(candidate).inserted {
            if fileManager.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }

    static func detectInstalledHarnesses() -> [String] {
        var installed: [String] = []
        if ClaudeProviderUsageFetcher.resolveExecutable(
            named: "codex",
            extraCandidates: ["/Applications/Codex.app/Contents/Resources/codex"]
        ) != nil {
            installed.append("codex")
        }
        if ClaudeProviderUsageFetcher.resolveExecutable(named: "claude") != nil {
            installed.append("claude")
        }
        if ClaudeProviderUsageFetcher.resolveExecutable(named: "agy") != nil {
            installed.append("agy")
        }
        return installed
    }

    static func buildLocalPreviewInput(
        workspaceName: String?,
        now: Int64,
        installedHarnesses: [String],
        capacityReadings: [CapacityReading]
    ) -> LocalPreviewInput {
        let project = sanitizeProjectName(workspaceName)
        let validCapacity = capacityReadings.filter { reading in
            validPools.contains(reading.pool)
                && reading.account == "current"
                && reading.observedAt >= 0
                && reading.observedAt <= now
                && reading.remaining.isFinite
                && (0...100).contains(reading.remaining)
        }
        return LocalPreviewInput(
            project: project,
            now: now,
            performance: false,
            available: standardDestinations(for: installedHarnesses),
            capacity: validCapacity.isEmpty ? nil : validCapacity,
            expectedRevision: localPreviewRevision,
            policy: LocalPreviewPolicy(
                project: project,
                revision: localPreviewRevision,
                profile: "approved-cloud",
                expiresAt: now + localPreviewTTL,
                allowed: allStandardDestinations(),
                fallback: true
            )
        )
    }

    static func encodeLocalPreviewInput(_ input: LocalPreviewInput) -> Data? {
        try? JSONEncoder().encode(input)
    }

    static func readCapacityReadings(
        in directory: URL = EngineRecommendation.defaultDirectory,
        now: Int64
    ) -> [CapacityReading] {
        let url = directory.appendingPathComponent("programa-capacity.json")
        guard let data = readSmallLocalFile(at: url),
              let decoded = try? JSONDecoder().decode(CapacityFile.self, from: data) else {
            return []
        }
        return decoded.capacity.filter { reading in
            validPools.contains(reading.pool)
                && reading.account == "current"
                && reading.observedAt >= 0
                && reading.observedAt <= now
                && reading.remaining.isFinite
                && (0...100).contains(reading.remaining)
        }
    }

    static func readPublicAuditHeader(
        in directory: URL = EngineRecommendation.defaultDirectory
    ) -> PublicAuditHeader? {
        let url = directory.appendingPathComponent("public-audit.json")
        guard let data = readSmallLocalFile(at: url),
              let decoded = try? JSONDecoder().decode(PublicAuditFile.self, from: data),
              let revision = decoded.policy?.revision,
              isSafeCLIIdentifier(decoded.project),
              isSafeCLIIdentifier(revision) else {
            return nil
        }
        return PublicAuditHeader(project: decoded.project, revision: revision)
    }

    /// Parses stdout from `audit-route.ts --explain`. Exit code `2` is valid JSON for `outcome: "manual"`.
    static func parseCLIOutput(stdout: Data, exitCode: Int32, now: Int64) -> EngineRecommendation? {
        guard exitCode == 0 || exitCode == 2 else { return nil }
        guard let rawText = String(data: stdout, encoding: .utf8) else { return nil }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return EngineRecommendation.parse(Data(trimmed.utf8), now: now)
    }

    static func runLive(
        workspaceName: String?,
        engineDirectory: URL = EngineRecommendation.defaultDirectory,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        installedHarnesses: [String]? = nil,
        timeout: TimeInterval = defaultTimeout
    ) -> LiveResult {
        guard let runtime = discoverRuntime(home: home, environment: environment),
              let bunURL = resolveBun(home: home, environment: environment) else {
            return .unavailable(.engineNotInstalled)
        }

        // 1. Prefer ~/.engine/public-audit.json when present and valid.
        if let header = readPublicAuditHeader(in: engineDirectory) {
            var args = ["--no-env-file"]
            if let bunfig = runtime.bunfigURL {
                args.append("--config=\(bunfig.path)")
            }
            args.append(contentsOf: [runtime.scriptURL.path, "--explain", header.project, header.revision])
            if let output = runProcess(executable: bunURL, arguments: args, stdinData: nil, timeout: timeout) {
                let decodeNow = Int64(Date.now.timeIntervalSince1970 * 1000)
                if let report = parseCLIOutput(stdout: output.stdout, exitCode: output.exitCode, now: decodeNow) {
                    return .loaded(Resolved(
                        report: report,
                        source: .savedPolicyReport(label: "public-audit.json"),
                        fileURL: engineDirectory.appendingPathComponent("public-audit.json")
                    ))
                }
            }
        }

        // 2. Otherwise build a safe local preview input from workspace name + live capacity + installed harnesses.
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        let harnesses = installedHarnesses ?? detectInstalledHarnesses()
        let capacity = readCapacityReadings(in: engineDirectory, now: now)
        let input = buildLocalPreviewInput(
            workspaceName: workspaceName,
            now: now,
            installedHarnesses: harnesses,
            capacityReadings: capacity
        )
        guard let stdinData = encodeLocalPreviewInput(input) else {
            return .unavailable(.executionFailed)
        }
        var args = ["--no-env-file"]
        if let bunfig = runtime.bunfigURL {
            args.append("--config=\(bunfig.path)")
        }
        args.append(contentsOf: [runtime.scriptURL.path, "--explain"])
        guard let output = runProcess(executable: bunURL, arguments: args, stdinData: stdinData, timeout: timeout) else {
            return .unavailable(.executionFailed)
        }
        let decodeNow = max(now, Int64(Date.now.timeIntervalSince1970 * 1000))
        guard let report = parseCLIOutput(stdout: output.stdout, exitCode: output.exitCode, now: decodeNow),
              report.project == input.project, report.revision == input.expectedRevision else {
            return .unavailable(.executionFailed)
        }
        return .loaded(Resolved(report: report, source: .liveLocalPreview, fileURL: nil))
    }

    private struct ProcessOutput {
        let stdout: Data
        let exitCode: Int32
    }

    private static func runProcess(
        executable: URL,
        arguments: [String],
        stdinData: Data?,
        timeout: TimeInterval
    ) -> ProcessOutput? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdinPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = stdinPipe

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            done.signal()
        }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            try? stdinPipe.fileHandleForWriting.close()
            return nil
        }

        final class DataBox: @unchecked Sendable {
            var data = Data()
        }
        let stdoutBox = DataBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            _ = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        if let stdinData {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: stdinData)
        }
        try? stdinPipe.fileHandleForWriting.close()

        let waitResult = done.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 1)
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            return nil
        }

        _ = group.wait(timeout: .now() + 2)
        return ProcessOutput(stdout: stdoutBox.data, exitCode: process.terminationStatus)
    }

    private static func isSafeCLIIdentifier(_ value: String) -> Bool {
        !value.isEmpty
            && !value.hasPrefix("-")
            && value.utf16.count <= 256
            && !value.unicodeScalars.contains {
                $0.properties.isWhitespace || GlobalChatController.hidesText($0)
            }
    }

    private static func readSmallLocalFile(at url: URL) -> Data? {
        guard url.isFileURL, (url.host ?? "").isEmpty else { return nil }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0,
              info.st_size <= EngineRecommendation.maximumBytes,
              let bytes = try? handle.read(upToCount: EngineRecommendation.maximumBytes + 1),
              bytes.count == info.st_size else {
            return nil
        }
        return bytes
    }
}
