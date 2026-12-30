import IrohLib
import XCTest
import os

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// A phone the Mac removed hears so, on the connections it holds and on the ones it opens later, and gets nothing
/// else. An ordinary lost connection doesn't read as a removal. The Mac and the phone are two endpoints on loopback.
final class PhoneRemovalTests: XCTestCase {
    private final class Identity: MobileChatIdentityStoring {
        private let saved: OSAllocatedUnfairLock<MobileChatIdentity>
        init(_ identity: MobileChatIdentity) { saved = OSAllocatedUnfairLock(initialState: identity) }
        func loadOrCreate() -> MobileChatIdentity { saved.withLock { $0 } }
        func save(_ identity: MobileChatIdentity) { saved.withLock { $0 = identity } }
    }

    private struct Mac {
        let host: MobileChatHost
        let address: EndpointAddr
        /// How many times the Mac was asked for anything a paired phone may see or do.
        let work: OSAllocatedUnfairLock<Int>
    }

    private func endpoint() async throws -> Endpoint {
        try await Endpoint.bind(options: EndpointOptions(
            preset: presetMinimal(),
            bindAddr: "127.0.0.1:0",
            alpns: [MobileChatWire.alpn],
            relayMode: RelayMode.disabled(),
            portMappingEnabled: false,
            initialMaxConcurrentBiStreams: 0,
            initialMaxConcurrentUniStreams: 0
        ))
    }

    private func phone() async throws -> Endpoint {
        let phone = try await endpoint()
        addTeardownBlock { try? await phone.close() }
        return phone
    }

    private func mac(pairedWith peerID: String?) async throws -> Mac {
        let endpoint = try await endpoint()
        let work = OSAllocatedUnfairLock(initialState: 0)
        let peer = peerID.map { MobileChatIdentity.Peer(id: $0, name: "Phone", enrollmentID: UUID()) }
        let identity = MobileChatIdentity(secret: Data(count: 32), peer: peer)
        let host = MobileChatHost(
            endpoint: endpoint, storage: Identity(identity), identity: identity,
            openWorkspaces: { _ in work.withLock { $0 += 1 }; return nil },
            workspaceRequest: { _, _, _ in work.withLock { $0 += 1 }; return .failure(.unavailable) },
            liveScreen: { _, _, _ in work.withLock { $0 += 1 }; return .heartbeat },
            globalRequest: { _, _, _ in work.withLock { $0 += 1 }; return .failure(.unavailable) },
            onDeviceChange: { _ in }
        )
        await host.startAccepting()
        addTeardownBlock { await host.close() }
        let sockets = endpoint.boundSockets().filter { $0.hasPrefix("127.0.0.1:") }
        XCTAssertFalse(sockets.isEmpty)
        return Mac(host: host, address: EndpointAddr(id: endpoint.id(), relayUrl: nil, addresses: sockets), work: work)
    }

    private func open(_ request: MobileChatRequest, on connection: Connection) async throws -> BiStream {
        let stream = try await connection.openBi()
        try await write(request, to: stream)
        return stream
    }

    private func write(_ request: MobileChatRequest, to stream: BiStream) async throws {
        let writer = stream.send()
        try await writer.writeAll(buf: JSONEncoder().encode(request))
        try await writer.finish()
    }

    private func answer(to request: MobileChatRequest, on connection: Connection) async throws -> MobileChatResponse {
        try await answer(to: request, on: connection.openBi())
    }

    private func answer(to request: MobileChatRequest, on stream: BiStream) async throws -> MobileChatResponse {
        try await write(request, to: stream)
        let body = try await stream.recv().readToEnd(sizeLimit: UInt32(MobileChatWire.maximumResponseBytes))
        return try JSONDecoder().decode(MobileChatResponse.self, from: body)
    }

    /// How the phone's transport describes the end of a new connection to `mac`.
    private func farewell(from mac: Mac, to phone: Endpoint) async -> String {
        do {
            let connection = try await phone.connect(addr: mac.address, alpn: MobileChatWire.alpn)
            return await connection.closed()
        } catch {
            return String(reflecting: error)
        }
    }

    func testRemovalReachesEveryOpenConnectionAndEndsAlerts() async throws {
        let phone = try await phone()
        let mac = try await mac(pairedWith: phone.id().description)
        let requests = try await phone.connect(addr: mac.address, alpn: MobileChatWire.alpn)
        let token = String(repeating: "ab", count: 32)
        guard case .pushRegistered = try await answer(to: .registerPush(token: token, sandbox: false), on: requests) else {
            return XCTFail("the Mac refused the push token")
        }
        let device = await mac.host.pairedDevice()
        let pairingID = try XCTUnwrap(device).id
        let alertsBefore = await mac.host.pushTarget(for: pairingID)
        XCTAssertEqual(alertsBefore?.token, token)
        let pushes = try await phone.connect(addr: mac.address, alpn: MobileChatWire.alpn)
        let pushStream = try await open(.subscribe(epoch: nil, after: nil), on: pushes)
        _ = try await pushStream.recv().readExact(size: 4)
        let terminal = try await phone.connect(addr: mac.address, alpn: MobileChatWire.alpn)
        _ = try await open(.liveTerminal(workspaceID: UUID(), surfaceID: nil), on: terminal)

        try await mac.host.revoke()

        for connection in [requests, pushes, terminal] {
            let farewell = await connection.closed()
            XCTAssertTrue(MobileChatWire.saysAccessRemoved(farewell), farewell)
        }
        let alertsAfter = await mac.host.pushTarget(for: pairingID)
        XCTAssertNil(alertsAfter)
    }

    func testAPhoneRemovedWhileAwayHearsItOnReturnAndGetsNothingElse() async throws {
        let phone = try await phone()
        let mac = try await mac(pairedWith: nil)
        for _ in 0..<2 {
            let farewell = await farewell(from: mac, to: phone)
            XCTAssertTrue(MobileChatWire.saysAccessRemoved(farewell), farewell)
        }
        XCTAssertEqual(mac.work.withLock { $0 }, 0)
    }

    func testAPhoneTheMacReplacedHearsItToo() async throws {
        let phone = try await phone()
        let other = try await self.phone()
        let mac = try await mac(pairedWith: other.id().description)
        let farewell = await farewell(from: mac, to: phone)
        XCTAssertTrue(MobileChatWire.saysAccessRemoved(farewell), farewell)
        XCTAssertEqual(mac.work.withLock { $0 }, 0)
    }

    func testPairingRetryReplacesThePendingConnectionWithoutReportingRemoval() async throws {
        let phone = try await phone()
        let mac = try await mac(pairedWith: nil)
        let token = try await mac.host.openInvitation()
        let first = try await phone.connect(addr: mac.address, alpn: MobileChatWire.alpn)
        // The host grants stream credit only after admitting the connection.
        let pending = try await first.openBi()
        defer { withExtendedLifetime(pending) {} }

        let retry = try await phone.connect(addr: mac.address, alpn: MobileChatWire.alpn)
        let farewell = await first.closed()
        XCTAssertFalse(MobileChatWire.saysAccessRemoved(farewell), farewell)
        guard case .paired = try await answer(to: .pair(code: token, deviceName: "Phone"), on: retry) else {
            return XCTFail("the retry could not use the invitation")
        }
        guard case .snapshot = try await answer(to: .list, on: retry) else {
            return XCTFail("the retry did not keep access")
        }
    }

    func testAnUnpairedPhoneGetsOneRefusalWhileAnotherMayPair() async throws {
        let stranger = try await phone()
        let invited = try await phone()
        let mac = try await mac(pairedWith: nil)
        let token = try await mac.host.openInvitation()
        let pairing = try await invited.connect(addr: mac.address, alpn: MobileChatWire.alpn)
        let pending = try await pairing.openBi()

        let refused = try await stranger.connect(addr: mac.address, alpn: MobileChatWire.alpn)
        guard case .failure(.unauthorized) = try await answer(to: .list, on: refused) else {
            return XCTFail("the Mac answered a phone it doesn't know")
        }
        let farewell = await refused.closed()
        XCTAssertTrue(MobileChatWire.saysAccessRemoved(farewell), farewell)
        XCTAssertEqual(mac.work.withLock { $0 }, 0)

        guard case .paired = try await answer(to: .pair(code: token, deviceName: "Phone"), on: pending) else {
            return XCTFail("the invited phone could not pair")
        }
        guard case .snapshot = try await answer(to: .list, on: pairing) else {
            return XCTFail("the paired phone got no answer")
        }
    }

    func testAnOrdinaryLostConnectionIsNotARemoval() async throws {
        let phone = try await phone()
        let mac = try await mac(pairedWith: phone.id().description)
        let first = try await phone.connect(addr: mac.address, alpn: MobileChatWire.alpn)
        _ = try await (try await open(.subscribe(epoch: nil, after: nil), on: first)).recv().readExact(size: 4)
        let second = try await phone.connect(addr: mac.address, alpn: MobileChatWire.alpn)
        _ = try await (try await open(.subscribe(epoch: nil, after: nil), on: second)).recv().readExact(size: 4)
        let replaced = await first.closed()
        XCTAssertFalse(MobileChatWire.saysAccessRemoved(replaced), replaced)

        await mac.host.close()

        let closed = await second.closed()
        XCTAssertFalse(MobileChatWire.saysAccessRemoved(closed), closed)
        let device = await mac.host.pairedDevice()
        XCTAssertNotNil(device)
    }

    func testOnlyTheMacsOwnReasonReadsAsARemoval() {
        for text in [
            "timed out", "closed", "reset by peer", "closed by peer: 0", "closed by peer: 1",
            "aborted by peer: the server refused to accept a new connection",
            "ConnectionLost(ApplicationClosed(ApplicationClose { error_code: 0, reason: b\"\" }))",
            // A transport close can come from anyone on the network before the Mac has proved who it is.
            "aborted by peer: programa.access-removed (code 1)",
            "ConnectionClosed(ConnectionClose { error_code: APPLICATION_ERROR, frame_type: None, reason: b\"programa.access-removed\" })",
        ] {
            XCTAssertFalse(MobileChatWire.saysAccessRemoved(text), text)
        }
        for text in [
            "closed by peer: programa.access-removed (code 1)",
            "ConnectionLost(ApplicationClosed(ApplicationClose { error_code: 1, reason: b\"programa.access-removed\" }))",
        ] {
            XCTAssertTrue(MobileChatWire.saysAccessRemoved(text), text)
        }
    }

    @MainActor
    func testTheMacMaySleepAsSoonAsThePhoneIsRemoved() {
        XCTAssertEqual(MacAwakeKeeper.Demand(hasPairedPhone: false, agentIsActive: true), .releaseNow)
        XCTAssertEqual(MacAwakeKeeper.Demand(hasPairedPhone: false, agentIsActive: false), .releaseNow)
        XCTAssertEqual(MacAwakeKeeper.Demand(hasPairedPhone: true, agentIsActive: true), .hold)
        XCTAssertEqual(MacAwakeKeeper.Demand(hasPairedPhone: true, agentIsActive: false), .releaseLater)
    }
}
