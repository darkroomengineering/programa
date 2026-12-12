import Darwin
import Foundation
import SQLite3

// MARK: - Browsee Runtime Bridge

public struct BrowseeRuntimeManifest: Codable, Sendable, Equatable {
    public let version: String
    public let pid: UInt32
    public let mcpSocket: String
    public let mcpCommand: String?
    public let syncUrl: String?
    public let profile: String
    public let startedAt: String

    enum CodingKeys: String, CodingKey {
        case version
        case pid
        case mcpSocket = "mcp_socket"
        case mcpCommand = "mcp_command"
        case syncUrl = "sync_url"
        case profile
        case startedAt = "started_at"
    }

    public init(
        version: String,
        pid: UInt32,
        mcpSocket: String,
        mcpCommand: String? = nil,
        syncUrl: String? = nil,
        profile: String,
        startedAt: String
    ) {
        self.version = version
        self.pid = pid
        self.mcpSocket = mcpSocket
        self.mcpCommand = mcpCommand
        self.syncUrl = syncUrl
        self.profile = profile
        self.startedAt = startedAt
    }
}

/// Where a bridge registers per-seat cleanups. The default is the seat's own `SeatScope`; a
/// `SeatPlugin` swaps in its plugin scope so unloading the plugin also releases what it holds.
public struct SeatScopeResolver: Sendable {
    public let scope: @Sendable (_ seatId: String) -> SeatScope
    public let existingScope: @Sendable (_ seatId: String) -> SeatScope?

    public init(
        scope: @escaping @Sendable (_ seatId: String) -> SeatScope,
        existingScope: @escaping @Sendable (_ seatId: String) -> SeatScope?
    ) {
        self.scope = scope
        self.existingScope = existingScope
    }

    public static let seatRegistry = SeatScopeResolver(
        scope: { SeatScopeRegistry.shared.scope(forSeatId: $0) },
        existingScope: { SeatScopeRegistry.shared.existingScope(forSeatId: $0) }
    )
}

public final class BrowseeRuntimeBridge: @unchecked Sendable {
    public static let shared = BrowseeRuntimeBridge()

    private static let maxManifestBytes: Int = 64 * 1024

    private struct LeaseKey: Hashable {
        let seatId: String
        let tabId: String
    }

    private let leaseLock = NSLock()
    private var leasedTabsBySeat: [String: Set<String>] = [:]
    private var leaseTokens: [LeaseKey: UUID] = [:]
    private var _scopeResolver: SeatScopeResolver = .seatRegistry

    public init() {}

    public var scopeResolver: SeatScopeResolver {
        get { leaseLock.withLock { _scopeResolver } }
        set { leaseLock.withLock { _scopeResolver = newValue } }
    }

    public func manifestURL() -> URL {
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !xdg.isEmpty
        {
            let expanded = NSString(string: xdg).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
                .appendingPathComponent("browsee", isDirectory: true)
                .appendingPathComponent("runtime.json")
        }

        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("browsee", isDirectory: true)
            .appendingPathComponent("runtime.json")
    }

    public func loadLiveManifest() -> BrowseeRuntimeManifest? {
        let path = manifestURL().path
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard st.st_size > 0, st.st_size <= off_t(Self.maxManifestBytes) else { return nil }
        guard st.st_uid == geteuid() else { return nil }
        guard (st.st_mode & 0o777) == 0o600 else { return nil }

        guard let data = readBoundedData(from: fd, maxBytes: Self.maxManifestBytes) else {
            return nil
        }

        guard let manifest = try? JSONDecoder().decode(BrowseeRuntimeManifest.self, from: data) else {
            return nil
        }

        guard manifest.pid > 0, manifest.pid <= UInt32(Int32.max) else { return nil }
        let alive = kill(pid_t(manifest.pid), 0) == 0 || errno == EPERM
        guard alive else { return nil }

        return manifest
    }

    public func mcpExecutablePath(from manifest: BrowseeRuntimeManifest) -> String? {
        let fm = FileManager.default
        if let rawCommand = manifest.mcpCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawCommand.isEmpty
        {
            let expanded = NSString(string: rawCommand).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return expanded
            }

            let siblingDir = URL(fileURLWithPath: expanded).deletingLastPathComponent()
            for candidateName in ["browsee-mcp", "browsee"] {
                let candidate = siblingDir.appendingPathComponent(candidateName).path
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }

        let localBin = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
        for candidate in [
            "/opt/homebrew/bin/browsee-mcp",
            "/usr/local/bin/browsee-mcp",
            localBin.appendingPathComponent("browsee-mcp").path,
        ] where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }

        return browseeCLIPath(from: manifest)
    }

    public func browseeCLIPath(from manifest: BrowseeRuntimeManifest?) -> String? {
        let fm = FileManager.default
        let localBinPath = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("browsee")
            .path

        var candidates = [
            "/opt/homebrew/bin/browsee",
            "/usr/local/bin/browsee",
            localBinPath,
        ]

        if let rawCommand = manifest?.mcpCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawCommand.isEmpty
        {
            let expanded = NSString(string: rawCommand).expandingTildeInPath
            let sibling = URL(fileURLWithPath: expanded)
                .deletingLastPathComponent()
                .appendingPathComponent("browsee")
                .path
            candidates.append(sibling)
        }

        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    public func recordLease(tabId: String, seatId: String) {
        let key = LeaseKey(seatId: seatId, tabId: tabId)
        let leaseToken = UUID()
        leaseLock.lock()
        leasedTabsBySeat[seatId, default: []].insert(tabId)
        leaseTokens[key] = leaseToken
        leaseLock.unlock()

        let scope = scopeResolver.scope(seatId)
        scope.registerBrowseeTabLease(tabId: tabId) { [weak self] in
            self?.releaseTrackedLeaseOffMain(tabId: tabId, seatId: seatId, expectedToken: leaseToken)
        }
    }

    private func releaseTrackedLeaseOffMain(tabId: String, seatId: String, expectedToken: UUID) {
        guard removeTrackedLeaseIfMatching(tabId: tabId, seatId: seatId, expectedToken: expectedToken) else {
            return
        }
        Task.detached(priority: .utility) { [weak self] in
            await self?.releaseRemoteLeaseIfNotReacquired(tabId: tabId, seatId: seatId, releasedToken: expectedToken)
        }
    }

    private func releaseRemoteLeaseIfNotReacquired(tabId: String, seatId: String, releasedToken: UUID) async {
        // If a resumed seat already reacquired this (seatId, tabId) with a newer token before
        // our detached task ran, do not revoke the replacement lease.
        let key = LeaseKey(seatId: seatId, tabId: tabId)
        let currentToken = leaseLock.withLock { leaseTokens[key] }
        if let currentToken, currentToken != releasedToken {
            return
        }

        if let cliPath = browseeCLIPath(from: loadLiveManifest()) {
            _ = await runProcessOffMain(
                executablePath: cliPath,
                arguments: ["lease", "release", tabId, "--seat", seatId]
            )
        }
    }

    public func leasedTabs(forSeatId seatId: String) -> Set<String> {
        leaseLock.lock()
        defer { leaseLock.unlock() }
        return leasedTabsBySeat[seatId] ?? []
    }

    public func acquireLease(
        tabId: String,
        seatId: String,
        owner: String? = nil,
        ttlSecs: Int = 300
    ) async -> Bool {
        if let cliPath = browseeCLIPath(from: loadLiveManifest()) {
            var arguments = ["lease", "acquire", tabId, "--seat", seatId]
            if let owner = owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                arguments.append(contentsOf: ["--owner", owner])
            }
            arguments.append(contentsOf: ["--ttl", String(max(1, ttlSecs))])

            guard let status = await runProcessOffMain(executablePath: cliPath, arguments: arguments),
                status == 0
            else {
                return false
            }
        }

        recordLease(tabId: tabId, seatId: seatId)
        return true
    }

    public func releaseLease(tabId: String, seatId: String) async {
        let key = LeaseKey(seatId: seatId, tabId: tabId)
        let tokenAtCall = leaseLock.withLock { leaseTokens[key] }

        if let cliPath = browseeCLIPath(from: loadLiveManifest()) {
            _ = await runProcessOffMain(
                executablePath: cliPath,
                arguments: ["lease", "release", tabId, "--seat", seatId]
            )
        }

        if let tokenAtCall {
            guard removeTrackedLeaseIfMatching(tabId: tabId, seatId: seatId, expectedToken: tokenAtCall) else {
                return
            }
        } else {
            removeTrackedLease(tabId: tabId, seatId: seatId)
        }

        if let scope = scopeResolver.existingScope(seatId) {
            scope.unregister(id: tabId, kind: .browseeTabLease)
        }
    }

    public func releaseAllLeases(forSeatId seatId: String) {
        leaseLock.lock()
        let tabIds = leasedTabsBySeat.removeValue(forKey: seatId) ?? []
        var releasedTokens: [String: UUID] = [:]
        for tabId in tabIds {
            let key = LeaseKey(seatId: seatId, tabId: tabId)
            if let token = leaseTokens.removeValue(forKey: key) {
                releasedTokens[tabId] = token
            }
        }
        leaseLock.unlock()

        if let scope = scopeResolver.existingScope(seatId) {
            for tabId in tabIds {
                scope.unregister(id: tabId, kind: .browseeTabLease)
            }
        }

        guard !tabIds.isEmpty else { return }

        Task.detached(priority: .utility) { [weak self] in
            for tabId in tabIds {
                guard let self else { return }
                let token = releasedTokens[tabId] ?? UUID()
                await self.releaseRemoteLeaseIfNotReacquired(tabId: tabId, seatId: seatId, releasedToken: token)
            }
        }
    }

    public func operatorPromptSummary() -> String? {
        guard let manifest = loadLiveManifest() else { return nil }

        var lines: [String] = [
            "## Browsee Browser Runtime",
            "- Version: \(manifest.version)",
            "- Profile: \(manifest.profile)",
        ]
        if let syncUrl = manifest.syncUrl, !syncUrl.isEmpty {
            lines.append("- Sync URL: \(syncUrl)")
        }
        lines.append(
            "- Tab Coordination: Call `mcp__browsee__tab_lease_acquire(tab_id, seat_id)` before interacting with a browser tab and `tab_lease_release` when done so parallel seats never collide."
        )
        return lines.joined(separator: "\n")
    }

    public func statusSnapshot() -> [String: Any] {
        let url = manifestURL()
        let manifest = loadLiveManifest()

        var snapshot: [String: Any] = [
            "available": manifest != nil,
            "path": url.path,
        ]
        if let manifest {
            snapshot["version"] = manifest.version
            snapshot["profile"] = manifest.profile
            if let syncUrl = manifest.syncUrl {
                snapshot["syncUrl"] = syncUrl
            }
            if let mcpCommand = manifest.mcpCommand {
                snapshot["mcpCommand"] = mcpCommand
            }
            snapshot["pid"] = manifest.pid
        }
        return snapshot
    }

    @discardableResult
    private func removeTrackedLeaseIfMatching(tabId: String, seatId: String, expectedToken: UUID) -> Bool {
        let key = LeaseKey(seatId: seatId, tabId: tabId)
        leaseLock.lock()
        defer { leaseLock.unlock() }
        guard leaseTokens[key] == expectedToken else { return false }
        leaseTokens.removeValue(forKey: key)
        if var tabs = leasedTabsBySeat[seatId] {
            tabs.remove(tabId)
            if tabs.isEmpty {
                leasedTabsBySeat.removeValue(forKey: seatId)
            } else {
                leasedTabsBySeat[seatId] = tabs
            }
        }
        return true
    }

    private func removeTrackedLease(tabId: String, seatId: String) {
        let key = LeaseKey(seatId: seatId, tabId: tabId)
        leaseLock.lock()
        defer { leaseLock.unlock() }
        leaseTokens.removeValue(forKey: key)
        guard var tabs = leasedTabsBySeat[seatId] else { return }
        tabs.remove(tabId)
        if tabs.isEmpty {
            leasedTabsBySeat.removeValue(forKey: seatId)
        } else {
            leasedTabsBySeat[seatId] = tabs
        }
    }

    private func readBoundedData(from fd: Int32, maxBytes: Int) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)

        while true {
            let bytesRead = Darwin.read(fd, &buffer, buffer.count)
            if bytesRead < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if bytesRead == 0 {
                break
            }
            if data.count + bytesRead > maxBytes {
                return nil
            }
            data.append(buffer, count: bytesRead)
        }

        return data
    }

    private func runProcessOffMain(
        executablePath: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = 5.0
    ) async -> Int32? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: nil)
                    return
                }

                let deadline = Date().addingTimeInterval(timeoutSeconds)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if process.isRunning {
                    process.terminate()
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: process.terminationStatus)
            }
        }
    }
}

// MARK: - Backbone Shared-Brain Context-Pack Bridge

public struct BackboneContextPack: Codable, Sendable, Equatable {
    public let id: String
    public let scope: String
    public let namespace: String
    public let title: String
    public let body: String
    public let tags: [String]
    public let source: String
    public let author: String
    public let updatedAt: String
    public let version: Int
    public let links: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case scope
        case namespace
        case title
        case body
        case tags
        case source
        case author
        case updatedAt = "updated_at"
        case version
        case links
    }

    public init(
        id: String,
        scope: String,
        namespace: String,
        title: String,
        body: String,
        tags: [String],
        source: String,
        author: String,
        updatedAt: String,
        version: Int,
        links: [String]
    ) {
        self.id = id
        self.scope = scope
        self.namespace = namespace
        self.title = title
        self.body = body
        self.tags = tags
        self.source = source
        self.author = author
        self.updatedAt = updatedAt
        self.version = version
        self.links = links
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.scope = try container.decode(String.self, forKey: .scope)
        self.namespace = try container.decode(String.self, forKey: .namespace)
        self.title = try container.decode(String.self, forKey: .title)
        self.body = try container.decode(String.self, forKey: .body)
        self.tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.source = try container.decodeIfPresent(String.self, forKey: .source) ?? ""
        self.author = try container.decodeIfPresent(String.self, forKey: .author) ?? ""
        self.updatedAt = try container.decode(String.self, forKey: .updatedAt)
        self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.links = try container.decodeIfPresent([String].self, forKey: .links) ?? []
    }
}

public final class BackboneContextPackBridge: @unchecked Sendable {
    public static let shared = BackboneContextPackBridge()

    private static let defaultLocalHost = "127.0.0.1"
    private static let defaultLocalPort: UInt16 = 8787
    private static let httpTimeoutSeconds: TimeInterval = 1.5

    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.httpTimeoutSeconds
        config.timeoutIntervalForResource = Self.httpTimeoutSeconds
        self.session = URLSession(configuration: config)
    }

    public func configuredBaseURL() -> URL? {
        let env = ProcessInfo.processInfo.environment
        for key in ["BRAIN_URL", "SHARED_BRAIN_URL"] {
            if let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                !raw.isEmpty,
                let url = URL(string: raw),
                let scheme = url.scheme?.lowercased(),
                scheme == "http" || scheme == "https"
            {
                return url
            }
        }

        if isLoopbackPortReachable(host: Self.defaultLocalHost, port: Self.defaultLocalPort) {
            return URL(string: "http://\(Self.defaultLocalHost):\(Self.defaultLocalPort)")
        }

        return nil
    }

    public func configuredAuthToken() -> String? {
        let env = ProcessInfo.processInfo.environment
        for key in ["MEMORY_TOKEN", "BRAIN_TOKEN"] {
            if let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw
            }
        }
        return nil
    }

    public func defaultDatabaseURL() -> URL {
        if let raw = ProcessInfo.processInfo.environment["DB_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        {
            let expanded = NSString(string: raw).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }

        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".shared-brain", isDirectory: true)
            .appendingPathComponent("index.db")
    }

    public func fetchContextPacks(
        scope: String? = nil,
        namespace: String? = nil,
        limit: Int = 8
    ) async -> [BackboneContextPack] {
        let boundedLimit = max(1, limit)
        let normalizedScope = scope?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedNamespace = namespace?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let baseURL = configuredBaseURL() {
            let httpPacks = await fetchContextPacksOverHTTP(
                baseURL: baseURL,
                scope: normalizedScope,
                namespace: normalizedNamespace,
                limit: boundedLimit
            )
            if !httpPacks.isEmpty {
                return httpPacks
            }
        }

        let dbURL = defaultDatabaseURL()
        return await Task.detached(priority: .utility) {
            Self.queryContextPacksFromSQLite(
                databaseURL: dbURL,
                scope: normalizedScope,
                namespace: normalizedNamespace,
                limit: boundedLimit
            )
        }.value
    }

    public func operatorPromptSummary(
        limit: Int = 5,
        maxTotalChars: Int = 3000
    ) async -> String? {
        guard maxTotalChars > 0 else { return nil }

        let packs = await fetchContextPacks(limit: limit)
        guard !packs.isEmpty else { return nil }

        let header = "## Shared Brain Context Packs"
        guard header.count < maxTotalChars else {
            return String(header.prefix(maxTotalChars))
        }

        var lines: [String] = [header]
        var totalChars = header.count
        let perPackBodyBudget = max(80, (maxTotalChars - header.count) / max(1, packs.count))

        for pack in packs {
            let prefix = "- [\(pack.scope)/\(pack.namespace)] \(pack.title) (\(pack.id)): "
            let remaining = maxTotalChars - totalChars - 1 // newline
            if remaining <= prefix.count {
                break
            }

            let availableForBody = min(perPackBodyBudget, remaining - prefix.count)
            let excerpt = trimmedExcerpt(from: pack.body, maxChars: availableForBody)
            let line = prefix + excerpt
            lines.append(line)
            totalChars += 1 + line.count
        }

        guard lines.count > 1 else { return nil }
        return lines.joined(separator: "\n")
    }

    // MARK: - HTTP Fetch

    private struct PacksEnvelope: Decodable {
        let packs: [BackboneContextPack]
    }

    private struct ItemsEnvelope: Decodable {
        let items: [BackboneContextPack]
    }

    private func fetchContextPacksOverHTTP(
        baseURL: URL,
        scope: String?,
        namespace: String?,
        limit: Int
    ) async -> [BackboneContextPack] {
        let endpointURL = baseURL
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("context-packs")

        guard var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: true) else {
            return []
        }

        var queryItems = components.queryItems ?? []
        if let scope, !scope.isEmpty {
            queryItems.append(URLQueryItem(name: "scope", value: scope))
        }
        if let namespace, !namespace.isEmpty {
            queryItems.append(URLQueryItem(name: "namespace", value: namespace))
        }
        queryItems.append(URLQueryItem(name: "limit", value: String(limit)))
        components.queryItems = queryItems

        guard let requestURL = components.url else { return [] }

        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.httpTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = configuredAuthToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                (200..<300).contains(httpResponse.statusCode)
            else {
                return []
            }

            let decoded = Self.decodeContextPackPayload(data)
            return Array(decoded.prefix(limit))
        } catch {
            return []
        }
    }

    private static func decodeContextPackPayload(_ data: Data) -> [BackboneContextPack] {
        let decoder = JSONDecoder()
        if let array = try? decoder.decode([BackboneContextPack].self, from: data) {
            return array
        }
        if let envelope = try? decoder.decode(PacksEnvelope.self, from: data) {
            return envelope.packs
        }
        if let envelope = try? decoder.decode(ItemsEnvelope.self, from: data) {
            return envelope.items
        }
        return []
    }

    // MARK: - SQLite Fallback

    private static func queryContextPacksFromSQLite(
        databaseURL: URL,
        scope: String?,
        namespace: String?,
        limit: Int
    ) -> [BackboneContextPack] {
        let path = databaseURL.path
        guard FileManager.default.fileExists(atPath: path) else { return [] }

        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }

        let columns = tableColumns(in: db, table: "context_packs")
        guard !columns.isEmpty else { return [] }

        let selectExpressions: [(name: String, fallback: String)] = [
            ("id", "''"),
            ("scope", "''"),
            ("namespace", "''"),
            ("title", "''"),
            ("body", "''"),
            ("tags", "'[]'"),
            ("source", "''"),
            ("author", "''"),
            ("updated_at", "''"),
            ("version", "1"),
            ("links", "'[]'"),
        ]

        let selectClause = selectExpressions
            .map { columns.contains($0.name) ? $0.name : "\($0.fallback) AS \($0.name)" }
            .joined(separator: ", ")

        var whereClauses: [String] = []
        var bindStrings: [String] = []

        if let scope, !scope.isEmpty {
            guard columns.contains("scope") else { return [] }
            whereClauses.append("scope = ?")
            bindStrings.append(scope)
        }
        if let namespace, !namespace.isEmpty {
            guard columns.contains("namespace") else { return [] }
            whereClauses.append("namespace = ?")
            bindStrings.append(namespace)
        }

        var sql = "SELECT \(selectClause) FROM context_packs"
        if !whereClauses.isEmpty {
            sql += " WHERE " + whereClauses.joined(separator: " AND ")
        }
        if columns.contains("updated_at") {
            sql += " ORDER BY updated_at DESC"
        }
        sql += " LIMIT ?"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var bindIndex: Int32 = 1
        for value in bindStrings {
            sqlite3_bind_text(stmt, bindIndex, value, -1, sqliteTransient)
            bindIndex += 1
        }
        sqlite3_bind_int(stmt, bindIndex, Int32(min(limit, Int(Int32.max))))

        var results: [BackboneContextPack] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = columnText(stmt, 0)
            let rowScope = columnText(stmt, 1)
            let rowNamespace = columnText(stmt, 2)
            let title = columnText(stmt, 3)
            let body = columnText(stmt, 4)
            let tags = decodeStringArrayColumn(columnText(stmt, 5))
            let source = columnText(stmt, 6)
            let author = columnText(stmt, 7)
            let updatedAt = columnText(stmt, 8)
            let version = Int(sqlite3_column_int(stmt, 9))
            let links = decodeStringArrayColumn(columnText(stmt, 10))

            results.append(
                BackboneContextPack(
                    id: id,
                    scope: rowScope,
                    namespace: rowNamespace,
                    title: title,
                    body: body,
                    tags: tags,
                    source: source,
                    author: author,
                    updatedAt: updatedAt,
                    version: version,
                    links: links
                )
            )
        }

        return results
    }

    private static func tableColumns(in db: OpaquePointer, table: String) -> Set<String> {
        var stmt: OpaquePointer?
        let sql = "PRAGMA table_info(\(table))"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var columns: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let name = columnText(stmt, 1).lowercased()
            if !name.isEmpty {
                columns.insert(name)
            }
        }
        return columns
    }

    private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cString)
    }

    private static func decodeStringArrayColumn(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if let data = trimmed.data(using: .utf8),
            let decoded = try? JSONDecoder().decode([String].self, from: data)
        {
            return decoded
        }

        return trimmed
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Helpers

    private func isLoopbackPortReachable(host: String, port: UInt16, timeoutMs: Int32 = 150) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return false
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if connectResult == 0 {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollResult = Darwin.poll(&pfd, 1, timeoutMs)
        guard pollResult > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
            return false
        }

        var socketError: Int32 = 0
        var errorLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLen) == 0 else {
            return false
        }
        return socketError == 0
    }

    private func trimmedExcerpt(from body: String, maxChars: Int) -> String {
        guard maxChars > 0 else { return "" }
        let collapsed = body
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard collapsed.count > maxChars else { return collapsed }
        if maxChars <= 3 {
            return String(collapsed.prefix(maxChars))
        }
        return String(collapsed.prefix(maxChars - 3)) + "..."
    }
}
