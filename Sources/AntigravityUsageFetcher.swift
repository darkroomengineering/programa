import Darwin
import Foundation

/// Parses the JSON that `agy -p /usage --output-format json` prints.
///
/// Only the structured `command.data.groups` are read; the human-readable `response` text is
/// ignored. Parsing is total: anything that is not a successful `usage` report, or that does not
/// have the expected shape, is `.unavailable` so the provider stays hidden instead of showing
/// a guess.
enum AntigravityUsageParser {
    static func parse(data: Data) -> ProviderUsageResult {
        guard
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            root["status"] as? String == "SUCCESS",
            let command = root["command"] as? [String: Any],
            command["name"] as? String == "usage",
            let commandData = command["data"] as? [String: Any],
            let groups = commandData["groups"] as? [[String: Any]]
        else {
            return .unavailable(.antigravity)
        }

        var windows: [ProviderUsageWindow] = []
        var seenIDs: Set<String> = []
        var observedAt: Date? = Date()
        for group in groups {
            guard let groupName = group["name"] as? String,
                  let buckets = group["buckets"] as? [[String: Any]] else {
                return .unavailable(.antigravity)
            }
            let groupLabel = shortGroupLabel(groupName)
            for bucket in buckets {
                guard let window = parseBucket(bucket, groupLabel: groupLabel),
                      seenIDs.insert(window.id).inserted else {
                    return .unavailable(.antigravity)
                }
                // The usage UI can display an undated bucket. A routing snapshot must
                // distinguish the provider's unused epoch from a broken reset time.
                let fraction = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue
                let unused = bucket["reset_time"] as? String == "1970-01-01T00:00:00Z" && fraction == 1
                if fraction.map({ (0...1).contains($0) }) != true || (window.resetsAt == nil && !unused) {
                    observedAt = nil
                }
                windows.append(window)
            }
        }

        guard !windows.isEmpty else { return .unavailable(.antigravity) }
        return .available(ProviderUsageSnapshot(provider: .antigravity, windows: windows, observedAt: observedAt))
    }

    /// "Gemini Models" becomes "Gemini"; other names are kept as the CLI reports them.
    static func shortGroupLabel(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = " models"
        guard trimmed.count > suffix.count,
              trimmed.lowercased().hasSuffix(suffix) else {
            return trimmed
        }
        return String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
    }

    private static func parseBucket(_ bucket: [String: Any], groupLabel: String) -> ProviderUsageWindow? {
        guard
            let id = bucket["id"] as? String, !id.isEmpty,
            let fractionNumber = bucket["remaining_fraction"] as? NSNumber,
            CFGetTypeID(fractionNumber) != CFBooleanGetTypeID(),
            fractionNumber.doubleValue.isFinite
        else {
            return nil
        }

        let fraction = min(max(fractionNumber.doubleValue, 0), 1)
        let windowName: String
        let durationMinutes: Int?
        switch bucket["window"] as? String {
        case "weekly":
            windowName = String(localized: "sidebar.usage.window.weekly", defaultValue: "Weekly")
            durationMinutes = 10_080
        case "5h":
            windowName = ProviderUsageDurationLabel.format(minutes: 300)
            durationMinutes = 300
        default:
            guard let name = bucket["name"] as? String, !name.isEmpty else { return nil }
            windowName = name
            durationMinutes = nil
        }

        return ProviderUsageWindow(
            id: "antigravity.\(id)",
            label: String.localizedStringWithFormat(
                String(localized: "sidebar.usage.window.grouped", defaultValue: "%1$@ · %2$@"),
                groupLabel,
                windowName
            ),
            usedPercent: Int(((1 - fraction) * 100).rounded()),
            resetsAt: resetDate(bucket["reset_time"]),
            durationMinutes: durationMinutes
        )
    }

    /// A bucket nothing has used reports the Unix epoch instead of a reset time.
    private static func resetDate(_ raw: Any?) -> Date? {
        guard let text = raw as? String,
              text.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:?[0-9]{2})\z"#,
                         options: .regularExpression) != nil else { return nil }
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = plain.date(from: text) ?? fractional.date(from: text),
              date.timeIntervalSince1970 > 0 else {
            return nil
        }
        return date
    }
}

struct AntigravityProviderUsageFetcher: ProviderUsageFetching {
    let provider = ProviderUsageProvider.antigravity

    private static let maximumOutputBytes = 1_048_576
    private static let timeout: TimeInterval = 90

    func fetch() async -> ProviderUsageResult {
        guard let executableURL = Self.resolveExecutable(named: "agy") else {
            return .unavailable(.antigravity)
        }
        return await Self.fetch(executableURL: executableURL, timeout: Self.timeout)
    }

    private static func fetch(executableURL: URL, timeout: TimeInterval) async -> ProviderUsageResult {
        switch await run(executableURL: executableURL, timeout: timeout) {
        case let .output(data):
            return AntigravityUsageParser.parse(data: data)
        case .failed:
            return .failed(
                .antigravity,
                String(
                    localized: "sidebar.usage.error.antigravityRead",
                    defaultValue: "Antigravity usage could not be read."
                )
            )
        }
    }

    #if DEBUG
    static func fetchForTesting(executableURL: URL, timeout: TimeInterval) async -> ProviderUsageResult {
        await fetch(executableURL: executableURL, timeout: timeout)
    }
    #endif

    private enum RunOutcome {
        case output(Data)
        case failed
    }

    private actor BoundedCapture {
        private var data = Data()
        private var isFinished = false
        private var failed = false

        func append(_ chunk: Data) {
            guard !failed else { return }
            guard data.count + chunk.count <= AntigravityProviderUsageFetcher.maximumOutputBytes else {
                data.removeAll(keepingCapacity: false)
                failed = true
                return
            }
            data.append(chunk)
        }

        func finish(readFailed: Bool) {
            failed = failed || readFailed
            isFinished = true
        }

        func snapshot() -> (data: Data, isFinished: Bool, failed: Bool) {
            (data, isFinished, failed)
        }
    }

    /// A private working directory holding launchers that always fail, so a CLI that has lost its
    /// login cannot open a browser window while this runs in the background.
    private struct Sandbox {
        let directory: URL
        let environment: [String: String]

        init() throws {
            let fileManager = FileManager.default
            directory = fileManager.temporaryDirectory
                .appendingPathComponent("programa-agy-usage-\(UUID().uuidString)", isDirectory: true)
            let binDirectory = directory.appendingPathComponent("bin", isDirectory: true)
            try fileManager.createDirectory(
                at: binDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let stub = Data("#!/bin/sh\nexit 1\n".utf8)
            for name in ["open", "xdg-open", "browser"] {
                let url = binDirectory.appendingPathComponent(name)
                try stub.write(to: url)
                try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }

            var environment = ProcessInfo.processInfo.environment
            environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
            environment["BROWSER"] = binDirectory.appendingPathComponent("browser").path
            environment["PATH"] = [binDirectory.path, environment["PATH"] ?? "/usr/bin:/bin"]
                .joined(separator: ":")
            self.environment = environment
        }

        func remove() {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private static func run(executableURL: URL, timeout: TimeInterval) async -> RunOutcome {
        guard let sandbox = try? Sandbox() else { return .failed }
        defer { sandbox.remove() }

        let process = Process()
        let stdout = Pipe()
        let exitStream = AsyncStream<Void>.makeStream()
        process.executableURL = executableURL
        process.arguments = ["-p", "/usage", "--output-format", "json"]
        process.environment = sandbox.environment
        process.currentDirectoryURL = sandbox.directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in
            exitStream.continuation.yield()
            exitStream.continuation.finish()
        }

        do {
            try process.run()
            try? stdout.fileHandleForWriting.close()
        } catch {
            exitStream.continuation.finish()
            return .failed
        }

        let capture = BoundedCapture()
        let reader = Task {
            for await chunk in ProviderUsagePipeReader.chunks(from: stdout.fileHandleForReading) {
                await capture.append(chunk)
            }
            await capture.finish(readFailed: Task.isCancelled)
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(Int64(max(timeout, 0) * 1_000)))
        _ = await ClaudeProviderUsageFetcher.awaitUntilDeadline(deadline: deadline) {
            await withTaskCancellationHandler {
                await reader.value
            } onCancel: {
                reader.cancel()
            }
            return true
        }
        var snapshot = await capture.snapshot()

        if snapshot.isFinished, !snapshot.failed, process.isRunning {
            _ = await ClaudeProviderUsageFetcher.awaitUntilDeadline(deadline: deadline) {
                for await _ in exitStream.stream { break }
                return true
            }
        }
        if process.isRunning {
            ClaudeProviderUsageFetcher.terminateProcess(process)
        }
        if !snapshot.isFinished {
            reader.cancel()
        }
        _ = await reader.value
        snapshot = await capture.snapshot()
        try? stdout.fileHandleForReading.close()

        guard !Task.isCancelled,
              snapshot.isFinished,
              !snapshot.failed,
              !process.isRunning else {
            return .failed
        }
        return .output(snapshot.data)
    }
}
