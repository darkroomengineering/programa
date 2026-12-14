import Darwin
import Foundation

// MARK: - Typed JSON Value

enum DarkyBoardJSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([DarkyBoardJSONValue])
    case object([String: DarkyBoardJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            guard value.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Non-finite floating point value is not valid JSON"
                )
            }
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([DarkyBoardJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: DarkyBoardJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            guard value.isFinite else {
                throw EncodingError.invalidValue(
                    value,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription: "Non-finite floating point value is not valid JSON"
                    )
                )
            }
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    init?(foundationObject: Any) {
        switch foundationObject {
        case is NSNull:
            self = .null
        case let value as Bool:
            self = .bool(value)
        case let value as Int:
            self = .int(Int64(value))
        case let value as Int64:
            self = .int(value)
        case let value as Double:
            guard value.isFinite else { return nil }
            self = .double(value)
        case let value as NSNumber:
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                self = .bool(value.boolValue)
            } else if CFNumberIsFloatType(value) {
                let d = value.doubleValue
                guard d.isFinite else { return nil }
                self = .double(d)
            } else {
                self = .int(value.int64Value)
            }
        case let value as String:
            self = .string(value)
        case let value as [Any]:
            var items: [DarkyBoardJSONValue] = []
            items.reserveCapacity(value.count)
            for item in value {
                guard let converted = DarkyBoardJSONValue(foundationObject: item) else { return nil }
                items.append(converted)
            }
            self = .array(items)
        case let value as [String: Any]:
            var dict: [String: DarkyBoardJSONValue] = [:]
            dict.reserveCapacity(value.count)
            for (k, v) in value {
                guard let converted = DarkyBoardJSONValue(foundationObject: v) else { return nil }
                dict[k] = converted
            }
            self = .object(dict)
        default:
            return nil
        }
    }

    var foundationObject: Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let value):
            return value
        case .int(let value):
            return value
        case .double(let value):
            return value
        case .string(let value):
            return value
        case .array(let values):
            return values.map(\.foundationObject)
        case .object(let dict):
            return dict.mapValues(\.foundationObject)
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value):
            return Int(exactly: value)
        case .string(let value):
            return Int(value)
        default:
            return nil
        }
    }

    var int64Value: Int64? {
        switch self {
        case .int(let value):
            return value
        case .string(let value):
            return Int64(value)
        default:
            return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var stringArrayValue: [String]? {
        guard case .array(let items) = self else { return nil }
        return items.compactMap(\.stringValue)
    }

    var objectValue: [String: DarkyBoardJSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    var arrayValue: [DarkyBoardJSONValue]? {
        if case .array(let array) = self { return array }
        return nil
    }

    var identifierString: String? {
        switch self {
        case .string(let value):
            return value
        case .int(let value):
            return String(value)
        default:
            return nil
        }
    }

    subscript(_ key: String) -> DarkyBoardJSONValue? {
        guard case .object(let dict) = self else { return nil }
        return dict[key]
    }
}

// MARK: - Config & Validation

enum DarkyBoardConfigError: Error, Equatable, Sendable, LocalizedError {
    case missingURL
    case missingToken
    case invalidURL(String)
    case disallowedHost(String)
    case invalidToken(String)
    case invalidChannel(String)

    var errorDescription: String? {
        switch self {
        case .missingURL:
            return "Darky board token is set without PROGRAMA_DARKY_BOARD_URL / DARKY_BOARD_URL"
        case .missingToken:
            return "Darky board URL is set without PROGRAMA_DARKY_BOARD_TOKEN / DARKY_BOARD_TOKEN"
        case .invalidURL(let detail):
            return "Invalid Darky board URL: \(detail)"
        case .disallowedHost(let host):
            return "Disallowed Darky board host for plain HTTP or bind address: \(host)"
        case .invalidToken(let detail):
            return "Invalid Darky board bearer token: \(detail)"
        case .invalidChannel(let detail):
            return "Invalid Darky board channel: \(detail)"
        }
    }
}

struct DarkyBoardConfig: Sendable, Equatable {
    static let defaultTimeoutSeconds: TimeInterval = 5.0
    static let maxTokenLength = 200

    let baseURL: URL
    let bearerToken: String
    let defaultChannel: String?
    let requestTimeout: TimeInterval

    init(
        baseURL: URL,
        bearerToken: String,
        defaultChannel: String? = nil,
        requestTimeout: TimeInterval = DarkyBoardConfig.defaultTimeoutSeconds
    ) throws {
        self.baseURL = try Self.validateBaseURL(baseURL.absoluteString)
        self.bearerToken = try Self.validateBearerToken(bearerToken)
        if let defaultChannel {
            let trimmed = defaultChannel.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                self.defaultChannel = nil
            } else {
                guard trimmed.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
                    throw DarkyBoardConfigError.invalidChannel("channel must contain printable ASCII without whitespace")
                }
                self.defaultChannel = trimmed
            }
        } else {
            self.defaultChannel = nil
        }
        self.requestTimeout = max(0.5, requestTimeout)
    }

    init(
        baseURLString: String,
        bearerToken: String,
        defaultChannel: String? = nil,
        requestTimeout: TimeInterval = DarkyBoardConfig.defaultTimeoutSeconds
    ) throws {
        let validatedURL = try Self.validateBaseURL(baseURLString)
        try self.init(
            baseURL: validatedURL,
            bearerToken: bearerToken,
            defaultChannel: defaultChannel,
            requestTimeout: requestTimeout
        )
    }

    /// Reads Darky board configuration from environment variables.
    /// Returns `nil` when neither URL nor token is configured (standalone offline mode).
    /// Throws fail-closed when partially configured or invalid.
    static func fromEnvironment(
        _ env: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> DarkyBoardConfig? {
        let rawURL = firstNonEmpty(env, keys: ["PROGRAMA_DARKY_BOARD_URL", "DARKY_BOARD_URL"])
        let rawToken = firstPresentNonEmpty(env, keys: ["PROGRAMA_DARKY_BOARD_TOKEN", "DARKY_BOARD_TOKEN"])
        let rawChannel = firstNonEmpty(env, keys: ["PROGRAMA_DARKY_BOARD_CHANNEL", "DARKY_BOARD_CHANNEL"])

        if rawURL == nil && rawToken == nil {
            return nil
        }
        guard let rawURL else {
            throw DarkyBoardConfigError.missingURL
        }
        guard let rawToken else {
            throw DarkyBoardConfigError.missingToken
        }

        return try DarkyBoardConfig(
            baseURLString: rawURL,
            bearerToken: rawToken,
            defaultChannel: rawChannel
        )
    }

    /// Validates Darky board base URL strictly:
    /// - Only `http://` to IPv4 loopback (`127.0.0.0/8`) or Tailscale CGNAT (`100.64.0.0/10`),
    ///   or `https://` to a valid host.
    /// - Rejects `0.0.0.0`, plain LAN/public HTTP, IPv6 plain HTTP, userinfo, query, and fragment.
    static func validateBaseURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DarkyBoardConfigError.invalidURL("URL cannot be empty")
        }
        guard trimmed.utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) else {
            throw DarkyBoardConfigError.invalidURL("URL contains control characters")
        }
        guard var components = URLComponents(string: trimmed) else {
            throw DarkyBoardConfigError.invalidURL("malformed URL")
        }
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw DarkyBoardConfigError.invalidURL("scheme must be http or https")
        }
        guard components.user == nil && components.password == nil else {
            throw DarkyBoardConfigError.invalidURL("URL must not embed credentials")
        }
        guard components.query == nil && components.fragment == nil else {
            throw DarkyBoardConfigError.invalidURL("base URL must not include query or fragment")
        }
        guard let host = components.host?.lowercased(), !host.isEmpty else {
            throw DarkyBoardConfigError.invalidURL("URL must include a host")
        }
        if host == "0.0.0.0" {
            throw DarkyBoardConfigError.disallowedHost(host)
        }
        if scheme == "http" {
            guard Self.isAllowedPlainHTTPHost(host) else {
                throw DarkyBoardConfigError.disallowedHost(host)
            }
        }
        if let port = components.port, !(1...65535).contains(port) {
            throw DarkyBoardConfigError.invalidURL("port out of range")
        }
        while components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        guard let normalized = components.url else {
            throw DarkyBoardConfigError.invalidURL("could not normalize URL")
        }
        return normalized
    }

    static func isAllowedPlainHTTPHost(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber) else {
                return false
            }
            if part.count > 1 && part.first == "0" {
                return false
            }
            guard let value = UInt8(part) else { return false }
            octets.append(value)
        }

        var addr = in_addr()
        guard inet_pton(AF_INET, host, &addr) == 1 else { return false }

        // 127.0.0.0/8 (IPv4 loopback)
        if octets[0] == 127 {
            return true
        }
        // 100.64.0.0/10 (Tailscale CGNAT: 100.64.0.0 - 100.127.255.255)
        if octets[0] == 100 && (64...127).contains(octets[1]) {
            return true
        }
        return false
    }

    /// Validates bearer token matching Darky's auth rules and blocking header injection.
    static func validateBearerToken(_ raw: String) throws -> String {
        for byte in raw.utf8 {
            if byte < 0x20 || byte == 0x7F {
                throw DarkyBoardConfigError.invalidToken("token must not contain control characters")
            }
        }
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        guard !trimmed.isEmpty else {
            throw DarkyBoardConfigError.invalidToken("token cannot be empty")
        }
        guard trimmed.utf8.count <= maxTokenLength else {
            throw DarkyBoardConfigError.invalidToken("token exceeds \(maxTokenLength) bytes")
        }
        guard trimmed.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
            throw DarkyBoardConfigError.invalidToken("token must contain only printable ASCII without whitespace")
        }
        return trimmed
    }

    private static func firstNonEmpty(_ env: [String: String], keys: [String]) -> String? {
        for key in keys {
            if let value = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    /// Preserves raw characters (including control characters) so `validateBearerToken` rejects them.
    private static func firstPresentNonEmpty(_ env: [String: String], keys: [String]) -> String? {
        for key in keys {
            if let value = env[key], !value.isEmpty {
                return value
            }
        }
        return nil
    }
}

// MARK: - Transport Abstraction

struct DarkyBoardHTTPResponse: Sendable, Equatable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data

    init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        var normalized: [String: String] = [:]
        normalized.reserveCapacity(headers.count)
        for (key, value) in headers {
            normalized[key.lowercased()] = value
        }
        self.headers = normalized
        self.body = body
    }

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

protocol DarkyBoardTransport: Sendable {
    func send(_ request: URLRequest) async throws -> DarkyBoardHTTPResponse
}

final class URLSessionDarkyBoardTransport: DarkyBoardTransport, @unchecked Sendable {
    private let session: URLSession

    init(timeout: TimeInterval = DarkyBoardConfig.defaultTimeoutSeconds) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = max(0.5, timeout)
        configuration.timeoutIntervalForResource = max(1.0, timeout)
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    func send(_ request: URLRequest) async throws -> DarkyBoardHTTPResponse {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DarkyBoardClientError.invalidResponse("Non-HTTP response received")
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            headers[String(describing: key).lowercased()] = String(describing: value)
        }
        return DarkyBoardHTTPResponse(statusCode: http.statusCode, headers: headers, body: data)
    }
}

// MARK: - Client Errors

enum DarkyBoardClientError: Error, Equatable, Sendable {
    case invalidTaskID(String)
    case invalidRequest(String)
    case bodyTooLarge(Int, max: Int)
    case unauthorized(message: String)
    case forbidden(code: String, message: String)
    case notFound(message: String)
    case conflict(code: String, message: String)
    case rateLimited(retryAfter: Int?, message: String)
    case serverUnavailable(statusCode: Int, code: String, message: String)
    case httpError(statusCode: Int, code: String, message: String, details: [String])
    case invalidResponse(String)
    case transportFailure(String)
}

// MARK: - Wire Models

struct DarkyBoardActor: Sendable, Equatable {
    let name: String
    let raw: [String: DarkyBoardJSONValue]

    init(from raw: [String: DarkyBoardJSONValue]) throws {
        guard let name = raw["name"]?.stringValue, !name.isEmpty else {
            throw DarkyBoardClientError.invalidResponse("Actor response missing name")
        }
        self.name = name
        self.raw = raw
    }

    func payload() -> [String: Any] {
        raw.mapValues(\.foundationObject)
    }
}

struct DarkyBoardTask: Sendable, Equatable {
    let id: String
    let channel: String?
    let title: String?
    let body: String?
    let status: String?
    let labels: [String]
    let linearIssue: String?
    let attempt: Int
    let leaseToken: String?
    let leaseExpiresAt: String?
    let claimedBy: String?
    let idempotencyKey: String?
    let replayed: Bool
    let result: DarkyBoardJSONValue?
    let raw: [String: DarkyBoardJSONValue]

    init(from raw: [String: DarkyBoardJSONValue]) throws {
        guard let id = raw["id"]?.identifierString, !id.isEmpty else {
            throw DarkyBoardClientError.invalidResponse("Task response missing id")
        }
        self.id = id
        self.channel = raw["channel"]?.stringValue
        self.title = raw["title"]?.stringValue
        self.body = raw["body"]?.stringValue
        self.status = raw["status"]?.stringValue
        self.labels = raw["labels"]?.stringArrayValue ?? []
        self.linearIssue = raw["linear_issue"]?.stringValue
        self.attempt = raw["attempt"]?.intValue ?? raw["attempts"]?.intValue ?? 0
        self.leaseToken = raw["lease_token"]?.stringValue
        self.leaseExpiresAt = raw["lease_expires_at"]?.stringValue
        self.claimedBy = raw["claimed_by"]?.stringValue ?? raw["holder"]?.stringValue ?? raw["owner"]?.stringValue
        self.idempotencyKey = raw["idempotency_key"]?.stringValue
        self.replayed = raw["replayed"]?.boolValue ?? false
        self.result = raw["result"]
        self.raw = raw
    }

    func payload() -> [String: Any] {
        raw.mapValues(\.foundationObject)
    }
}

struct DarkyBoardPost: Sendable, Equatable {
    let id: String?
    let taskID: String?
    let body: String
    let payload: DarkyBoardJSONValue?
    let payloadSchema: String?
    let isInternal: Bool
    let raw: [String: DarkyBoardJSONValue]

    init(from raw: [String: DarkyBoardJSONValue]) {
        self.id = raw["id"]?.identifierString
        self.taskID = raw["task_id"]?.identifierString
        self.body = raw["body"]?.stringValue ?? ""
        self.payload = raw["payload"]
        self.payloadSchema = raw["payload_schema"]?.stringValue
        self.isInternal = raw["internal"]?.boolValue ?? false
        self.raw = raw
    }

    func foundationPayload() -> [String: Any] {
        raw.mapValues(\.foundationObject)
    }
}

struct DarkyBoardReceipt: Sendable, Equatable {
    let taskID: String?
    let raw: [String: DarkyBoardJSONValue]

    init(from raw: [String: DarkyBoardJSONValue]) {
        self.taskID = raw["task_id"]?.identifierString
        self.raw = raw
    }

    func payload() -> [String: Any] {
        raw.mapValues(\.foundationObject)
    }
}

struct DarkyBoardEventsPage: Sendable, Equatable {
    let events: [[String: DarkyBoardJSONValue]]
    let cursor: Int64
}

struct DarkyBoardCreateTaskRequest: Sendable, Equatable {
    let channel: String
    let title: String
    let body: String?
    let labels: [String]?
    let linearIssue: String?
    let deps: [Int64]?
    let delaySeconds: Int?
    let maxAttempts: Int?
    let resultSchema: String?
    let excludeDepVendors: Bool?
    let idempotencyKey: String?
    let requireAssignment: Bool?

    init(
        channel: String,
        title: String,
        body: String? = nil,
        labels: [String]? = nil,
        linearIssue: String? = nil,
        deps: [Int64]? = nil,
        delaySeconds: Int? = nil,
        maxAttempts: Int? = nil,
        resultSchema: String? = nil,
        excludeDepVendors: Bool? = nil,
        idempotencyKey: String? = nil,
        requireAssignment: Bool? = nil
    ) {
        self.channel = channel
        self.title = title
        self.body = body
        self.labels = labels
        self.linearIssue = linearIssue
        self.deps = deps
        self.delaySeconds = delaySeconds
        self.maxAttempts = maxAttempts
        self.resultSchema = resultSchema
        self.excludeDepVendors = excludeDepVendors
        self.idempotencyKey = idempotencyKey
        self.requireAssignment = requireAssignment
    }
}

// MARK: - HTTP Client

final class DarkyBoardClient: Sendable {
    static let maxBodyBytes = 512 * 1024

    /// Exact allowed field sets matching `_FIELDS` in Darky's `agent_board/api.py`.
    static let allowedFields: [String: Set<String>] = [
        "create": [
            "channel", "title", "body", "labels", "linear_issue", "deps", "delay_seconds",
            "max_attempts", "result_schema", "exclude_dep_vendors", "idempotency_key",
            "require_assignment",
        ],
        "claim": ["channel", "labels", "lease_seconds", "wait"],
        "renew": ["lease_token", "lease_seconds"],
        "posts": ["lease_token", "body", "payload", "payload_schema", "internal"],
        "complete": ["lease_token", "result", "schema", "receipt"],
        "fail": ["lease_token", "error", "final"],
        "cancel": ["reason"],
        "labels": ["add", "remove"],
    ]

    let config: DarkyBoardConfig
    private let transport: DarkyBoardTransport

    init(config: DarkyBoardConfig, transport: DarkyBoardTransport? = nil) {
        self.config = config
        self.transport = transport ?? URLSessionDarkyBoardTransport(timeout: config.requestTimeout)
    }

    static func validateTaskID(_ taskID: String) throws -> String {
        let trimmed = taskID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 18,
              trimmed.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            throw DarkyBoardClientError.invalidTaskID(taskID)
        }
        return trimmed
    }

    // MARK: Endpoints

    func me() async throws -> DarkyBoardActor {
        let object = try await sendJSON(
            method: "GET",
            path: "/board/v1/me",
            expectedStatuses: [200]
        )
        return try DarkyBoardActor(from: object)
    }

    func createTask(_ request: DarkyBoardCreateTaskRequest) async throws -> DarkyBoardTask {
        var fields: [String: DarkyBoardJSONValue] = [
            "channel": .string(request.channel),
            "title": .string(request.title),
        ]
        if let body = request.body {
            fields["body"] = .string(body)
        }
        if let labels = request.labels {
            fields["labels"] = .array(labels.map { .string($0) })
        }
        if let linearIssue = request.linearIssue {
            fields["linear_issue"] = .string(linearIssue)
        }
        if let deps = request.deps {
            fields["deps"] = .array(deps.map { .int($0) })
        }
        if let delaySeconds = request.delaySeconds {
            fields["delay_seconds"] = .int(Int64(delaySeconds))
        }
        if let maxAttempts = request.maxAttempts {
            fields["max_attempts"] = .int(Int64(maxAttempts))
        }
        if let resultSchema = request.resultSchema {
            fields["result_schema"] = .string(resultSchema)
        }
        if let excludeDepVendors = request.excludeDepVendors {
            fields["exclude_dep_vendors"] = .bool(excludeDepVendors)
        }
        if let idempotencyKey = request.idempotencyKey {
            guard !idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DarkyBoardClientError.invalidRequest("idempotency_key cannot be empty")
            }
            fields["idempotency_key"] = .string(idempotencyKey)
        }
        if let requireAssignment = request.requireAssignment {
            fields["require_assignment"] = .bool(requireAssignment)
        }

        let object = try await sendJSON(
            method: "POST",
            path: "/board/v1/tasks",
            bodyVerb: "create",
            bodyFields: fields,
            expectedStatuses: [200, 201]
        )
        return try DarkyBoardTask(from: object)
    }

    func listTasks(
        channel: String? = nil,
        status: String? = nil,
        labels: [String] = [],
        limit: Int = 50
    ) async throws -> [DarkyBoardTask] {
        var queryItems: [URLQueryItem] = []
        if let channel, !channel.isEmpty {
            queryItems.append(URLQueryItem(name: "channel", value: channel))
        }
        if let status, !status.isEmpty {
            queryItems.append(URLQueryItem(name: "status", value: status))
        }
        for label in labels where !label.isEmpty {
            queryItems.append(URLQueryItem(name: "label", value: label))
        }
        queryItems.append(URLQueryItem(name: "limit", value: String(max(1, limit))))

        let object = try await sendJSON(
            method: "GET",
            path: "/board/v1/tasks",
            queryItems: queryItems,
            expectedStatuses: [200]
        )
        guard let rawTasks = object["tasks"]?.arrayValue else {
            throw DarkyBoardClientError.invalidResponse("listTasks response missing tasks array")
        }
        return try rawTasks.map { value in
            guard let taskDict = value.objectValue else {
                throw DarkyBoardClientError.invalidResponse("listTasks entry must be a JSON object")
            }
            return try DarkyBoardTask(from: taskDict)
        }
    }

    func getTask(
        id: String,
        postsAfter: Int = 0,
        postsLimit: Int = 50
    ) async throws -> DarkyBoardTask {
        let validID = try Self.validateTaskID(id)
        let queryItems = [
            URLQueryItem(name: "posts_after", value: String(max(0, postsAfter))),
            URLQueryItem(name: "posts_limit", value: String(max(1, postsLimit))),
        ]
        let object = try await sendJSON(
            method: "GET",
            path: "/board/v1/tasks/\(validID)",
            queryItems: queryItems,
            expectedStatuses: [200]
        )
        return try DarkyBoardTask(from: object)
    }

    func claim(
        channel: String,
        labels: [String]? = nil,
        leaseSeconds: Int = 600,
        wait: Int = 0
    ) async throws -> DarkyBoardTask? {
        var fields: [String: DarkyBoardJSONValue] = [
            "channel": .string(channel),
            "lease_seconds": .int(Int64(max(1, leaseSeconds))),
            "wait": .int(Int64(max(0, wait))),
        ]
        if let labels, !labels.isEmpty {
            fields["labels"] = .array(labels.map { .string($0) })
        }

        let timeout = wait > 0 ? max(config.requestTimeout, TimeInterval(wait) + 5.0) : config.requestTimeout
        let object = try await sendJSON(
            method: "POST",
            path: "/board/v1/tasks/claim",
            bodyVerb: "claim",
            bodyFields: fields,
            timeout: timeout,
            expectedStatuses: [200]
        )
        guard let taskValue = object["task"] else {
            throw DarkyBoardClientError.invalidResponse("claim response missing task field")
        }
        if case .null = taskValue {
            return nil
        }
        guard let taskDict = taskValue.objectValue else {
            throw DarkyBoardClientError.invalidResponse("claim response task must be an object or null")
        }
        return try DarkyBoardTask(from: taskDict)
    }

    func renew(
        taskID: String,
        leaseToken: String,
        leaseSeconds: Int = 600
    ) async throws -> DarkyBoardTask {
        let validID = try Self.validateTaskID(taskID)
        guard !leaseToken.isEmpty else {
            throw DarkyBoardClientError.invalidRequest("lease_token cannot be empty")
        }
        let fields: [String: DarkyBoardJSONValue] = [
            "lease_token": .string(leaseToken),
            "lease_seconds": .int(Int64(max(1, leaseSeconds))),
        ]
        let object = try await sendJSON(
            method: "POST",
            path: "/board/v1/tasks/\(validID)/renew",
            bodyVerb: "renew",
            bodyFields: fields,
            expectedStatuses: [200]
        )
        return try DarkyBoardTask(from: object)
    }

    func post(
        taskID: String,
        leaseToken: String,
        body: String,
        payload: DarkyBoardJSONValue? = nil,
        payloadSchema: String? = nil,
        isInternal: Bool = false
    ) async throws -> DarkyBoardPost {
        let validID = try Self.validateTaskID(taskID)
        guard !leaseToken.isEmpty else {
            throw DarkyBoardClientError.invalidRequest("lease_token cannot be empty")
        }
        var fields: [String: DarkyBoardJSONValue] = [
            "lease_token": .string(leaseToken),
            "body": .string(body),
            "internal": .bool(isInternal),
        ]
        if let payload {
            fields["payload"] = payload
        }
        if let payloadSchema {
            fields["payload_schema"] = .string(payloadSchema)
        }
        let object = try await sendJSON(
            method: "POST",
            path: "/board/v1/tasks/\(validID)/posts",
            bodyVerb: "posts",
            bodyFields: fields,
            expectedStatuses: [201]
        )
        return DarkyBoardPost(from: object)
    }

    func complete(
        taskID: String,
        leaseToken: String,
        result: DarkyBoardJSONValue? = nil,
        schema: String? = nil,
        receipt: DarkyBoardJSONValue? = nil
    ) async throws -> DarkyBoardTask {
        let validID = try Self.validateTaskID(taskID)
        guard !leaseToken.isEmpty else {
            throw DarkyBoardClientError.invalidRequest("lease_token cannot be empty")
        }
        var fields: [String: DarkyBoardJSONValue] = [
            "lease_token": .string(leaseToken),
        ]
        if let result {
            fields["result"] = result
        }
        if let schema {
            fields["schema"] = .string(schema)
        }
        if let receipt {
            fields["receipt"] = receipt
        }
        let object = try await sendJSON(
            method: "POST",
            path: "/board/v1/tasks/\(validID)/complete",
            bodyVerb: "complete",
            bodyFields: fields,
            expectedStatuses: [200]
        )
        return try DarkyBoardTask(from: object)
    }

    func fail(
        taskID: String,
        leaseToken: String,
        error: String,
        final: Bool = false
    ) async throws -> DarkyBoardTask {
        let validID = try Self.validateTaskID(taskID)
        guard !leaseToken.isEmpty else {
            throw DarkyBoardClientError.invalidRequest("lease_token cannot be empty")
        }
        let fields: [String: DarkyBoardJSONValue] = [
            "lease_token": .string(leaseToken),
            "error": .string(error),
            "final": .bool(final),
        ]
        let object = try await sendJSON(
            method: "POST",
            path: "/board/v1/tasks/\(validID)/fail",
            bodyVerb: "fail",
            bodyFields: fields,
            expectedStatuses: [200]
        )
        return try DarkyBoardTask(from: object)
    }

    func cancel(
        taskID: String,
        reason: String = ""
    ) async throws -> DarkyBoardTask {
        let validID = try Self.validateTaskID(taskID)
        let fields: [String: DarkyBoardJSONValue] = [
            "reason": .string(reason),
        ]
        let object = try await sendJSON(
            method: "POST",
            path: "/board/v1/tasks/\(validID)/cancel",
            bodyVerb: "cancel",
            bodyFields: fields,
            expectedStatuses: [200]
        )
        return try DarkyBoardTask(from: object)
    }

    func getReceipt(taskID: String) async throws -> DarkyBoardReceipt {
        let validID = try Self.validateTaskID(taskID)
        let object = try await sendJSON(
            method: "GET",
            path: "/board/v1/tasks/\(validID)/receipt",
            expectedStatuses: [200]
        )
        return DarkyBoardReceipt(from: object)
    }

    func events(
        after: Int64 = 0,
        wait: Int = 0,
        channel: String? = nil,
        limit: Int = 100
    ) async throws -> DarkyBoardEventsPage {
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "after", value: String(max(0, after))),
            URLQueryItem(name: "wait", value: String(max(0, wait))),
            URLQueryItem(name: "limit", value: String(max(1, limit))),
        ]
        if let channel, !channel.isEmpty {
            queryItems.append(URLQueryItem(name: "channel", value: channel))
        }
        let timeout = wait > 0 ? max(config.requestTimeout, TimeInterval(wait) + 5.0) : config.requestTimeout
        let object = try await sendJSON(
            method: "GET",
            path: "/board/v1/events",
            queryItems: queryItems,
            timeout: timeout,
            expectedStatuses: [200]
        )
        guard let rawEvents = object["events"]?.arrayValue else {
            throw DarkyBoardClientError.invalidResponse("events response missing events array")
        }
        let events = try rawEvents.map { value -> [String: DarkyBoardJSONValue] in
            guard let dict = value.objectValue else {
                throw DarkyBoardClientError.invalidResponse("event entry must be a JSON object")
            }
            return dict
        }
        let cursor = object["cursor"]?.int64Value ?? after
        return DarkyBoardEventsPage(events: events, cursor: cursor)
    }

    // MARK: Request Encoding & Error Mapping

    private func sendJSON(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        bodyVerb: String? = nil,
        bodyFields: [String: DarkyBoardJSONValue]? = nil,
        timeout: TimeInterval? = nil,
        expectedStatuses: Set<Int>
    ) async throws -> [String: DarkyBoardJSONValue] {
        guard var components = URLComponents(url: config.baseURL, resolvingAgainstBaseURL: false) else {
            throw DarkyBoardClientError.invalidRequest("Could not decompose board base URL")
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + path
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw DarkyBoardClientError.invalidRequest("Could not build request URL for \(path)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout ?? config.requestTimeout
        request.setValue("Bearer \(config.bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if let bodyFields {
            if let bodyVerb, let allowed = Self.allowedFields[bodyVerb] {
                let unknown = Set(bodyFields.keys).subtracting(allowed)
                if !unknown.isEmpty {
                    let sorted = unknown.sorted().joined(separator: ", ")
                    throw DarkyBoardClientError.invalidRequest("Unknown fields for \(bodyVerb): \(sorted)")
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let bodyData: Data
            do {
                bodyData = try encoder.encode(DarkyBoardJSONValue.object(bodyFields))
            } catch {
                throw DarkyBoardClientError.invalidRequest("Failed to encode JSON body: \(error.localizedDescription)")
            }
            guard bodyData.count <= Self.maxBodyBytes else {
                throw DarkyBoardClientError.bodyTooLarge(bodyData.count, max: Self.maxBodyBytes)
            }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(String(bodyData.count), forHTTPHeaderField: "Content-Length")
            request.httpBody = bodyData
        }

        let response: DarkyBoardHTTPResponse
        do {
            response = try await transport.send(request)
        } catch let error as DarkyBoardClientError {
            throw error
        } catch {
            throw DarkyBoardClientError.transportFailure(error.localizedDescription)
        }

        guard expectedStatuses.contains(response.statusCode) else {
            throw mapHTTPError(response)
        }

        guard let decoded = try? JSONDecoder().decode(DarkyBoardJSONValue.self, from: response.body),
              let object = decoded.objectValue else {
            throw DarkyBoardClientError.invalidResponse("Expected JSON object response from \(path)")
        }
        return object
    }

    private func mapHTTPError(_ response: DarkyBoardHTTPResponse) -> DarkyBoardClientError {
        let parsed = (try? JSONDecoder().decode(DarkyBoardJSONValue.self, from: response.body))?.objectValue
        let code = parsed?["error"]?.stringValue ?? "http_\(response.statusCode)"
        let message = parsed?["message"]?.stringValue ?? HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
        let details = parsed?["details"]?.stringArrayValue ?? []
        let retryAfter = response.header("retry-after").flatMap(Int.init)

        switch response.statusCode {
        case 401:
            return .unauthorized(message: message)
        case 403:
            return .forbidden(code: code, message: message)
        case 404:
            return .notFound(message: message)
        case 409, 410:
            return .conflict(code: code, message: message)
        case 429:
            return .rateLimited(retryAfter: retryAfter, message: message)
        case 502, 503, 504:
            return .serverUnavailable(statusCode: response.statusCode, code: code, message: message)
        default:
            return .httpError(statusCode: response.statusCode, code: code, message: message, details: details)
        }
    }
}
