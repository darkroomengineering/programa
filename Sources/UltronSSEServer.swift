import Foundation
import Network

public final class UltronSSEServer: @unchecked Sendable {
    public static let shared = UltronSSEServer()

    private static let maxHeaderBytes = 16 * 1024
    private static let keepaliveIntervalSeconds = 15

    private struct SSEClient {
        let id: UUID
        let connection: NWConnection
        let kindFilter: Set<UltronEventKind>?
        let seatId: String?

        func matches(_ kind: UltronEventKind) -> Bool {
            guard let kindFilter else { return true }
            return kindFilter.contains(kind)
        }
    }

    private struct SeatSubscriber {
        let id: UUID
        let seatId: String
        let kindFilter: Set<UltronEventKind>?
        weak var scopeRegistry: SeatScopeRegistry?
        let handler: @Sendable (UltronEventEnvelope) -> Void

        func matches(_ kind: UltronEventKind) -> Bool {
            guard let kindFilter else { return true }
            return kindFilter.contains(kind)
        }
    }

    private struct HTTPRequestHead {
        let method: String
        let target: String
        let headers: [String: String]
    }

    private let store: UltronTaskQueueStore
    private let discoveryDirectory: URL
    private let queue = DispatchQueue(label: "com.darkroom.programa.ultron.sse")
    private let queueKey = DispatchSpecificKey<UUID>()
    private let queueID = UUID()
    private let stateLock = NSLock()

    private var listener: NWListener?
    private var keepaliveTimer: DispatchSourceTimer?
    private var clients: [UUID: SSEClient] = [:]
    private var seatSubscribers: [UUID: SeatSubscriber] = [:]

    private var _isRunning = false
    private var _port: UInt16?
    private var _sseURLString: String?
    private var _healthURLString: String?
    private var _socketPath: String?
    private var _clientCount = 0

    public var sseURLString: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _sseURLString
    }

    public var healthURLString: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _healthURLString
    }

    public var port: UInt16? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _port
    }

    public var discoveryFileURL: URL {
        discoveryDirectory.appendingPathComponent("ultron-sse.json", isDirectory: false)
    }

    public init(
        store: UltronTaskQueueStore = .shared,
        discoveryDirectory: URL? = nil
    ) {
        self.store = store
        self.discoveryDirectory = discoveryDirectory
            ?? store.databaseURL.deletingLastPathComponent()
        self.queue.setSpecific(key: queueKey, value: queueID)
    }

    @discardableResult
    private func runOnQueueSync<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) == queueID {
            return work()
        }
        return queue.sync(execute: work)
    }

    public func start(socketPath: String? = nil) {
        queue.async { [weak self] in
            self?.startOnQueue(socketPath: socketPath)
        }
    }

    public func stop() {
        runOnQueueSync {
            self.stopOnQueue()
        }
    }

    public func broadcast(_ envelope: UltronEventEnvelope) {
        queue.async { [weak self] in
            self?.broadcastOnQueue(envelope)
        }
    }

    @discardableResult
    public func subscribe(
        seatId: String,
        kindFilter: Set<UltronEventKind>? = nil,
        scopeRegistry: SeatScopeRegistry = .shared,
        handler: @escaping @Sendable (UltronEventEnvelope) -> Void
    ) -> SeatDisposableToken {
        let id = UUID()
        let subscriber = SeatSubscriber(
            id: id,
            seatId: seatId,
            kindFilter: kindFilter,
            scopeRegistry: scopeRegistry,
            handler: handler
        )
        runOnQueueSync {
            seatSubscribers[id] = subscriber
        }
        return scopeRegistry.scope(forSeatId: seatId).registerSubscription(id: id.uuidString) { [weak self] in
            self?.runOnQueueSync {
                self?.seatSubscribers.removeValue(forKey: id)
            }
        }
    }

    public func activeSeatSubscriptionCount(forSeatId seatId: String) -> Int {
        runOnQueueSync {
            let httpCount = clients.values.filter { $0.seatId == seatId }.count
            let inProcessCount = seatSubscribers.values.filter { $0.seatId == seatId }.count
            return httpCount + inProcessCount
        }
    }

    public func statusSnapshot() -> [String: Any] {
        stateLock.lock()
        let running = _isRunning
        let port = _port ?? 0
        let sseUrl = _sseURLString ?? ""
        let healthUrl = _healthURLString ?? ""
        let clientCount = _clientCount
        let socketPath = _socketPath ?? ""
        stateLock.unlock()

        return [
            "running": running,
            "port": Int(port),
            "sseUrl": sseUrl,
            "healthUrl": healthUrl,
            "clients": clientCount,
            "discoveryPath": discoveryFileURL.path,
            "socketPath": socketPath,
        ]
    }

    // MARK: - Lifecycle (Serial Queue)

    private func startOnQueue(socketPath: String?) {
        if let socketPath {
            stateLock.lock()
            _socketPath = socketPath
            let existingPort = _port
            stateLock.unlock()

            if listener != nil {
                if let existingPort {
                    writeDiscoveryFileOnQueue(port: existingPort, socketPath: socketPath)
                }
                return
            }
        } else if listener != nil {
            return
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let requestedPort = Self.resolveRequestedPort()
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: requestedPort
        )

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            return
        }

        listener = newListener

        newListener.stateUpdateHandler = { [weak self] state in
            self?.handleListenerStateOnQueue(state, listener: newListener)
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleNewConnectionOnQueue(connection)
        }

        newListener.start(queue: queue)
    }

    private func stopOnQueue() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil

        for client in clients.values {
            if let seatId = client.seatId,
               let scope = SeatScopeRegistry.shared.existingScope(forSeatId: seatId) {
                scope.unregister(id: client.id.uuidString, kind: .subscription)
            }
            client.connection.stateUpdateHandler = nil
            client.connection.cancel()
        }
        clients.removeAll()
        for subscriber in seatSubscribers.values {
            if let scope = subscriber.scopeRegistry?.existingScope(forSeatId: subscriber.seatId) {
                scope.unregister(id: subscriber.id.uuidString, kind: .subscription)
            }
        }
        seatSubscribers.removeAll()

        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        stateLock.lock()
        _isRunning = false
        _port = nil
        _sseURLString = nil
        _healthURLString = nil
        _clientCount = 0
        stateLock.unlock()

        try? FileManager.default.removeItem(at: discoveryFileURL)
    }

    private func handleListenerStateOnQueue(_ state: NWListener.State, listener activeListener: NWListener) {
        guard listener === activeListener else { return }
        switch state {
        case .ready:
            guard let boundPort = activeListener.port?.rawValue else { return }
            let sseUrl = "http://127.0.0.1:\(boundPort)/events"
            let healthUrl = "http://127.0.0.1:\(boundPort)/health"

            stateLock.lock()
            _isRunning = true
            _port = boundPort
            _sseURLString = sseUrl
            _healthURLString = healthUrl
            let currentSocketPath = _socketPath
            stateLock.unlock()

            writeDiscoveryFileOnQueue(port: boundPort, socketPath: currentSocketPath)
            startKeepaliveTimerOnQueue()

        case .failed, .cancelled:
            stopOnQueue()

        default:
            break
        }
    }

    private func startKeepaliveTimerOnQueue() {
        keepaliveTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + .seconds(Self.keepaliveIntervalSeconds),
            repeating: .seconds(Self.keepaliveIntervalSeconds)
        )
        timer.setEventHandler { [weak self] in
            self?.sendKeepaliveOnQueue()
        }
        keepaliveTimer = timer
        timer.resume()
    }

    private func sendKeepaliveOnQueue() {
        guard !clients.isEmpty, let payload = ": keepalive\n\n".data(using: .utf8) else {
            return
        }
        for (clientId, client) in clients {
            client.connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.removeClientOnQueue(id: clientId)
                }
            })
        }
    }

    private func broadcastOnQueue(_ envelope: UltronEventEnvelope) {
        if let payload = envelope.toSSEFrame().data(using: .utf8), !clients.isEmpty {
            for (clientId, client) in clients where client.matches(envelope.kind) {
                client.connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                    if error != nil {
                        self?.removeClientOnQueue(id: clientId)
                    }
                })
            }
        }
        for subscriber in seatSubscribers.values where subscriber.matches(envelope.kind) {
            subscriber.handler(envelope)
        }
    }

    // MARK: - Connection & HTTP/1.1 Handling

    private func handleNewConnectionOnQueue(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequestHeadOnQueue(connection: connection, buffer: Data())
    }

    private func receiveRequestHeadOnQueue(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data, !data.isEmpty {
                accumulated.append(data)
            }

            if let separatorRange = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headData = accumulated.subdata(in: 0..<separatorRange.lowerBound)
                self.dispatchHTTPRequestOnQueue(headData: headData, connection: connection)
                return
            }

            if isComplete || accumulated.count >= Self.maxHeaderBytes {
                self.sendSimpleResponseOnQueue(
                    connection: connection,
                    statusLine: "400 Bad Request",
                    contentType: "application/json",
                    body: Data("{\"error\":\"bad_request\"}".utf8)
                )
                return
            }

            self.receiveRequestHeadOnQueue(connection: connection, buffer: accumulated)
        }
    }

    private func dispatchHTTPRequestOnQueue(headData: Data, connection: NWConnection) {
        guard let request = Self.parseHTTPRequestHead(headData) else {
            sendSimpleResponseOnQueue(
                connection: connection,
                statusLine: "400 Bad Request",
                contentType: "application/json",
                body: Data("{\"error\":\"malformed_request\"}".utf8)
            )
            return
        }

        if request.method == "OPTIONS" {
            let response = """
                HTTP/1.1 204 No Content\r
                Access-Control-Allow-Origin: *\r
                Access-Control-Allow-Methods: GET, OPTIONS\r
                Access-Control-Allow-Headers: Last-Event-ID, Content-Type\r
                Content-Length: 0\r
                Connection: close\r
                \r

                """
            sendAndCloseOnQueue(connection: connection, data: Data(response.utf8))
            return
        }

        guard request.method == "GET" else {
            sendSimpleResponseOnQueue(
                connection: connection,
                statusLine: "405 Method Not Allowed",
                contentType: "application/json",
                body: Data("{\"error\":\"method_not_allowed\"}".utf8)
            )
            return
        }

        let components = URLComponents(string: "http://127.0.0.1\(request.target)")
        let path = components?.path ?? request.target

        switch path {
        case "/health":
            handleHealthOnQueue(connection: connection)
        case "/events":
            let kindFilter = Self.parseKindFilter(components?.queryItems)
            let lastEventId = request.headers["last-event-id"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let seatId = components?.queryItems?
                .first(where: { $0.name == "seat_id" })?
                .value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveSeatId = (seatId?.isEmpty == true) ? nil : seatId
            handleEventsOnQueue(
                connection: connection,
                kindFilter: kindFilter,
                lastEventId: lastEventId?.isEmpty == true ? nil : lastEventId,
                seatId: effectiveSeatId
            )
        default:
            sendSimpleResponseOnQueue(
                connection: connection,
                statusLine: "404 Not Found",
                contentType: "application/json",
                body: Data("{\"error\":\"not_found\"}".utf8)
            )
        }
    }

    private func handleHealthOnQueue(connection: NWConnection) {
        let payload: [String: Any] = [
            "status": "ok",
            "clients": clients.count,
            "sseUrl": sseURLString ?? "",
            "queue": store.healthSnapshot(),
        ]
        let body = (try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )) ?? Data("{\"status\":\"ok\"}".utf8)

        sendSimpleResponseOnQueue(
            connection: connection,
            statusLine: "200 OK",
            contentType: "application/json",
            body: body
        )
    }

    private func handleEventsOnQueue(
        connection: NWConnection,
        kindFilter: Set<UltronEventKind>?,
        lastEventId: String?,
        seatId: String? = nil
    ) {
        var resolvedScope: SeatScope?
        if let seatId {
            if SeatScopeRegistry.shared.isReaped(seatId: seatId) {
                sendSimpleResponseOnQueue(
                    connection: connection,
                    statusLine: "410 Gone",
                    contentType: "application/json",
                    body: Data("{\"error\":\"seat_closed\"}".utf8)
                )
                return
            }
            if let existing = SeatScopeRegistry.shared.existingScope(forSeatId: seatId) {
                resolvedScope = existing
            } else if let liveSeat = store.listSeats(includeTerminal: false).first(where: {
                $0.surfaceId == seatId || $0.seatName == seatId
            }) {
                resolvedScope = SeatScopeRegistry.shared.openScope(
                    forSeatId: seatId,
                    panelId: UUID(uuidString: liveSeat.surfaceId),
                    workspaceId: liveSeat.workspaceId.flatMap(UUID.init)
                )
            } else {
                sendSimpleResponseOnQueue(
                    connection: connection,
                    statusLine: "404 Not Found",
                    contentType: "application/json",
                    body: Data("{\"error\":\"unknown_seat\"}".utf8)
                )
                return
            }
        }

        let clientId = UUID()
        let client = SSEClient(id: clientId, connection: connection, kindFilter: kindFilter, seatId: seatId)
        clients[clientId] = client
        updateClientCountLocked()

        if let resolvedScope {
            resolvedScope.registerSubscription(id: clientId.uuidString) { [weak self] in
                self?.runOnQueueSync {
                    self?.removeClientOnQueue(id: clientId)
                }
            }
        }

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.removeClientOnQueue(id: clientId)
            default:
                break
            }
        }

        var initialChunk = """
            HTTP/1.1 200 OK\r
            Content-Type: text/event-stream; charset=utf-8\r
            Cache-Control: no-cache\r
            Connection: keep-alive\r
            Access-Control-Allow-Origin: *\r
            X-Accel-Buffering: no\r
            \r

            """

        let missed = store.recentEnvelopes(afterId: lastEventId)
        for envelope in missed where client.matches(envelope.kind) {
            initialChunk.append(envelope.toSSEFrame())
        }

        let initialData = Data(initialChunk.utf8)
        connection.send(content: initialData, completion: .contentProcessed { [weak self] error in
            if error != nil {
                self?.removeClientOnQueue(id: clientId)
            }
        })

        monitorClientDisconnectOnQueue(clientId: clientId, connection: connection)
    }

    private func monitorClientDisconnectOnQueue(clientId: UUID, connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if isComplete || error != nil {
                self.removeClientOnQueue(id: clientId)
                return
            }
            if self.clients[clientId] != nil {
                self.monitorClientDisconnectOnQueue(clientId: clientId, connection: connection)
            }
        }
    }

    private func removeClientOnQueue(id: UUID) {
        guard let removed = clients.removeValue(forKey: id) else { return }
        updateClientCountLocked()
        if let seatId = removed.seatId,
           let scope = SeatScopeRegistry.shared.existingScope(forSeatId: seatId) {
            scope.unregister(id: id.uuidString, kind: .subscription)
        }
        removed.connection.stateUpdateHandler = nil
        removed.connection.cancel()
    }

    private func updateClientCountLocked() {
        let count = clients.count
        stateLock.lock()
        _clientCount = count
        stateLock.unlock()
    }

    private func sendSimpleResponseOnQueue(
        connection: NWConnection,
        statusLine: String,
        contentType: String,
        body: Data
    ) {
        let header = """
            HTTP/1.1 \(statusLine)\r
            Content-Type: \(contentType)\r
            Access-Control-Allow-Origin: *\r
            Cache-Control: no-cache\r
            Content-Length: \(body.count)\r
            Connection: close\r
            \r

            """
        var response = Data(header.utf8)
        response.append(body)
        sendAndCloseOnQueue(connection: connection, data: response)
    }

    private func sendAndCloseOnQueue(connection: NWConnection, data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Discovery File & Parsing Helpers

    private func writeDiscoveryFileOnQueue(port: UInt16, socketPath: String?) {
        do {
            try FileManager.default.createDirectory(at: discoveryDirectory, withIntermediateDirectories: true)
            let payload: [String: Any] = [
                "url": "http://127.0.0.1:\(port)/events",
                "healthUrl": "http://127.0.0.1:\(port)/health",
                "port": Int(port),
                "pid": Int(ProcessInfo.processInfo.processIdentifier),
                "socketPath": socketPath ?? "",
                "updatedAt": UltronEventEnvelope.isoTimestamp(),
            ]
            let data = try JSONSerialization.data(
                withJSONObject: payload,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            try data.write(to: discoveryFileURL, options: .atomic)
        } catch {
            // Non-fatal: server remains usable via in-process URL accessors.
        }
    }

    private static func resolveRequestedPort() -> NWEndpoint.Port {
        if let raw = ProcessInfo.processInfo.environment["PROGRAMA_SSE_PORT"],
           let parsed = UInt16(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed > 0,
           let port = NWEndpoint.Port(rawValue: parsed)
        {
            return port
        }
        return .any
    }

    private static func parseHTTPRequestHead(_ data: Data) -> HTTPRequestHead? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let name = line[..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                headers[name] = value
            }
        }

        return HTTPRequestHead(method: method, target: target, headers: headers)
    }

    private static func parseKindFilter(_ queryItems: [URLQueryItem]?) -> Set<UltronEventKind>? {
        guard let queryItems else { return nil }
        var kinds = Set<UltronEventKind>()
        var sawKindParam = false
        for item in queryItems where item.name == "kind" {
            guard let value = item.value, !value.isEmpty else { continue }
            sawKindParam = true
            for token in value.split(separator: ",") {
                let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
                if let kind = UltronEventKind(rawValue: trimmed) {
                    kinds.insert(kind)
                }
            }
        }
        guard sawKindParam else { return nil }
        return kinds
    }
}
