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
    private let stateLock = NSLock()

    private var listener: NWListener?
    private var keepaliveTimer: DispatchSourceTimer?
    private var clients: [UUID: SSEClient] = [:]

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
    }

    public func start(socketPath: String? = nil) {
        queue.async { [weak self] in
            self?.startOnQueue(socketPath: socketPath)
        }
    }

    public func stop() {
        queue.sync {
            self.stopOnQueue()
        }
    }

    public func broadcast(_ envelope: UltronEventEnvelope) {
        queue.async { [weak self] in
            self?.broadcastOnQueue(envelope)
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
            client.connection.stateUpdateHandler = nil
            client.connection.cancel()
        }
        clients.removeAll()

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
        guard !clients.isEmpty,
              let payload = envelope.toSSEFrame().data(using: .utf8)
        else {
            return
        }
        for (clientId, client) in clients where client.matches(envelope.kind) {
            client.connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.removeClientOnQueue(id: clientId)
                }
            })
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
            handleEventsOnQueue(
                connection: connection,
                kindFilter: kindFilter,
                lastEventId: lastEventId?.isEmpty == true ? nil : lastEventId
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
        lastEventId: String?
    ) {
        let clientId = UUID()
        let client = SSEClient(id: clientId, connection: connection, kindFilter: kindFilter)
        clients[clientId] = client
        updateClientCountLocked()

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
