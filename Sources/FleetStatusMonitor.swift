import Darwin
import Foundation

struct FleetStatusSnapshot: Equatable, Sendable {
    struct Box: Equatable, Sendable, Identifiable {
        let id: String
        let provider: String
        let slots: Int
        let busySlots: Int
        let models: [String]
        let tokensPerSecond: Double?
        let usdPerHour: Double?

        var usedPercent: Int {
            guard slots > 0 else { return 0 }
            let ratio = Double(min(max(busySlots, 0), slots)) / Double(slots)
            return min(max(Int((ratio * 100).rounded(.towardZero)), 0), 100)
        }
    }

    struct StoppedBox: Equatable, Sendable, Identifiable {
        let id: String
        let provider: String
        let remainingSeconds: Int
        let storageUsdPerHour: Double?
        let gpu: String?
    }

    struct QueueSummary: Equatable, Sendable {
        let waiting: Int
        let longestWaitSeconds: Int
        let refused: Int
    }

    struct ScopeStatus: Equatable, Sendable, Identifiable {
        let scope: String
        let action: String
        let boxes: Int
        let totalSlots: Int
        let busySlots: Int

        var id: String { scope }
    }

    let boxes: [Box]
    let stopped: [StoppedBox]
    let queue: QueueSummary
    let inFlightCount: Int
    let scopes: [ScopeStatus]

    var totalSlots: Int {
        boxes.reduce(0) { acc, box in
            let (sum, overflow) = acc.addingReportingOverflow(max(box.slots, 0))
            return overflow ? Int.max : sum
        }
    }

    var busySlots: Int {
        boxes.reduce(0) { acc, box in
            let (sum, overflow) = acc.addingReportingOverflow(max(box.busySlots, 0))
            return overflow ? Int.max : sum
        }
    }

    var totalUsdPerHour: Double? {
        let rates = boxes.compactMap(\.usdPerHour)
        guard !rates.isEmpty else { return nil }
        return rates.reduce(0, +)
    }
}

enum FleetFetchResult: Equatable, Sendable {
    case unconfigured
    case available(FleetStatusSnapshot)
    case failed(String)
}

enum FleetMonitorState: Equatable, Sendable {
    case unconfigured
    case loading(previous: FleetStatusSnapshot?)
    case loaded(FleetStatusSnapshot)
    case failed(String, previous: FleetStatusSnapshot?)

    var isVisible: Bool {
        self != .unconfigured
    }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    var snapshot: FleetStatusSnapshot? {
        switch self {
        case .unconfigured:
            nil
        case .loading(let previous), .failed(_, let previous):
            previous
        case .loaded(let snapshot):
            snapshot
        }
    }
}

final class FleetStatusFetcher: Sendable {
    static let shared = FleetStatusFetcher()

    struct Configuration: Equatable, Sendable {
        let boxesURL: URL
        let apiKey: String
    }

    private static let maxEnvFileBytes = 64 * 1024
    private static let maxResponseBytes = 256 * 1024
    private static let requestTimeout: TimeInterval = 6

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private let redirectDelegate = NoRedirectDelegate()

    static func defaultEnvFileURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeDirectory
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("fleet", isDirectory: true)
            .appendingPathComponent("fleet.env", isDirectory: false)
    }

    static func isAllowedURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        return scheme == "http" && host == "127.0.0.1"
    }

    static func parseEnvFile(_ contents: String) -> [String: String] {
        var values: [String: String] = [:]
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard isValidEnvIdentifier(key) else { continue }
            let rawValue = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            values[key] = parseEnvValue(rawValue)
        }
        return values
    }

    static func loadConfiguration(
        envFileURL: URL = defaultEnvFileURL(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Configuration? {
        func nonEmpty(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }

        // Resolve endpoint and credential as a cohesive pair from the same source so a
        // file-stored key is never sent to an environment-overridden host (or vice versa).
        let fileValues = readRegularEnvFile(at: envFileURL)
        let pair: (url: String, key: String)?
        if let fileURL = nonEmpty(fileValues["FLEET_INSTALL_URL"]),
           let fileKey = nonEmpty(fileValues["FLEET_KEY"]) {
            pair = (fileURL, fileKey)
        } else if let envURL = nonEmpty(environment["FLEET_INSTALL_URL"]),
                  let envKey = nonEmpty(environment["DELEGATE_KEY"]) ?? nonEmpty(environment["FLEET_KEY"]) {
            pair = (envURL, envKey)
        } else {
            pair = nil
        }

        guard let pair,
              let parsedBase = URL(string: pair.url),
              isAllowedURL(parsedBase),
              var components = URLComponents(url: parsedBase, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        components.path = path + "/boxes"
        guard let boxesURL = components.url, isAllowedURL(boxesURL) else {
            return nil
        }
        return Configuration(boxesURL: boxesURL, apiKey: pair.key)
    }

    private static func readRegularEnvFile(at url: URL) -> [String: String] {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return [:] }
        defer { Darwin.close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= off_t(maxEnvFileBytes) else {
            return [:]
        }

        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= maxEnvFileBytes {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return [:]
            }
        }
        guard data.count <= maxEnvFileBytes,
              let text = String(data: data, encoding: .utf8) else {
            return [:]
        }
        return parseEnvFile(text)
    }

    static func isConfigured(
        envFileURL: URL = defaultEnvFileURL(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        loadConfiguration(envFileURL: envFileURL, environment: environment) != nil
    }

    func fetch(
        envFileURL: URL = defaultEnvFileURL(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> FleetFetchResult {
        guard let config = Self.loadConfiguration(envFileURL: envFileURL, environment: environment) else {
            return .unconfigured
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = Self.requestTimeout
        sessionConfig.timeoutIntervalForResource = Self.requestTimeout
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.httpCookieAcceptPolicy = .never
        sessionConfig.urlCache = nil

        let session = URLSession(configuration: sessionConfig, delegate: redirectDelegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: config.boxesURL)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.requestTimeout
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failed(String(
                    localized: "sidebar.usage.fleet.error.unreachable",
                    defaultValue: "Could not reach Fleet."
                ))
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return .failed(String(
                    localized: "sidebar.usage.fleet.error.unauthorized",
                    defaultValue: "Fleet key was rejected."
                ))
            }
            guard (200..<300).contains(http.statusCode) else {
                return .failed(String(
                    localized: "sidebar.usage.fleet.error.unreachable",
                    defaultValue: "Could not reach Fleet."
                ))
            }
            if http.expectedContentLength > Int64(Self.maxResponseBytes) {
                return .failed(String(
                    localized: "sidebar.usage.fleet.error.invalid",
                    defaultValue: "Fleet status is invalid."
                ))
            }
            var data = Data()
            for try await byte in bytes {
                if data.count >= Self.maxResponseBytes {
                    return .failed(String(
                        localized: "sidebar.usage.fleet.error.invalid",
                        defaultValue: "Fleet status is invalid."
                    ))
                }
                data.append(byte)
            }
            guard let snapshot = Self.parse(data: data) else {
                return .failed(String(
                    localized: "sidebar.usage.fleet.error.invalid",
                    defaultValue: "Fleet status is invalid."
                ))
            }
            return .available(snapshot)
        } catch is CancellationError {
            return .failed(String(
                localized: "sidebar.usage.fleet.error.unreachable",
                defaultValue: "Could not reach Fleet."
            ))
        } catch {
            return .failed(String(
                localized: "sidebar.usage.fleet.error.unreachable",
                defaultValue: "Could not reach Fleet."
            ))
        }
    }

    static func parse(data: Data) -> FleetStatusSnapshot? {
        guard data.count <= maxResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawBoxes = root["boxes"] as? [[String: Any]] else {
            return nil
        }

        let boxes: [FleetStatusSnapshot.Box] = rawBoxes.compactMap { entry in
            guard let id = entry["id"] as? String, !id.isEmpty,
                  let provider = entry["provider"] as? String, !provider.isEmpty else {
                return nil
            }
            let slots = intValue(entry["slots"]) ?? 0
            let busySlots: Int
            if let busyArray = entry["busy"] as? [Any] {
                busySlots = busyArray.count
            } else if let busyCount = intValue(entry["busy"]) {
                busySlots = busyCount
            } else {
                busySlots = 0
            }
            let models = (entry["models"] as? [String]) ?? []
            let hour = entry["hour"] as? [String: Any]
            let tokPerSec = doubleValue(hour?["tok_per_sec"]) ?? doubleValue(entry["tok_per_sec"])
            let usdPerHour = doubleValue(entry["usd_per_hour"])
            return FleetStatusSnapshot.Box(
                id: id,
                provider: provider,
                slots: max(slots, 0),
                busySlots: max(busySlots, 0),
                models: models,
                tokensPerSecond: tokPerSec,
                usdPerHour: usdPerHour
            )
        }

        let rawStopped = (root["stopped"] as? [[String: Any]]) ?? []
        let stopped: [FleetStatusSnapshot.StoppedBox] = rawStopped.compactMap { entry in
            guard let id = entry["id"] as? String, !id.isEmpty,
                  let provider = entry["provider"] as? String, !provider.isEmpty else {
                return nil
            }
            return FleetStatusSnapshot.StoppedBox(
                id: id,
                provider: provider,
                remainingSeconds: max(intValue(entry["remaining_secs"]) ?? 0, 0),
                storageUsdPerHour: doubleValue(entry["storage_usd_per_hour"]),
                gpu: entry["gpu"] as? String
            )
        }

        let advice = root["advice"] as? [String: Any]
        let queueSummary: FleetStatusSnapshot.QueueSummary
        if let queue = root["queue"] as? [String: Any] {
            let waiting = max(intValue(queue["waiting"]) ?? 0, 0)
            let nextItems = (queue["next"] as? [[String: Any]]) ?? []
            let longest = nextItems.reduce(0) { max($0, intValue($1["waited_secs"]) ?? 0) }
            let refusedItems = (queue["refused"] as? [[String: Any]]) ?? []
            let refused = refusedItems.reduce(0) { acc, item in
                let calls = max(intValue(item["calls"]) ?? 0, 0)
                let (sum, overflow) = acc.addingReportingOverflow(calls)
                return overflow ? Int.max : sum
            }
            queueSummary = FleetStatusSnapshot.QueueSummary(
                waiting: waiting,
                longestWaitSeconds: longest,
                refused: refused
            )
        } else {
            let minAdvice = advice?["security-min"] as? [String: Any]
            let metrics = minAdvice?["metrics"] as? [String: Any]
            queueSummary = FleetStatusSnapshot.QueueSummary(
                waiting: max(intValue(metrics?["waiting"]) ?? 0, 0),
                longestWaitSeconds: max(intValue(metrics?["longest_wait_secs"]) ?? 0, 0),
                refused: max(intValue(metrics?["refused"]) ?? 0, 0)
            )
        }

        let inFlightCount = (root["in_flight"] as? [Any])?.count ?? 0

        let orderedScopes = ["security-min", "security-max"]
        let scopes: [FleetStatusSnapshot.ScopeStatus] = orderedScopes.compactMap { scope in
            guard let scopeObj = advice?[scope] as? [String: Any],
                  let action = scopeObj["action"] as? String else {
                return nil
            }
            let metrics = scopeObj["metrics"] as? [String: Any]
            return FleetStatusSnapshot.ScopeStatus(
                scope: scope,
                action: action,
                boxes: max(intValue(metrics?["boxes"]) ?? 0, 0),
                totalSlots: max(intValue(metrics?["total_slots"]) ?? 0, 0),
                busySlots: max(intValue(metrics?["busy_slots"]) ?? 0, 0)
            )
        }

        return FleetStatusSnapshot(
            boxes: boxes,
            stopped: stopped,
            queue: queueSummary,
            inFlightCount: inFlightCount,
            scopes: scopes
        )
    }

    private static func isValidEnvIdentifier(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first,
              CharacterSet.letters.contains(first) || first == "_" else {
            return false
        }
        return key.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "_"
        }
    }

    private static func parseEnvValue(_ raw: String) -> String {
        if raw.hasPrefix("\"") {
            var result = ""
            var escaped = false
            var index = raw.index(after: raw.startIndex)
            while index < raw.endIndex {
                let ch = raw[index]
                if escaped {
                    if ch == "\"" || ch == "\\" {
                        result.append(ch)
                    } else {
                        result.append("\\")
                        result.append(ch)
                    }
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    return result
                } else {
                    result.append(ch)
                }
                index = raw.index(after: index)
            }
            return result
        }
        if raw.hasPrefix("'") {
            let body = raw.dropFirst()
            if let closing = body.firstIndex(of: "'") {
                return String(body[..<closing])
            }
            return String(body)
        }
        if let hash = raw.firstIndex(of: "#") {
            return String(raw[..<hash]).trimmingCharacters(in: .whitespaces)
        }
        return raw.trimmingCharacters(in: .whitespaces)
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.intValue
        }
        return nil
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let double = value as? Double, double.isFinite { return double }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let result = number.doubleValue
            return result.isFinite ? result : nil
        }
        return nil
    }
}
