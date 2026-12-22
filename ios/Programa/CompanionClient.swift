import Foundation
import IrohLib
import OSLog
import Security

struct PairedMac: Codable, Sendable {
    let ticket: String
    let name: String
}

enum CompanionIssue: Error, Sendable {
    case malformedCode
    case pairingRefused
    case credential
    case unreachable
    case unexpectedReply
    case refused(MobileChatFailure)

    var label: String {
        switch self {
        case .malformedCode:
            String(localized: "error.pairCode", defaultValue: "Scan or paste the full pairing code from your Mac.")
        case .pairingRefused:
            String(localized: "error.pairExpired", defaultValue: "The Mac refused this pairing code. Generate a new code and try again.")
        case .credential:
            String(localized: "error.keychain", defaultValue: "Programa could not access its credentials. Unlock your iPhone and try again.")
        case .unreachable:
            String(localized: "error.unreachable", defaultValue: "Could not reach your Mac. Check that it is awake and Programa is running.")
        case .unexpectedReply:
            String(localized: "error.reply", defaultValue: "Programa received an unexpected reply. Check that both apps are up to date.")
        case .refused(.unauthorized):
            String(localized: "error.revoked", defaultValue: "This iPhone no longer has access. Pair it again on your Mac.")
        case .refused(.invalidRequest):
            String(localized: "error.request", defaultValue: "The Mac could not accept this request.")
        case .refused(.notFound):
            String(localized: "error.missing", defaultValue: "This job or repository is unavailable on your Mac.")
        case .refused(.busy):
            String(localized: "error.busy", defaultValue: "The Mac is busy. Try again in a moment.")
        case .refused(.unavailable):
            String(localized: "error.host", defaultValue: "Programa is unavailable on your Mac.")
        case .refused(.storage):
            String(localized: "error.storage", defaultValue: "The Mac could not read or save this job.")
        }
    }

    init(_ error: any Error) {
        self = (error as? Self) ?? .unreachable
    }
}

actor CompanionClient {
    private static let transportLog = Logger(subsystem: "com.darkroom.programa.iphone", category: "CompanionTransport")
    private var endpoint: (id: UUID, task: Task<Endpoint, Error>)?
    private var pooledRPC: (ticket: String, connection: Connection)?

    func savedMac() throws -> PairedMac? {
        guard let data = try CompanionKeychain.data(account: "paired-mac") else { return nil }
        do {
            return try JSONDecoder().decode(PairedMac.self, from: data)
        } catch {
            throw CompanionIssue.credential
        }
    }

    nonisolated static func normalizePairingCode(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "programa",
              components.host?.lowercased() == "pair" else {
            return trimmed
        }
        if let items = components.queryItems,
           items.count == 1,
           items[0].name == "code",
           let embedded = items[0].value?.trimmingCharacters(in: .whitespacesAndNewlines),
           !embedded.isEmpty {
            return embedded
        }
        components.scheme = "programa-pair"
        return components.string ?? trimmed
    }

    func pair(with text: String, deviceName: String) async throws -> PairedMac {
        let normalized = Self.normalizePairingCode(text)
        guard let code = MobileChatPairingCode.parse(normalized) else { throw CompanionIssue.malformedCode }
        let mac = PairedMac(ticket: code.ticket, name: code.macName)
        // The Mac ends a connection whose code it refused, so another code needs a new one.
        closePooledRPC()
        let response: MobileChatResponse
        do {
            response = try await exchangeWithRetry(.pair(code: code.token, deviceName: deviceName), with: mac)
        } catch CompanionIssue.refused(.unauthorized) {
            throw CompanionIssue.pairingRefused
        }
        guard case .paired = response else { throw CompanionIssue.pairingRefused }
        try CompanionKeychain.set(JSONEncoder().encode(mac), account: "paired-mac")
        return mac
    }

    func forget() async throws {
        try CompanionKeychain.remove(account: "paired-mac")
        try CompanionKeychain.remove(account: "iroh-identity")
        await disconnect()
    }

    func disconnect() async {
        closePooledRPC()
        let pending = endpoint?.task
        endpoint = nil
        pending?.cancel()
        if let bound = try? await pending?.value { try? await bound.close() }
    }

    private func closePooledRPC() {
        if let pooled = pooledRPC {
            pooledRPC = nil
            try? pooled.connection.close(errorCode: 0, reason: Data())
        }
    }

    private func rpcConnection(for mac: PairedMac) async throws -> (connection: Connection, reused: Bool) {
        if let pooled = pooledRPC, pooled.ticket == mac.ticket {
            return (pooled.connection, true)
        }
        closePooledRPC()
        let connection = try await connect(to: mac)
        pooledRPC = (mac.ticket, connection)
        return (connection, false)
    }

    func request(_ request: MobileChatRequest, on mac: PairedMac) async throws -> MobileChatResponse {
        let response = try await exchangeWithRetry(request, with: mac)
        if case let .failure(reason) = response { throw CompanionIssue.refused(reason) }
        return response
    }

    private func exchangeWithRetry(_ request: MobileChatRequest, with mac: PairedMac) async throws -> MobileChatResponse {
        do {
            return try await exchange(request, with: mac)
        } catch CompanionIssue.unreachable {
            try await Task.sleep(for: .milliseconds(400))
            return try await exchange(request, with: mac)
        }
    }

    private func boundEndpoint() async throws -> Endpoint {
        if let endpoint { return try await endpoint.task.value }
        let id = UUID()
        let task = Task<Endpoint, Error> {
            let secret = try CompanionKeychain.identity()
            let options = EndpointOptions(
                preset: presetN0(),
                secretKey: secret,
                alpns: [MobileChatWire.alpn],
                relayMode: RelayMode.defaultMode(),
                portMappingEnabled: false,
                deferNatTraversalUntilAuthorized: true,
                initialMaxConcurrentBiStreams: 0,
                initialMaxConcurrentUniStreams: 0
            )
            return try await Endpoint.bind(options: options)
        }
        endpoint = (id, task)
        do {
            return try await task.value
        } catch {
            if endpoint?.id == id { endpoint = nil }
            throw error
        }
    }

    private func exchange(_ request: MobileChatRequest, with mac: PairedMac) async throws -> MobileChatResponse {
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(request)
        guard data.count <= MobileChatWire.maximumRequestBytes else { throw CompanionIssue.refused(.invalidRequest) }

        for attempt in 0..<2 {
            let (connection, reused) = try await rpcConnection(for: mac)
            let abort: @Sendable () -> Void = { try? connection.close(errorCode: 0, reason: Data()) }
            do {
                let response = try await transport("stream") {
                    try await withTaskCancellationHandler {
                        try await Self.withDeadline(.seconds(15), abort: abort) {
                            let stream = try await connection.openBi()
                            let send = stream.send()
                            try await send.writeAll(buf: data)
                            try await send.finish()
                            return try await stream.recv().readToEnd(sizeLimit: UInt32(MobileChatWire.maximumResponseBytes))
                        }
                    } onCancel: {
                        abort()
                    }
                }
                do {
                    return try JSONDecoder().decode(MobileChatResponse.self, from: response)
                } catch {
                    throw CompanionIssue.unexpectedReply
                }
            } catch {
                let error = Self.refusal(error, on: connection)
                closePooledRPC()
                if case CompanionIssue.refused(.unauthorized) = error { throw error }
                if reused && attempt == 0 && !(error is CancellationError) {
                    continue
                }
                throw error
            }
        }
        throw CompanionIssue.unreachable
    }

    func connect(to mac: PairedMac) async throws -> Connection {
        let ticket: EndpointTicket
        do {
            ticket = try EndpointTicket.fromString(str: mac.ticket)
        } catch {
            throw CompanionIssue.malformedCode
        }
        let address = ticket.endpointAddr()
        let bound = try await transport("bind") { try await boundEndpoint() }
        return try await transport("connect") {
            try await Self.withDeadline(.seconds(20)) {
                try await bound.connect(addr: address, alpn: MobileChatWire.alpn)
            }
        }
    }

    /// `error`, or the Mac's refusal when that is why it closed `connection`.
    nonisolated static func refusal(_ error: any Error, on connection: Connection) -> any Error {
        guard let reason = connection.closeReason(), MobileChatWire.saysAccessRemoved(reason) else { return error }
        return CompanionIssue.refused(.unauthorized)
    }

    private func transport<Value>(_ phase: String, operation: () async throws -> Value) async throws -> Value {
        do {
            return try await operation()
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            if let issue = error as? CompanionIssue, case .credential = issue { throw issue }
            if MobileChatWire.saysAccessRemoved(String(reflecting: error)) { throw CompanionIssue.refused(.unauthorized) }
            let kind = String(reflecting: type(of: error))
            Self.transportLog.error("Companion transport failed during \(phase, privacy: .public) (\(kind, privacy: .public))")
            throw CompanionIssue.unreachable
        }
    }

    static func withDeadline<Value: Sendable>(
        _ duration: Duration,
        abort: @escaping @Sendable () -> Void = {},
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            defer { group.cancelAll() }
            group.addTask(operation: operation)
            group.addTask {
                try await Task.sleep(for: duration)
                abort()
                throw CompanionIssue.unreachable
            }
            guard let result = try await group.next() else { throw CompanionIssue.unreachable }
            return result
        }
    }
}

private enum CompanionKeychain {
    private static let service = "com.darkroom.programa.iphone.companion"

    static func data(account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &item) {
        case errSecSuccess:
            guard let data = item as? Data else { throw CompanionIssue.credential }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw CompanionIssue.credential
        }
    }

    static func set(_ data: Data, account: String) throws {
        let query = query(account)
        let content = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, content as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw CompanionIssue.credential }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw CompanionIssue.credential }
    }

    static func remove(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CompanionIssue.credential }
    }

    static func identity() throws -> Data {
        if let saved = try data(account: "iroh-identity") {
            guard saved.count == 32 else { throw CompanionIssue.credential }
            return saved
        }
        var secret = Data(count: 32)
        let status = secret.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, bytes.count, address)
        }
        guard status == errSecSuccess else { throw CompanionIssue.credential }
        try set(secret, account: "iroh-identity")
        return secret
    }

    private static func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
