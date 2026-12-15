import CryptoKit
import Darwin
import Foundation
import Security

/// Result of probing a local provider CLI for active signed-in account identity.
/// Stores only an ephemeral per-session HMAC-SHA256 fingerprint and verified executable path — never raw account identifiers.
enum EngineAccountEvidence: Equatable, Sendable {
    case verified(harness: String, fingerprint: String, observedAt: Int64, executablePath: String? = nil)
    case unauthenticated(harness: String)
    case notInstalled(harness: String)
    case unverifiable(harness: String)

    var harness: String {
        switch self {
        case .verified(let harness, _, _, _),
             .unauthenticated(let harness),
             .notInstalled(let harness),
             .unverifiable(let harness):
            harness
        }
    }
}

/// Ephemeral in-memory account binding captured when the user explicitly confirms a seat.
/// Never persisted to disk, copied into handoff JSON, or written to logs.
struct EngineAccountBinding: Equatable, Sendable {
    let harness: String
    let fingerprint: String
    let observedAt: Int64
    let executablePath: String?
}

/// Verified launch command produced only after policy re-validation and pre-dispatch account re-check.
struct EngineVerifiedLaunchCommand: Equatable, Sendable {
    let harness: String
    let model: String
    let command: String
    let executablePath: String
    let shellInvocation: String
    let expectedAccount: String
    let policyProfile: String
    let recommendationRevision: String
    let binding: EngineAccountBinding
}

/// Fail-closed refusal reasons preventing unverified or mismatched launches.
/// Messages never include raw account identifiers or provider credential details.
enum EngineLaunchRefusal: Error, Equatable, Sendable {
    case expiredPolicy
    case stalePolicyOrReading
    case invalidHandoff
    case silentFallbackForbidden
    case previewOnlySeatBlocked
    case unsupportedSeat(harness: String, model: String)
    case notInstalled(harness: String)
    case unauthenticated(harness: String)
    case unverifiableAccount(harness: String)
    case staleAccountEvidence(harness: String)
    case accountIdentityMismatch(harness: String)
    case dispatchFailed

    var userMessage: String {
        switch self {
        case .expiredPolicy:
            String(
                localized: "sidebar.usage.recommendation.launch.refused.expiredPolicy",
                defaultValue: "Launch blocked: the project policy expired. Refresh Engine routing before launching."
            )
        case .stalePolicyOrReading:
            String(
                localized: "sidebar.usage.recommendation.launch.refused.stalePolicy",
                defaultValue: "Launch blocked: the recommendation or quota reading is stale. Refresh before launching."
            )
        case .invalidHandoff:
            String(
                localized: "sidebar.usage.recommendation.launch.refused.invalidHandoff",
                defaultValue: "Launch blocked: the confirmed seat no longer matches the current policy recommendation."
            )
        case .silentFallbackForbidden:
            String(
                localized: "sidebar.usage.recommendation.launch.refused.silentFallback",
                defaultValue: "Launch blocked: silent fallback is disabled. Confirm a fresh recommendation before launching."
            )
        case .previewOnlySeatBlocked:
            String(
                localized: "sidebar.usage.recommendation.launch.refused.previewOnly",
                defaultValue: "Launch blocked: preview-only and named-account seats cannot be launched automatically because the installed CLI cannot verify named accounts."
            )
        case .unsupportedSeat:
            String(
                localized: "sidebar.usage.recommendation.launch.refused.unsupportedSeat",
                defaultValue: "Launch blocked: the confirmed harness or model is not supported for workspace launch."
            )
        case .notInstalled(let harness):
            String.localizedStringWithFormat(
                String(
                    localized: "sidebar.usage.recommendation.launch.refused.notInstalled",
                    defaultValue: "Launch blocked: the %@ CLI is not installed. Install it and re-confirm before launching."
                ),
                EngineAccountProbe.displayName(for: harness)
            )
        case .unauthenticated(let harness):
            String.localizedStringWithFormat(
                String(
                    localized: "sidebar.usage.recommendation.launch.refused.unauthenticated",
                    defaultValue: "Launch blocked: %@ is installed, but no account is signed in. Sign in and re-confirm."
                ),
                EngineAccountProbe.displayName(for: harness)
            )
        case .unverifiableAccount(let harness):
            String.localizedStringWithFormat(
                String(
                    localized: "sidebar.usage.recommendation.launch.refused.unverifiable",
                    defaultValue: "Launch blocked: the installed %@ CLI could not prove which account is signed in. Executable availability alone is not enough."
                ),
                EngineAccountProbe.displayName(for: harness)
            )
        case .staleAccountEvidence(let harness):
            String.localizedStringWithFormat(
                String(
                    localized: "sidebar.usage.recommendation.launch.refused.staleAccount",
                    defaultValue: "Launch blocked: account identity verification for %@ expired before launch. Re-confirm and try again."
                ),
                EngineAccountProbe.displayName(for: harness)
            )
        case .accountIdentityMismatch(let harness):
            String.localizedStringWithFormat(
                String(
                    localized: "sidebar.usage.recommendation.launch.refused.mismatch",
                    defaultValue: "Launch blocked: the signed-in %@ account changed after confirmation. Re-confirm the active account before launching."
                ),
                EngineAccountProbe.displayName(for: harness)
            )
        case .dispatchFailed:
            String(
                localized: "sidebar.usage.recommendation.launch.refused.dispatchFailed",
                defaultValue: "Could not open a terminal split in the active workspace."
            )
        }
    }
}

/// Read-only local provider account identity prober matching Engine's OSS-393 contract
/// (`claude auth status --json`, `codex app-server` `account/read`, `agy login --status`).
/// Distinguishes missing executables from signed-out and unverifiable account states, and
/// binds identities using ephemeral per-session HMAC-SHA256 fingerprints.
final class EngineAccountProbe: Sendable {
    static let shared = EngineAccountProbe()

    static let evidenceFreshnessMs: Int64 = 10_000
    static let evidenceMaxFutureSkewMs: Int64 = 5_000
    static let defaultTimeout: TimeInterval = 5.0
    static let maxProbeBytes = 64 * 1024

    private static let fingerprintDomain = "engine-audit-account-v1"
    private static let claudeUserKeys = ["accountId", "email", "userId"]
    private static let claudeContextKeys = ["orgId", "organizationId"]
    private static let codexUserKeys = ["accountId", "email", "subject", "userId"]
    private static let codexContextKeys = ["orgId", "organizationId", "planType", "type"]
    private static let agyUserKeys = ["accountId", "email", "userId"]
    private static let agyContextKeys = ["orgId", "organizationId", "projectId"]

    private static let agySignedOutStatuses: Set<String> = [
        "logged_out",
        "not_logged_in",
        "signed_out",
        "not_signed_in",
        "not_authenticated",
        "unauthenticated",
    ]
    private static let agySignedInStatuses: Set<String> = [
        "logged_in",
        "signed_in",
        "authenticated",
    ]
    private static let agyKVUserKeyMap: [String: String] = [
        "email": "email",
        "accountid": "accountId",
        "userid": "userId",
    ]
    private static let agyKVContextKeyMap: [String: String] = [
        "orgid": "orgId",
        "organizationid": "organizationId",
        "projectid": "projectId",
    ]
    private static let providerCredentialEnvKeys: [String] = [
        "ANTHROPIC_API_KEY",
        "OPENAI_API_KEY",
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "CLAUDE_API_KEY",
        "CODEX_API_KEY",
    ]
    private static let sensitiveEnvKeys: Set<String> = Set(providerCredentialEnvKeys).union([
        "AWS_SECRET_ACCESS_KEY",
        "AWS_SESSION_TOKEN",
        "GH_TOKEN",
        "GITHUB_TOKEN",
        "LINEAR_API_KEY",
        "DARKY_TOKEN",
    ])

    let sessionKey: Data

    init(sessionKey: Data? = nil) {
        if let sessionKey, !sessionKey.isEmpty {
            self.sessionKey = sessionKey
        } else {
            var bytes = Data(count: 32)
            _ = bytes.withUnsafeMutableBytes { buffer in
                SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
            }
            self.sessionKey = bytes
        }
    }

    static func displayName(for harness: String) -> String {
        switch harness {
        case "codex": "Codex"
        case "claude": "Claude Code"
        case "agy": "Antigravity"
        default: harness
        }
    }

    static func providerFamily(for harness: String) -> String? {
        switch harness {
        case "claude": "claude"
        case "codex": "codex"
        case "agy": "gemini"
        default: nil
        }
    }

    static func fingerprint(harness: String, fields: [String: String], key: Data) -> String? {
        guard let family = providerFamily(for: harness), !fields.isEmpty else { return nil }
        let sortedPairs = fields.keys.sorted().map { [$0, fields[$0] ?? ""] }
        guard let canonicalData = try? JSONSerialization.data(
            withJSONObject: sortedPairs,
            options: [.withoutEscapingSlashes]
        ),
              let canonical = String(data: canonicalData, encoding: .utf8) else {
            return nil
        }
        let material = "\(fingerprintDomain)\0\(family)\0\(canonical)"
        let symmetricKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(material.utf8), using: symmetricKey)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprintsEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard !left.isEmpty, left.count == right.count else { return false }
        var diff: UInt8 = 0
        for index in 0..<left.count {
            diff |= left[index] ^ right[index]
        }
        return diff == 0
    }

    static func isSafeExecutablePath(_ path: String, expectedCommand: String) -> Bool {
        guard path.hasPrefix("/"),
              path.utf8.count <= 1024,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == "\0" }) else {
            return false
        }
        let baseName = URL(fileURLWithPath: path).lastPathComponent
        return baseName == expectedCommand
    }

    /// Builds a shell-safe launch line that strips provider API-key overrides from the shell environment
    /// and invokes the exact verified CLI executable path rather than letting PATH re-resolve another binary.
    static func shellInvocation(executablePath: String, expectedCommand: String) -> String? {
        guard isSafeExecutablePath(executablePath, expectedCommand: expectedCommand) else { return nil }
        let quotedPath = "'" + executablePath.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
        let unsets = providerCredentialEnvKeys.map { "-u \($0)" }.joined(separator: " ")
        return "env \(unsets) \(quotedPath)"
    }

    static func verifyEvidence(
        harness: String,
        evidence: EngineAccountEvidence,
        now: Int64,
        expectedFingerprint: String? = nil,
        expectedExecutablePath: String? = nil
    ) -> Result<EngineAccountBinding, EngineLaunchRefusal> {
        guard evidence.harness == harness else {
            return .failure(.unverifiableAccount(harness: harness))
        }
        switch evidence {
        case .notInstalled:
            return .failure(.notInstalled(harness: harness))
        case .unauthenticated:
            return .failure(.unauthenticated(harness: harness))
        case .unverifiable:
            return .failure(.unverifiableAccount(harness: harness))
        case .verified(_, let fingerprint, let observedAt, let executablePath):
            let trimmed = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return .failure(.unverifiableAccount(harness: harness))
            }
            guard observedAt >= 0,
                  now - observedAt <= evidenceFreshnessMs,
                  observedAt <= now + evidenceMaxFutureSkewMs else {
                return .failure(.staleAccountEvidence(harness: harness))
            }
            if let expectedFingerprint, !fingerprintsEqual(trimmed, expectedFingerprint) {
                return .failure(.accountIdentityMismatch(harness: harness))
            }
            if let expectedExecutablePath,
               let executablePath,
               expectedExecutablePath != executablePath {
                return .failure(.accountIdentityMismatch(harness: harness))
            }
            return .success(EngineAccountBinding(
                harness: harness,
                fingerprint: trimmed,
                observedAt: observedAt,
                executablePath: executablePath
            ))
        }
    }

    /// Parses `claude auth status --json` output using Engine's OSS-393 rules.
    static func parseClaudeStatus(
        stdout: String,
        exitCode: Int32?,
        key: Data,
        now: Int64,
        executablePath: String? = nil
    ) -> EngineAccountEvidence {
        guard let data = stdout.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let loggedIn = boolValue(parsed["loggedIn"]) else {
            return .unverifiable(harness: "claude")
        }
        if !loggedIn {
            return .unauthenticated(harness: "claude")
        }
        guard exitCode == 0 else {
            return .unverifiable(harness: "claude")
        }
        let nested = parsed["account"] as? [String: Any]
        var fields = extractFields(from: parsed, keys: claudeUserKeys, fallback: nested)
        guard !fields.isEmpty else {
            return .unverifiable(harness: "claude")
        }
        for (k, v) in extractFields(from: parsed, keys: claudeContextKeys, fallback: nested) {
            fields[k] = v
        }
        guard let digest = fingerprint(harness: "claude", fields: fields, key: key) else {
            return .unverifiable(harness: "claude")
        }
        return .verified(harness: "claude", fingerprint: digest, observedAt: now, executablePath: executablePath)
    }

    /// Parses a Codex `app-server` JSON-RPC `account/read` response object.
    static func parseCodexAccountResponse(
        message: [String: Any],
        key: Data,
        now: Int64,
        executablePath: String? = nil
    ) -> EngineAccountEvidence {
        guard message["error"] == nil,
              let result = message["result"] as? [String: Any] else {
            return .unverifiable(harness: "codex")
        }
        if result["account"] is NSNull {
            return .unauthenticated(harness: "codex")
        }
        guard let account = result["account"] as? [String: Any] else {
            return .unverifiable(harness: "codex")
        }
        var fields = extractFields(from: account, keys: codexUserKeys)
        guard !fields.isEmpty else {
            return .unverifiable(harness: "codex")
        }
        for (k, v) in extractFields(from: account, keys: codexContextKeys) {
            fields[k] = v
        }
        guard let digest = fingerprint(harness: "codex", fields: fields, key: key) else {
            return .unverifiable(harness: "codex")
        }
        return .verified(harness: "codex", fingerprint: digest, observedAt: now, executablePath: executablePath)
    }

    /// Parses `agy login --status` output (JSON or key-value text) using Engine's OSS-393 rules.
    static func parseAgyStatus(
        stdout: String,
        stderr: String,
        exitCode: Int32?,
        key: Data,
        now: Int64,
        executablePath: String? = nil
    ) -> EngineAccountEvidence {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") {
            guard let data = trimmed.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .unverifiable(harness: "agy")
            }
            return parseAgyJSON(parsed, exitCode: exitCode, key: key, now: now, executablePath: executablePath)
        }
        return parseAgyKeyValue(stdout: stdout, stderr: stderr, exitCode: exitCode, key: key, now: now, executablePath: executablePath)
    }

    private static func parseAgyJSON(
        _ parsed: [String: Any],
        exitCode: Int32?,
        key: Data,
        now: Int64,
        executablePath: String?
    ) -> EngineAccountEvidence {
        let normalizedStatus = (parsed["status"] as? String).map(normalizeStatus)
        if boolValue(parsed["loggedIn"]) == false
            || boolValue(parsed["authenticated"]) == false
            || (normalizedStatus.map { agySignedOutStatuses.contains($0) } ?? false) {
            return .unauthenticated(harness: "agy")
        }
        guard exitCode == 0 else { return .unverifiable(harness: "agy") }
        let signedIn = boolValue(parsed["loggedIn"]) == true
            || boolValue(parsed["authenticated"]) == true
            || (normalizedStatus.map { agySignedInStatuses.contains($0) } ?? false)
        guard signedIn else { return .unverifiable(harness: "agy") }
        let nested = parsed["account"] as? [String: Any]
        var fields = extractFields(from: parsed, keys: agyUserKeys, fallback: nested)
        guard !fields.isEmpty else { return .unverifiable(harness: "agy") }
        for (k, v) in extractFields(from: parsed, keys: agyContextKeys, fallback: nested) {
            fields[k] = v
        }
        guard let digest = fingerprint(harness: "agy", fields: fields, key: key) else {
            return .unverifiable(harness: "agy")
        }
        return .verified(harness: "agy", fingerprint: digest, observedAt: now, executablePath: executablePath)
    }

    private static func parseAgyKeyValue(
        stdout: String,
        stderr: String,
        exitCode: Int32?,
        key: Data,
        now: Int64,
        executablePath: String?
    ) -> EngineAccountEvidence {
        let combined = "\(stdout)\n\(stderr)"
        var sawSignedOut = matchesSignedOutPhrase(combined)
        var sawSignedIn = false
        var userFields: [String: String] = [:]
        var contextFields: [String: String] = [:]

        for rawLine in stdout.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if matchesSignedOutPhrase(line) {
                sawSignedOut = true
                continue
            }
            if let (rawKey, rawValue) = splitKeyValue(line) {
                let compactKey = rawKey.lowercased().filter { $0.isLetter || $0.isNumber }
                let lowerValue = rawValue.lowercased()
                if compactKey == "loggedin" || compactKey == "authenticated" {
                    if lowerValue == "false" { sawSignedOut = true }
                    else if lowerValue == "true" { sawSignedIn = true }
                    continue
                }
                if compactKey == "status" {
                    let normalized = normalizeStatus(rawValue)
                    if agySignedOutStatuses.contains(normalized) || matchesSignedOutPhrase(rawValue) {
                        sawSignedOut = true
                    } else if agySignedInStatuses.contains(normalized) {
                        sawSignedIn = true
                    }
                    continue
                }
                if compactKey == "loggedinas" || compactKey == "signedinas" {
                    if isSimpleEmail(rawValue), userFields["email"] == nil {
                        userFields["email"] = rawValue
                        sawSignedIn = true
                    }
                    continue
                }
                if let userKey = agyKVUserKeyMap[compactKey], !rawValue.isEmpty, userFields[userKey] == nil {
                    userFields[userKey] = rawValue
                    continue
                }
                if let contextKey = agyKVContextKeyMap[compactKey], !rawValue.isEmpty, contextFields[contextKey] == nil {
                    contextFields[contextKey] = rawValue
                }
            } else if matchesAnchoredSignedInLine(line) {
                sawSignedIn = true
            }
        }

        if sawSignedOut { return .unauthenticated(harness: "agy") }
        guard exitCode == 0, sawSignedIn, !userFields.isEmpty else {
            return .unverifiable(harness: "agy")
        }
        for (k, v) in contextFields {
            userFields[k] = v
        }
        guard let digest = fingerprint(harness: "agy", fields: userFields, key: key) else {
            return .unverifiable(harness: "agy")
        }
        return .verified(harness: "agy", fingerprint: digest, observedAt: now, executablePath: executablePath)
    }

    /// Probes the local provider CLI synchronously (call from a background queue/task, never main thread).
    func probe(
        harness: String,
        timeout: TimeInterval = defaultTimeout,
        now: () -> Int64 = { Int64(Date.now.timeIntervalSince1970 * 1000) }
    ) -> EngineAccountEvidence {
        guard EngineRecommendationRunner.launchCommand(for: harness) != nil else {
            return .unverifiable(harness: harness)
        }
        guard let executableURL = resolveExecutable(for: harness) else {
            return .notInstalled(harness: harness)
        }
        switch harness {
        case "claude":
            return probeClaude(executable: executableURL, timeout: timeout, now: now)
        case "codex":
            return probeCodex(executable: executableURL, timeout: timeout, now: now)
        case "agy":
            return probeAgy(executable: executableURL, timeout: timeout, now: now)
        default:
            return .unverifiable(harness: harness)
        }
    }

    private func resolveExecutable(for harness: String) -> URL? {
        switch harness {
        case "codex":
            ClaudeProviderUsageFetcher.resolveExecutable(
                named: "codex",
                extraCandidates: ["/Applications/Codex.app/Contents/Resources/codex"]
            )
        case "claude":
            ClaudeProviderUsageFetcher.resolveExecutable(named: "claude")
        case "agy":
            ClaudeProviderUsageFetcher.resolveExecutable(named: "agy")
        default:
            nil
        }
    }

    private func sanitizedEnvironment(extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in Self.sensitiveEnvKeys {
            env.removeValue(forKey: key)
        }
        for (k, v) in extra {
            env[k] = v
        }
        return env
    }

    private func probeClaude(executable: URL, timeout: TimeInterval, now: () -> Int64) -> EngineAccountEvidence {
        guard let result = runBoundedProcess(
            executable: executable,
            arguments: ["auth", "status", "--json"],
            environment: sanitizedEnvironment(),
            timeout: timeout
        ) else {
            return .unverifiable(harness: "claude")
        }
        if result.timedOut || result.exceededCap {
            return .unverifiable(harness: "claude")
        }
        return Self.parseClaudeStatus(
            stdout: result.stdout,
            exitCode: result.exitCode,
            key: sessionKey,
            now: now(),
            executablePath: executable.path
        )
    }

    private func probeAgy(executable: URL, timeout: TimeInterval, now: () -> Int64) -> EngineAccountEvidence {
        guard let result = runBoundedProcess(
            executable: executable,
            arguments: ["login", "--status"],
            environment: sanitizedEnvironment(extra: [
                "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
                "BROWSER": "false",
            ]),
            timeout: timeout
        ) else {
            return .unverifiable(harness: "agy")
        }
        if result.timedOut || result.exceededCap {
            return .unverifiable(harness: "agy")
        }
        return Self.parseAgyStatus(
            stdout: result.stdout,
            stderr: result.stderr,
            exitCode: result.exitCode,
            key: sessionKey,
            now: now(),
            executablePath: executable.path
        )
    }

    func probeCodex(executable: URL, timeout: TimeInterval, now: () -> Int64) -> EngineAccountEvidence {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["app-server"]
        process.environment = sanitizedEnvironment()

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            return .unverifiable(harness: "codex")
        }

        final class ResultBox: @unchecked Sendable {
            var responseMessage: [String: Any]?
        }
        let box = ResultBox()
        let finished = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .userInitiated).async {
            defer { finished.signal() }
            let writer = stdinPipe.fileHandleForWriting
            let reader = stdoutPipe.fileHandleForReading

            func writeJSON(_ payload: [String: Any]) -> Bool {
                guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return false }
                var line = data
                line.append(0x0A)
                do {
                    try writer.write(contentsOf: line)
                    return true
                } catch {
                    return false
                }
            }

            guard writeJSON([
                "jsonrpc": "2.0",
                "id": 0,
                "method": "initialize",
                "params": ["clientInfo": ["name": "programa-engine-launch", "version": "1.0.0"]],
            ]) else {
                return
            }

            var awaitingInit = true
            var totalBytes = 0
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)

            // The server waits for our next request after each short reply. Reading
            // up to a fixed count with FileHandle can wait for that count or EOF.
            while true {
                let count = Darwin.read(reader.fileDescriptor, &chunk, chunk.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return }
                totalBytes += count
                if totalBytes > Self.maxProbeBytes { return }
                buffer.append(contentsOf: chunk.prefix(count))

                while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
                    buffer.removeSubrange(buffer.startIndex...newlineIndex)
                    guard let lineText = String(data: lineData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                          !lineText.isEmpty else {
                        continue
                    }
                    guard let obj = try? JSONSerialization.jsonObject(with: Data(lineText.utf8)) as? [String: Any] else {
                        return
                    }
                    let idNumber = obj["id"] as? Int
                    if awaitingInit {
                        guard idNumber == 0 else { continue }
                        if obj["error"] != nil { return }
                        awaitingInit = false
                        guard writeJSON(["jsonrpc": "2.0", "method": "initialized"]),
                              writeJSON([
                                  "jsonrpc": "2.0",
                                  "id": 1,
                                  "method": "account/read",
                                  "params": ["refreshToken": false],
                              ]) else {
                            return
                        }
                        continue
                    }
                    if idNumber == 1 {
                        box.responseMessage = obj
                        return
                    }
                }
            }
        }

        let waitResult = finished.wait(timeout: .now() + timeout)
        try? stdinPipe.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            let exitDeadline = Date().addingTimeInterval(0.5)
            while process.isRunning && Date() < exitDeadline {
                usleep(20_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        try? stdoutPipe.fileHandleForReading.close()
        guard waitResult != .timedOut, let responseMessage = box.responseMessage else {
            return .unverifiable(harness: "codex")
        }
        return Self.parseCodexAccountResponse(
            message: responseMessage,
            key: sessionKey,
            now: now(),
            executablePath: executable.path
        )
    }

    private struct BoundedProcessResult {
        let stdout: String
        let stderr: String
        let exitCode: Int32
        let timedOut: Bool
        let exceededCap: Bool
    }

    private func runBoundedProcess(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) -> BoundedProcessResult? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            return nil
        }

        final class CaptureBox: @unchecked Sendable {
            var data = Data()
            var exceeded = false
        }
        let stdoutBox = CaptureBox()
        let stderrBox = CaptureBox()
        let group = DispatchGroup()

        func drain(_ handle: FileHandle, into box: CaptureBox) {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                while true {
                    let chunk = (try? handle.read(upToCount: 4096)) ?? Data()
                    if chunk.isEmpty { break }
                    if box.data.count + chunk.count > Self.maxProbeBytes {
                        box.exceeded = true
                        if process.isRunning { process.terminate() }
                        break
                    }
                    box.data.append(chunk)
                }
            }
        }

        drain(stdoutPipe.fileHandleForReading, into: stdoutBox)
        drain(stderrPipe.fileHandleForReading, into: stderrBox)

        let waitResult = done.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            if process.isRunning {
                process.terminate()
                if done.wait(timeout: .now() + 0.5) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            return BoundedProcessResult(stdout: "", stderr: "", exitCode: -1, timedOut: true, exceededCap: false)
        }

        let drainResult = group.wait(timeout: .now() + 1.0)
        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()
        guard drainResult == .success else {
            // Fail closed without reading capture buffers if a descendant kept a pipe open.
            return BoundedProcessResult(stdout: "", stderr: "", exitCode: -1, timedOut: true, exceededCap: false)
        }

        return BoundedProcessResult(
            stdout: String(data: stdoutBox.data, encoding: .utf8) ?? "",
            stderr: String(data: stderrBox.data, encoding: .utf8) ?? "",
            exitCode: process.terminationStatus,
            timedOut: false,
            exceededCap: stdoutBox.exceeded || stderrBox.exceeded
        )
    }

    // MARK: - Helpers

    private static func boolValue(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return nil
        }
        return number.boolValue
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let text = raw as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func extractFields(
        from source: [String: Any],
        keys: [String],
        fallback: [String: Any]? = nil
    ) -> [String: String] {
        var out: [String: String] = [:]
        for key in keys {
            if let value = nonEmptyString(source[key]) ?? fallback.flatMap({ nonEmptyString($0[key]) }) {
                out[key] = value
            }
        }
        return out
    }

    private static func normalizeStatus(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: #"[\s-]+"#, with: "_", options: .regularExpression)
    }

    private static func matchesSignedOutPhrase(_ text: String) -> Bool {
        text.range(
            of: #"\b(?:not(?:\s+yet)?\s+(?:logged[ -]?in|signed[ -]?in|authenticated)|logged[ -]?out|signed[ -]?out|unauthenticated)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func matchesAnchoredSignedInLine(_ line: String) -> Bool {
        line.range(
            of: #"^(?:logged[ -]?in|signed[ -]?in|authenticated)(?:\s+as\s+\S+)?$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func splitKeyValue(_ line: String) -> (String, String)? {
        guard let range = line.range(of: #"^([A-Za-z][A-Za-z0-9 _-]{0,40})\s*[:=]\s*(.+)$"#, options: .regularExpression) else {
            return nil
        }
        let matched = String(line[range])
        guard let sepIndex = matched.firstIndex(where: { $0 == ":" || $0 == "=" }) else {
            return nil
        }
        let key = matched[..<sepIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        let value = matched[matched.index(after: sepIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !value.isEmpty else { return nil }
        return (key, value)
    }

    private static func isSimpleEmail(_ text: String) -> Bool {
        text.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil
    }
}

/// Coordinates fail-closed seat confirmation and account-bound launch re-verification on macOS.
/// Never falls back silently to another harness, model, or account, and never invokes `dispatch`
/// unless policy freshness, handoff integrity, and live account identity all pass immediately before launch.
enum EngineConfirmedLauncher {
    typealias ProbeClosure = (String) -> EngineAccountEvidence

    struct ConfirmationOutcome: Equatable, Sendable {
        let handoff: EngineRecommendation.LaunchHandoff
        let bindings: [EngineRecommendation.Stage: EngineAccountBinding]
        let launchBlockedReason: EngineLaunchRefusal?

        var primaryBinding: EngineAccountBinding? {
            handoff.seats.first.flatMap { bindings[$0.stage] }
        }
    }

    /// Confirms the current recommendation and captures ephemeral account bindings for every required seat
    /// when launchable (`outcome == .review`, `expectedAccount == "current"`). Preview-only or unverifiable
    /// seats still produce a non-executing handoff summary while surfacing the exact launch refusal.
    static func confirmAndBind(
        report: EngineRecommendation,
        at now: Int64,
        probe: ProbeClosure = { EngineAccountProbe.shared.probe(harness: $0) }
    ) -> Result<ConfirmationOutcome, EngineLaunchRefusal> {
        confirmAndBind(report: report, clock: { now }, probe: probe)
    }

    static func confirmAndBind(
        report: EngineRecommendation,
        clock: () -> Int64,
        probe: ProbeClosure = { EngineAccountProbe.shared.probe(harness: $0) }
    ) -> Result<ConfirmationOutcome, EngineLaunchRefusal> {
        let startNow = clock()
        if let policyRefusal = policyRefusal(for: report, at: startNow) {
            return .failure(policyRefusal)
        }
        guard let handoff = report.confirmSelection(at: startNow),
              !handoff.seats.isEmpty else {
            return .failure(.invalidHandoff)
        }
        guard handoff.outcome == .review,
              handoff.seats.allSatisfy({ $0.expectedAccount == "current" }) else {
            return .success(ConfirmationOutcome(
                handoff: handoff,
                bindings: [:],
                launchBlockedReason: .previewOnlySeatBlocked
            ))
        }

        var bindings: [EngineRecommendation.Stage: EngineAccountBinding] = [:]
        var cachedByHarness: [String: EngineAccountBinding] = [:]
        for seat in handoff.seats {
            guard let expectedCommand = EngineRecommendationRunner.launchCommand(for: seat.harness),
                  EngineRecommendationRunner.standardModels(for: seat.harness).contains(seat.model) else {
                return .success(ConfirmationOutcome(
                    handoff: handoff,
                    bindings: [:],
                    launchBlockedReason: .unsupportedSeat(harness: seat.harness, model: seat.model)
                ))
            }
            if let cached = cachedByHarness[seat.harness] {
                bindings[seat.stage] = cached
                continue
            }
            let evidence = probe(seat.harness)
            let postProbeNow = clock()
            if let policyRefusal = policyRefusal(for: report, at: postProbeNow) {
                return .failure(policyRefusal)
            }
            switch EngineAccountProbe.verifyEvidence(harness: seat.harness, evidence: evidence, now: postProbeNow) {
            case .success(let binding):
                guard let executablePath = binding.executablePath,
                      EngineAccountProbe.shellInvocation(executablePath: executablePath, expectedCommand: expectedCommand) != nil else {
                    return .success(ConfirmationOutcome(
                        handoff: handoff,
                        bindings: [:],
                        launchBlockedReason: .unverifiableAccount(harness: seat.harness)
                    ))
                }
                cachedByHarness[seat.harness] = binding
                bindings[seat.stage] = binding
            case .failure(let refusal):
                return .success(ConfirmationOutcome(
                    handoff: handoff,
                    bindings: [:],
                    launchBlockedReason: refusal
                ))
            }
        }
        return .success(ConfirmationOutcome(
            handoff: handoff,
            bindings: bindings,
            launchBlockedReason: nil
        ))
    }

    /// Re-verifies policy freshness, handoff integrity, no-silent-fallback invariant, and live account
    /// identity immediately before invoking `dispatch`. On any failure, returns `.failure` without
    /// calling `dispatch`.
    static func launch(
        report: EngineRecommendation,
        handoff: EngineRecommendation.LaunchHandoff,
        seat: EngineRecommendation.SeatHandoff,
        confirmedBinding: EngineAccountBinding?,
        now: Int64,
        probe: ProbeClosure = { EngineAccountProbe.shared.probe(harness: $0) },
        dispatch: (EngineVerifiedLaunchCommand) -> Bool
    ) -> Result<EngineVerifiedLaunchCommand, EngineLaunchRefusal> {
        launch(
            report: report,
            handoff: handoff,
            seat: seat,
            confirmedBinding: confirmedBinding,
            clock: { now },
            probe: probe,
            dispatch: dispatch
        )
    }

    static func launch(
        report: EngineRecommendation,
        handoff: EngineRecommendation.LaunchHandoff,
        seat: EngineRecommendation.SeatHandoff,
        confirmedBinding: EngineAccountBinding?,
        clock: () -> Int64,
        probe: ProbeClosure = { EngineAccountProbe.shared.probe(harness: $0) },
        dispatch: (EngineVerifiedLaunchCommand) -> Bool
    ) -> Result<EngineVerifiedLaunchCommand, EngineLaunchRefusal> {
        guard let verified = verifyPreDispatch(
            report: report,
            handoff: handoff,
            seat: seat,
            confirmedBinding: confirmedBinding,
            clock: clock,
            probe: probe
        ) else {
            return .failure(.invalidHandoff)
        }
        switch verified {
        case .failure(let refusal):
            return .failure(refusal)
        case .success(let command):
            if let refusal = validateAtDispatch(command, report: report, handoff: handoff, now: clock()) {
                return .failure(refusal)
            }
            guard dispatch(command) else {
                return .failure(.dispatchFailed)
            }
            return .success(command)
        }
    }

    /// Final synchronous guard called on the dispatch thread immediately before writing to the terminal,
    /// catching any policy expiry, reading staleness, or account-evidence expiration incurred while
    /// hopping back to the main actor.
    static func validateAtDispatch(
        _ command: EngineVerifiedLaunchCommand,
        report: EngineRecommendation,
        handoff: EngineRecommendation.LaunchHandoff,
        now: Int64
    ) -> EngineLaunchRefusal? {
        guard handoff.allowSilentFallback == false else {
            return .silentFallbackForbidden
        }
        if let policyRefusal = policyRefusal(for: report, at: now) {
            return policyRefusal
        }
        guard report.isHandoffValid(handoff, at: now) else {
            return .invalidHandoff
        }
        guard handoff.outcome == .review else { return .previewOnlySeatBlocked }
        guard now - command.binding.observedAt <= EngineAccountProbe.evidenceFreshnessMs,
              command.binding.observedAt <= now + EngineAccountProbe.evidenceMaxFutureSkewMs else {
            return .staleAccountEvidence(harness: command.harness)
        }
        guard EngineAccountProbe.shellInvocation(
            executablePath: command.executablePath,
            expectedCommand: command.command
        ) == command.shellInvocation else {
            return .unsupportedSeat(harness: command.harness, model: command.model)
        }
        return nil
    }

    /// All-or-nothing multi-stage verification: verifies every required seat (e.g., director + performance)
    /// against its confirmed account binding BEFORE dispatching any seat. If any seat fails, zero seats
    /// are dispatched.
    static func launchAllSeats(
        report: EngineRecommendation,
        handoff: EngineRecommendation.LaunchHandoff,
        confirmedBindings: [EngineRecommendation.Stage: EngineAccountBinding],
        now: Int64,
        probe: ProbeClosure = { EngineAccountProbe.shared.probe(harness: $0) },
        dispatch: ([EngineVerifiedLaunchCommand]) -> Bool
    ) -> Result<[EngineVerifiedLaunchCommand], EngineLaunchRefusal> {
        launchAllSeats(
            report: report,
            handoff: handoff,
            confirmedBindings: confirmedBindings,
            clock: { now },
            probe: probe,
            dispatch: dispatch
        )
    }

    static func launchAllSeats(
        report: EngineRecommendation,
        handoff: EngineRecommendation.LaunchHandoff,
        confirmedBindings: [EngineRecommendation.Stage: EngineAccountBinding],
        clock: () -> Int64,
        probe: ProbeClosure = { EngineAccountProbe.shared.probe(harness: $0) },
        dispatch: ([EngineVerifiedLaunchCommand]) -> Bool
    ) -> Result<[EngineVerifiedLaunchCommand], EngineLaunchRefusal> {
        let startNow = clock()
        guard handoff.allowSilentFallback == false else {
            return .failure(.silentFallbackForbidden)
        }
        if let policyRefusal = policyRefusal(for: report, at: startNow) {
            return .failure(policyRefusal)
        }
        guard report.isHandoffValid(handoff, at: startNow), !handoff.seats.isEmpty else {
            return .failure(.invalidHandoff)
        }

        var verifiedCommands: [EngineVerifiedLaunchCommand] = []
        verifiedCommands.reserveCapacity(handoff.seats.count)
        for seat in handoff.seats {
            let binding = confirmedBindings[seat.stage]
            switch verifyPreDispatch(
                report: report,
                handoff: handoff,
                seat: seat,
                confirmedBinding: binding,
                clock: clock,
                probe: probe
            ) {
            case .success(let command):
                verifiedCommands.append(command)
            case .failure(let refusal):
                return .failure(refusal)
            case .none:
                return .failure(.invalidHandoff)
            }
        }

        let dispatchNow = clock()
        for command in verifiedCommands {
            if let refusal = validateAtDispatch(command, report: report, handoff: handoff, now: dispatchNow) {
                return .failure(refusal)
            }
        }

        guard dispatch(verifiedCommands) else {
            return .failure(.dispatchFailed)
        }
        return .success(verifiedCommands)
    }

    private static func policyRefusal(for report: EngineRecommendation, at now: Int64) -> EngineLaunchRefusal? {
        switch report.display(at: now) {
        case .current(.manual):
            return .invalidHandoff
        case .current(.review), .current(.previewOnly):
            return nil
        case .expired:
            return .expiredPolicy
        case .future, .old, .staleCapacity:
            return .stalePolicyOrReading
        }
    }

    private static func verifyPreDispatch(
        report: EngineRecommendation,
        handoff: EngineRecommendation.LaunchHandoff,
        seat: EngineRecommendation.SeatHandoff,
        confirmedBinding: EngineAccountBinding?,
        clock: () -> Int64,
        probe: ProbeClosure
    ) -> Result<EngineVerifiedLaunchCommand, EngineLaunchRefusal>? {
        let preProbeNow = clock()
        guard handoff.allowSilentFallback == false else {
            return .failure(.silentFallbackForbidden)
        }
        if let policyRefusal = policyRefusal(for: report, at: preProbeNow) {
            return .failure(policyRefusal)
        }
        guard report.isHandoffValid(handoff, at: preProbeNow),
              handoff.seats.contains(seat) else {
            return .failure(.invalidHandoff)
        }
        guard handoff.outcome == .review, seat.expectedAccount == "current" else {
            return .failure(.previewOnlySeatBlocked)
        }
        guard let command = EngineRecommendationRunner.launchCommand(for: seat.harness),
              EngineRecommendationRunner.standardModels(for: seat.harness).contains(seat.model) else {
            return .failure(.unsupportedSeat(harness: seat.harness, model: seat.model))
        }
        guard let confirmedBinding else {
            return .failure(.unverifiableAccount(harness: seat.harness))
        }
        guard confirmedBinding.harness == seat.harness else {
            return .failure(.accountIdentityMismatch(harness: seat.harness))
        }
        guard !confirmedBinding.fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let confirmedExecutablePath = confirmedBinding.executablePath,
              EngineAccountProbe.isSafeExecutablePath(confirmedExecutablePath, expectedCommand: command) else {
            return .failure(.unverifiableAccount(harness: seat.harness))
        }

        let liveEvidence = probe(seat.harness)
        let postProbeNow = clock()
        if let policyRefusal = policyRefusal(for: report, at: postProbeNow) {
            return .failure(policyRefusal)
        }
        switch EngineAccountProbe.verifyEvidence(
            harness: seat.harness,
            evidence: liveEvidence,
            now: postProbeNow,
            expectedFingerprint: confirmedBinding.fingerprint,
            expectedExecutablePath: confirmedExecutablePath
        ) {
        case .failure(let refusal):
            return .failure(refusal)
        case .success(let liveBinding):
            guard let liveExecutablePath = liveBinding.executablePath,
                  let invocation = EngineAccountProbe.shellInvocation(
                      executablePath: liveExecutablePath,
                      expectedCommand: command
                  ) else {
                return .failure(.unverifiableAccount(harness: seat.harness))
            }
            return .success(EngineVerifiedLaunchCommand(
                harness: seat.harness,
                model: seat.model,
                command: command,
                executablePath: liveExecutablePath,
                shellInvocation: invocation,
                expectedAccount: seat.expectedAccount,
                policyProfile: handoff.policyProfile,
                recommendationRevision: handoff.recommendationRevision,
                binding: liveBinding
            ))
        }
    }
}
