import Foundation
import IrohLib
import Security

/// A new pairing gets a fresh ID even if the phone uses the same Iroh key and display name.
nonisolated struct MobileChatPairing: Sendable, Equatable {
    let peerID: String
    let name: String
    let enrollmentID: UUID?

    // Existing jobs are owned by the original peer key.
    var id: String { enrollmentID?.uuidString ?? peerID }
}

private extension GlobalChatResolvedDecision {
    /// `desktop` reads as `terminal`, the closest resolver every phone app knows: a person at this Mac.
    nonisolated var namingKnownResolver: GlobalChatResolvedDecision {
        guard resolvedBy == .desktop else { return self }
        return GlobalChatResolvedDecision(
            id: id, kind: kind, workspaceID: workspaceID, surfaceID: surfaceID,
            workspaceTitle: workspaceTitle, surfaceTitle: surfaceTitle,
            summary: summary, outcome: outcome, resolvedBy: .terminal, resolvedAt: resolvedAt
        )
    }
}

extension GlobalChatResponse {
    nonisolated func forPhone(sharingTasks: Bool) -> GlobalChatResponse {
        guard case .snapshot(var value) = self else { return self }
        // A phone app that predates `desktop` cannot decode the whole snapshot when it meets it.
        value.resolvedDecisions = value.resolvedDecisions?.map(\.namingKnownResolver)
        guard !sharingTasks else { return .snapshot(value) }
        value.pendingTask = nil
        value.cards?.removeAll { card in
            if case .task = card.content { return true }
            return false
        }
        value.resolvedDecisions?.removeAll { $0.kind == .task }
        value.supportsDirectTaskLaunch = false
        return .snapshot(value)
    }
}

protocol MobileChatHosting: Sendable {
    func pairedDevice() async -> MobileChatPairing?
    func newInvitation(macName: String) async throws -> MobileChatPairingCode
    func cancelInvitation() async
    func revoke() async throws
    /// Cuts off a running raw terminal stream. The phone stays paired.
    func endTerminalStream() async
    func close() async
}

actor MobileChatHost: MobileChatHosting {
    private struct Invitation {
        let token: String
        let expires: ContinuousClock.Instant
    }

    private let endpoint: Endpoint
    private let storage: any MobileChatIdentityStoring
    private let onDeviceChange: @MainActor @Sendable (MobileChatPairing) -> Void
    private let openWorkspaces: @MainActor @Sendable (String) -> MobileChatOpenWorkspaces?
    private let workspaceRequest: @MainActor @Sendable (String, WorkspaceRequest, @escaping GlobalChatAuthorization) async -> WorkspaceResponse
    private let liveScreen: @MainActor @Sendable (String, UUID, UUID?) -> LiveTerminalFrame
    private let globalRequest: @MainActor @Sendable (String, GlobalChatRequest, @escaping GlobalChatAuthorization) async -> GlobalChatResponse
    private let offersTerminalStream: @MainActor @Sendable (String) -> Bool
    /// Nil when the phone may not see raw terminal output.
    let terminalSource: @MainActor @Sendable (String, UUID, UUID) -> (any TerminalStreamSource)?
    private var identity: MobileChatIdentity
    private var invitation: Invitation?
    private var accepts: Task<Void, Never>?
    private var accepting = true
    var admissions = Set<UUID>()
    private var attempts = 0
    var connections: [UUID: Connection] = [:]
    var subscriber: UUID?
    var liveTerminal: UUID?
    var terminalStream: UUID?

    static func start(
        openWorkspaces: @escaping @MainActor @Sendable (String) -> MobileChatOpenWorkspaces?,
        workspaceRequest: @escaping @MainActor @Sendable (String, WorkspaceRequest, @escaping GlobalChatAuthorization) async -> WorkspaceResponse,
        liveScreen: @escaping @MainActor @Sendable (String, UUID, UUID?) -> LiveTerminalFrame,
        globalRequest: @escaping @MainActor @Sendable (String, GlobalChatRequest, @escaping GlobalChatAuthorization) async -> GlobalChatResponse,
        offersTerminalStream: @escaping @MainActor @Sendable (String) -> Bool,
        terminalSource: @escaping @MainActor @Sendable (String, UUID, UUID) -> (any TerminalStreamSource)?,
        onDeviceChange: @escaping @MainActor @Sendable (MobileChatPairing) -> Void
    ) async throws -> MobileChatHost {
        let storage = MobileChatIdentityStore()
        let identity = try storage.loadOrCreate()
        let endpoint = try await Endpoint.bind(options: EndpointOptions(
            preset: presetN0(),
            bindAddr: "0.0.0.0:0",
            secretKey: identity.secret,
            alpns: [MobileChatWire.alpn],
            relayMode: RelayMode.defaultMode(),
            portMappingEnabled: false,
            deferNatTraversalUntilAuthorized: true,
            initialMaxConcurrentBiStreams: 0,
            initialMaxConcurrentUniStreams: 0
        ))
        let host = MobileChatHost(
            endpoint: endpoint, storage: storage,
            identity: identity, openWorkspaces: openWorkspaces, workspaceRequest: workspaceRequest,
            liveScreen: liveScreen, globalRequest: globalRequest, offersTerminalStream: offersTerminalStream,
            terminalSource: terminalSource, onDeviceChange: onDeviceChange
        )
        await host.startAccepting()
        await PhonePushNotifier.shared.attach(host)
        return host
    }

    init(
        endpoint: Endpoint,
        storage: any MobileChatIdentityStoring,
        identity: MobileChatIdentity,
        openWorkspaces: @escaping @MainActor @Sendable (String) -> MobileChatOpenWorkspaces?,
        workspaceRequest: @escaping @MainActor @Sendable (String, WorkspaceRequest, @escaping GlobalChatAuthorization) async -> WorkspaceResponse,
        liveScreen: @escaping @MainActor @Sendable (String, UUID, UUID?) -> LiveTerminalFrame,
        globalRequest: @escaping @MainActor @Sendable (String, GlobalChatRequest, @escaping GlobalChatAuthorization) async -> GlobalChatResponse,
        offersTerminalStream: @escaping @MainActor @Sendable (String) -> Bool = { _ in false },
        terminalSource: @escaping @MainActor @Sendable (String, UUID, UUID) -> (any TerminalStreamSource)? = { _, _, _ in nil },
        onDeviceChange: @escaping @MainActor @Sendable (MobileChatPairing) -> Void
    ) {
        self.endpoint = endpoint
        self.storage = storage
        self.identity = identity
        self.openWorkspaces = openWorkspaces
        self.workspaceRequest = workspaceRequest
        self.liveScreen = liveScreen
        self.globalRequest = globalRequest
        self.offersTerminalStream = offersTerminalStream
        self.terminalSource = terminalSource
        self.onDeviceChange = onDeviceChange
    }

    /// Whether `peerID` is still the paired phone and the host still accepts requests.
    func isAuthorized(_ peerID: String) -> Bool {
        accepting && identity.peer?.id == peerID
    }

    func pairedDevice() -> MobileChatPairing? {
        identity.peer?.pairing
    }

    private func isCurrent(_ pairing: MobileChatPairing) -> Bool {
        accepting && pairedDevice() == pairing
    }

    /// The paired phone's APNs token, when it has registered one.
    func pushTarget(for pairingID: String) -> (token: String, sandbox: Bool)? {
        guard accepting, pairedDevice()?.id == pairingID, let push = identity.peer?.push else { return nil }
        return (push.token, push.sandbox)
    }

    /// Whether the phone holds a live push stream, which it opens only while the app is in the foreground.
    var phoneIsForeground: Bool { subscriber != nil }

    func dropPushToken(_ token: String, for pairingID: String) {
        guard let peer = identity.peer, peer.pairing.id == pairingID, peer.push?.token == token else { return }
        savePush(nil, for: peer)
    }

    private func registerPush(token: String, sandbox: Bool) -> MobileChatResponse {
        let token = token.lowercased()
        if token.isEmpty, let peer = identity.peer {
            return peer.push == nil || savePush(nil, for: peer) ? .pushRegistered : .failure(.storage)
        }
        guard let peer = identity.peer, (32...200).contains(token.utf8.count),
              token.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else {
            return .failure(.invalidRequest)
        }
        if peer.push?.token == token, peer.push?.sandbox == sandbox { return .pushRegistered }
        return savePush(.init(token: token, sandbox: sandbox), for: peer) ? .pushRegistered : .failure(.storage)
    }

    @discardableResult
    private func savePush(_ push: MobileChatIdentity.Peer.Push?, for peer: MobileChatIdentity.Peer) -> Bool {
        let replacement = MobileChatIdentity(
            secret: identity.secret, peer: .init(id: peer.id, name: peer.name, enrollmentID: peer.enrollmentID, push: push)
        )
        do { try storage.save(replacement) } catch { return false }
        identity = replacement
        return true
    }

    func newInvitation(macName: String) async throws -> MobileChatPairingCode {
        guard accepting, identity.peer == nil else { throw MobileChatHostError.unavailable }
        let deadline = ContinuousClock.now + .seconds(12)
        while endpoint.addr().relayUrl() == nil {
            guard accepting, ContinuousClock.now < deadline else { throw MobileChatHostError.unavailable }
            try await Task.sleep(for: .milliseconds(150))
        }
        guard accepting, identity.peer == nil else { throw MobileChatHostError.unavailable }
        let address = endpoint.addr()
        guard let relay = address.relayUrl() else { throw MobileChatHostError.unavailable }
        // The QR stays usable across networks and carries no LAN addresses.
        let relayAddress = EndpointAddr(id: address.id(), relayUrl: relay, addresses: [])
        let ticket = try EndpointTicket.fromAddr(addr: relayAddress).description
        return MobileChatPairingCode(ticket: ticket, token: try openInvitation(), macName: macName)
    }

    /// Lets one phone pair with the returned token during the next five minutes.
    func openInvitation() throws -> String {
        let token = try MobileChatIdentityStore.randomSecret().map { String(format: "%02x", $0) }.joined()
        invitation = Invitation(token: token, expires: ContinuousClock.now + .seconds(300))
        return token
    }

    func cancelInvitation() {
        invitation = nil
    }

    func revoke() throws {
        let replacement = MobileChatIdentity(secret: identity.secret, peer: nil)
        try storage.save(replacement)
        identity = replacement
        invitation = nil
        admissions.removeAll()
        subscriber = nil
        liveTerminal = nil
        terminalStream = nil
        connections.values.forEach(end)
    }

    /// Closes a connection. A phone that isn't the paired one hears that it has no access; for the paired phone, and
    /// for every phone when the host stops, this is an ordinary lost connection.
    private func end(_ connection: Connection) {
        let isRemoved = accepting && !isAuthorized(connection.remoteId().description)
        try? connection.close(
            errorCode: isRemoved ? MobileChatWire.accessRemovedCode : 0,
            reason: isRemoved ? Data(MobileChatWire.accessRemovedReason.utf8) : Data()
        )
    }

    static func revokePersistedDevice() throws {
        let storage = MobileChatIdentityStore()
        let identity = try storage.loadOrCreate()
        try storage.save(MobileChatIdentity(secret: identity.secret, peer: nil))
    }

    func close() async {
        await PhonePushNotifier.shared.detach(self)
        accepting = false
        invitation = nil
        accepts?.cancel()
        accepts = nil
        for connection in connections.values {
            try? connection.close(errorCode: 0, reason: Data())
        }
        try? await endpoint.close()
    }

    func startAccepting() {
        accepts = Task {
            while !Task.isCancelled, let incoming = await endpoint.acceptNext() {
                // Which phone is calling is known only after the handshake, and one that was removed must hear so.
                guard accepting, admissions.count < 10, attempts < 16 else {
                    try? await incoming.refuse()
                    continue
                }
                let id = UUID()
                admissions.insert(id)
                attempts += 1
                Task { await self.receive(incoming, id: id) }
            }
        }
    }

    private func receive(_ incoming: Incoming, id: UUID) async {
        defer {
            admissions.remove(id)
            attempts -= 1
            if let connection = connections.removeValue(forKey: id) { end(connection) }
        }
        // An unpaired phone gets this long in all, however many requests it sends.
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            admissions.remove(id)
            if let connection = connections[id] {
                end(connection)
            } else {
                try? await incoming.refuse()
            }
        }
        defer { deadline.cancel() }
        do {
            let handshake = try await incoming.accept()
            guard try await handshake.alpn() == MobileChatWire.alpn else { return }
            let connection = try await handshake.connect()
            guard accepting, admissions.contains(id) else {
                end(connection)
                return
            }
            let peerID = connection.remoteId().description
            let mayPair = identity.peer == nil && (invitation?.expires ?? .now) > .now
            // A pairing retry replaces this phone's stalled attempt without reporting a revocation.
            if mayPair, let (previousID, previous) = connections.first(where: {
                admissions.contains($0.key) && $0.value.remoteId().description == peerID
            }) {
                admissions.remove(previousID)
                connections.removeValue(forKey: previousID)
                try? previous.close(errorCode: 0, reason: Data())
            }
            connections[id] = connection
            guard isAuthorized(peerID) || mayPair else { return }
            try connection.setMaxConcurrentBiStreams(count: 8)
            var isFirstStream = true
            while accepting, admissions.contains(id) {
                let idleTask: Task<Void, Never>? = isFirstStream ? nil : Task {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    try? connection.close(errorCode: 0, reason: Data())
                }
                let stream: BiStream
                do {
                    stream = try await connection.acceptBi()
                    idleTask?.cancel()
                } catch {
                    idleTask?.cancel()
                    return
                }
                isFirstStream = false
                if isAuthorized(peerID) { deadline.cancel() }
                let payload = try await stream.recv().readToEnd(sizeLimit: UInt32(MobileChatWire.maximumRequestBytes))
                guard accepting, admissions.contains(id) else { return }
                let request = try JSONDecoder().decode(MobileChatRequest.self, from: payload)
                if case let .subscribe(epoch, after) = request {
                    await serveSubscription(
                        stream: stream, connection: connection, id: id, peerID: peerID, epoch: epoch, after: after
                    )
                    return
                }
                if case let .liveTerminal(workspaceID, surfaceID) = request {
                    await serveLiveTerminal(
                        stream: stream, connection: connection, id: id, peerID: peerID, workspaceID: workspaceID, surfaceID: surfaceID
                    )
                    return
                }
                if case let .terminalStream(workspaceID, surfaceID, resume) = request {
                    await serveTerminalStream(
                        stream: stream, connection: connection, id: id, peerID: peerID,
                        workspaceID: workspaceID, surfaceID: surfaceID, resume: resume
                    )
                    return
                }
                let response = await response(for: request, peerID: peerID)
                guard accepting, admissions.contains(id) else { return }
                if isAuthorized(peerID) { deadline.cancel() }
                let encoded = try JSONEncoder().encode(response)
                let output = encoded.count <= MobileChatWire.maximumResponseBytes
                    ? encoded : try JSONEncoder().encode(MobileChatResponse.failure(.unavailable))
                let writer = stream.send()
                try await writer.writeAll(buf: output)
                try await writer.finish()
                _ = try? await writer.stopped()
                if case .failure(.unauthorized) = response { return }
            }
        } catch {
            // Connection failures can contain dial strings and peer identifiers.
        }
    }

    func response(for request: MobileChatRequest, peerID: String) async -> MobileChatResponse {
        guard accepting else { return .failure(.unavailable) }
        if case let .pair(code, deviceName) = request {
            guard let name = validName(deviceName) else { return .failure(.invalidRequest) }
            if identity.peer?.id == peerID { return .paired }
            guard identity.peer == nil, let invitation,
                  invitation.expires > .now,
                  Self.equal(invitation.token, code) else { return .failure(.unauthorized) }
            let peer = MobileChatIdentity.Peer(id: peerID, name: name, enrollmentID: UUID())
            let replacement = MobileChatIdentity(secret: identity.secret, peer: peer)
            do {
                try storage.save(replacement)
            } catch {
                return .failure(.storage)
            }
            identity = replacement
            self.invitation = nil
            await onDeviceChange(peer.pairing)
            guard isCurrent(peer.pairing) else { return .failure(.unauthorized) }
            return .paired
        }
        guard let pairing = pairedDevice(), pairing.peerID == peerID else { return .failure(.unauthorized) }
        if case let .registerPush(token, sandbox) = request { return registerPush(token: token, sandbox: sandbox) }
        if case let .workspace(req) = request {
            let result = await workspaceRequest(pairing.id, req) { [weak self] in
                await self?.isCurrent(pairing) ?? false
            }
            guard isCurrent(pairing) else { return .failure(.unauthorized) }
            return .workspace(result)
        }
        if case let .global(request) = request {
            let result = await globalRequest(pairing.id, request) { [weak self] in
                await self?.isCurrent(pairing) ?? false
            }
            guard isCurrent(pairing) else { return .failure(.unauthorized) }
            return .global(result)
        }
        if case .list = request {
            let (workspaces, awakeStatus, streams) = await MainActor.run { [openWorkspaces, offersTerminalStream] in
                (openWorkspaces(pairing.id), MacAwakeKeeper.shared.status, offersTerminalStream(pairing.id))
            }
            guard isCurrent(pairing) else { return .failure(.unauthorized) }
            return .snapshot(MobileChatSnapshot(
                repositories: [],
                jobs: [],
                openWorkspaces: workspaces,
                supportsGlobalChat: true,
                supportsPush: true,
                supportsLiveTerminal: true,
                supportsTerminalStream: streams ? true : nil,
                supportsWorkspaces: true,
                macAwakeStatus: awakeStatus
            ))
        }
        return .failure(.unavailable)
    }

    func liveTerminalFrame(workspaceID: UUID, surfaceID: UUID?, peerID: String) async -> LiveTerminalFrame {
        guard accepting, let pairing = pairedDevice(), pairing.peerID == peerID else { return .end(.unavailable) }
        let frame = await liveScreen(pairing.id, workspaceID, surfaceID)
        guard isCurrent(pairing) else { return .end(.unavailable) }
        return frame
    }

    private func validName(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 256,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return name
    }

    private static func equal(_ lhs: String, _ rhs: String) -> Bool {
        guard lhs.utf8.count == rhs.utf8.count else { return false }
        return zip(lhs.utf8, rhs.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

private enum MobileChatHostError: Error {
    case unavailable, identity
}

struct MobileChatIdentity: Codable, Sendable {
    struct Peer: Codable, Sendable {
        struct Push: Codable, Sendable {
            let token: String
            let sandbox: Bool
        }

        let id: String
        let name: String
        let enrollmentID: UUID?
        var push: Push? = nil

        var pairing: MobileChatPairing { MobileChatPairing(peerID: id, name: name, enrollmentID: enrollmentID) }
    }

    let secret: Data
    let peer: Peer?
}

/// Where the Mac keeps its own key and the one paired phone.
protocol MobileChatIdentityStoring: Sendable {
    func loadOrCreate() throws -> MobileChatIdentity
    func save(_ identity: MobileChatIdentity) throws
}

private struct MobileChatIdentityStore: MobileChatIdentityStoring {
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "com.darkroom.programa") + ".iphone",
            kSecAttrAccount as String: "endpoint-v1",
        ]
    }

    static func randomSecret() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw MobileChatHostError.identity
        }
        return Data(bytes)
    }

    func loadOrCreate() throws -> MobileChatIdentity {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            let identity = try JSONDecoder().decode(MobileChatIdentity.self, from: data)
            guard identity.secret.count == 32 else { throw MobileChatHostError.identity }
            return identity
        }
        guard status == errSecItemNotFound else { throw MobileChatHostError.identity }
        let identity = MobileChatIdentity(secret: try Self.randomSecret(), peer: nil)
        try save(identity)
        return identity
    }

    func save(_ identity: MobileChatIdentity) throws {
        let data = try JSONEncoder().encode(identity)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var creation = query
            creation[kSecValueData as String] = data
            guard SecItemAdd(creation as CFDictionary, nil) == errSecSuccess else {
                throw MobileChatHostError.identity
            }
        } else if status != errSecSuccess {
            throw MobileChatHostError.identity
        }
    }
}
