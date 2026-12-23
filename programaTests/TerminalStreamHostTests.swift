import IrohLib
import XCTest
import os

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// The real send loop over a fake terminal, first into a reader that stalls and then over QUIC to a phone on loopback:
/// who gets anything at all, and what cuts it off.
final class TerminalStreamHostTests: XCTestCase {
    /// Owns the journal's memory, as a terminal's tap context does.
    private final class Tap: @unchecked Sendable {
        let slot = programa_stream_slot_create()!
        private var written: UInt64 = 0

        init() { XCTAssertTrue(programa_stream_slot_install(slot, programa_stream_ring_create(1 << 20))) }
        deinit { programa_stream_slot_destroy(slot) }

        func print(_ text: String) {
            let bytes = Array(text.utf8)
            programa_stream_slot_write(slot, written, bytes, bytes.count)
            written += UInt64(bytes.count)
        }

        func journal() -> TerminalStreamJournal {
            .begin(slot: slot, ring: programa_stream_slot_ring(slot)!, owner: self)
        }
    }

    @MainActor
    private final class Terminal: TerminalStreamSource {
        let tap = Tap()
        var answer = TerminalStreamCheck.open(.init(columns: 80, rows: 24, cursor: nil))
        private(set) var attachments = 0
        private(set) var detachments = 0
        private var journal: TerminalStreamJournal?

        func attach() -> TerminalStreamJournal? {
            attachments += 1
            journal = tap.journal()
            return journal
        }

        func check(readingCursor: Bool) -> TerminalStreamCheck { answer }

        func snapshot(scrollbackRows: Int) -> (TerminalStreamSnapshot, TerminalStreamJournal?) {
            guard case let .open(screen) = answer, let journal else { return (.refused(answer), nil) }
            let seed = TerminalStreamSeed(
                epoch: journal.epoch, offset: journal.window().end, screen: screen, bytes: Data("screen".utf8)
            )
            return (.ready(seed), journal)
        }

        func detach() { detachments += 1 }
    }

    /// Accepts `room` frames and then keeps the next write waiting, like a phone that stopped reading.
    private final class StalledReader: TerminalStreamSink {
        private struct Contents {
            var frames: [Data] = []
            var isDisconnected = false
        }

        private let contents = OSAllocatedUnfairLock(initialState: Contents())
        private let room: Int
        private let stalled: XCTestExpectation?

        init(room: Int, stalled: XCTestExpectation? = nil) {
            self.room = room
            self.stalled = stalled
        }

        var isGone: Bool { contents.withLock { $0.isDisconnected } }
        var frames: [Data] { contents.withLock { $0.frames } }

        func write(_ data: Data) async throws {
            let fits = contents.withLock { contents in
                guard contents.frames.count < room else { return false }
                contents.frames.append(data)
                return true
            }
            if fits { return }
            stalled?.fulfill()
            while !isGone { try await Task.sleep(for: .milliseconds(5)) }
            throw CancellationError()
        }

        func finish() {}
        func disconnect() { contents.withLock { $0.isDisconnected = true } }
    }

    // MARK: The loop

    @MainActor
    func testAHoldCutsOffAWriteThatASlowPhoneKeepsWaiting() async {
        let terminal = Terminal()
        let stalled = expectation(description: "stalled")
        // hello, snapshot, seed; the output after them waits.
        let sink = StalledReader(room: 3, stalled: stalled)
        let loop = Task { await TerminalStreamLoop(source: terminal, sink: sink, resume: nil) { true }.run() }
        let printer = Task {
            while !Task.isCancelled {
                terminal.tap.print("output")
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        await fulfillment(of: [stalled], timeout: 10)
        printer.cancel()
        XCTAssertFalse(sink.isGone)

        terminal.answer = .held(.passwordPrompt)
        await loop.value

        XCTAssertTrue(sink.isGone)
        XCTAssertEqual(sink.frames.count, 3)
        XCTAssertEqual(terminal.detachments, 1)
    }

    @MainActor
    func testAPhoneThatLeavesLetsGoOfTheTerminal() async {
        let terminal = Terminal()
        let sink = StalledReader(room: .max)
        let loop = Task { await TerminalStreamLoop(source: terminal, sink: sink, resume: nil) { true }.run() }
        while sink.frames.count < 3 { try? await Task.sleep(for: .milliseconds(10)) }
        sink.disconnect()
        await loop.value
        XCTAssertEqual(terminal.attachments, 1)
        XCTAssertEqual(terminal.detachments, 1)
    }

    // MARK: Over QUIC

    private final class Identity: MobileChatIdentityStoring {
        private let saved: OSAllocatedUnfairLock<MobileChatIdentity>
        init(_ identity: MobileChatIdentity) { saved = OSAllocatedUnfairLock(initialState: identity) }
        func loadOrCreate() -> MobileChatIdentity { saved.withLock { $0 } }
        func save(_ identity: MobileChatIdentity) { saved.withLock { $0 = identity } }
    }

    private struct Mac {
        let host: MobileChatHost
        let address: EndpointAddr
    }

    private func endpoint() async throws -> Endpoint {
        let endpoint = try await Endpoint.bind(options: EndpointOptions(
            preset: presetMinimal(),
            bindAddr: "127.0.0.1:0",
            alpns: [MobileChatWire.alpn],
            relayMode: RelayMode.disabled(),
            portMappingEnabled: false,
            initialMaxConcurrentBiStreams: 0,
            initialMaxConcurrentUniStreams: 0
        ))
        addTeardownBlock { try? await endpoint.close() }
        return endpoint
    }

    private func mac(pairedWith peerID: String?, terminal: Terminal?) async throws -> Mac {
        let endpoint = try await endpoint()
        let peer = peerID.map { MobileChatIdentity.Peer(id: $0, name: "Phone", enrollmentID: UUID()) }
        let identity = MobileChatIdentity(secret: Data(count: 32), peer: peer)
        let host = MobileChatHost(
            endpoint: endpoint, storage: Identity(identity), identity: identity,
            openWorkspaces: { _ in nil },
            workspaceRequest: { _, _, _ in .failure(.unavailable) },
            liveScreen: { _, _, _ in .heartbeat },
            globalRequest: { _, _, _ in .failure(.unavailable) },
            offersTerminalStream: { _ in terminal != nil },
            terminalSource: { _, _, _ in terminal },
            onDeviceChange: { _ in }
        )
        await host.startAccepting()
        addTeardownBlock { await host.close() }
        let sockets = endpoint.boundSockets().filter { $0.hasPrefix("127.0.0.1:") }
        return Mac(host: host, address: EndpointAddr(id: endpoint.id(), relayUrl: nil, addresses: sockets))
    }

    /// A phone with one connection and what its terminal engine shows.
    private final class Phone {
        let connection: Connection
        private(set) var shown = ""
        private(set) var receiver = TerminalStreamReceiver()
        private var reader: RecvStream?

        init(_ endpoint: Endpoint, to mac: Mac) async throws {
            connection = try await endpoint.connect(addr: mac.address, alpn: MobileChatWire.alpn)
        }

        func send(_ body: Data) async throws {
            let stream = try await connection.openBi()
            try await stream.send().writeAll(buf: body)
            try await stream.send().finish()
            reader = stream.recv()
        }

        func openStream() async throws {
            let request = MobileChatRequest.terminalStream(workspaceID: UUID(), surfaceID: UUID(), resume: receiver.resumePoint)
            try await send(JSONEncoder().encode(request))
        }

        func nextFrame() async throws -> TerminalStreamFrame? {
            let reader = try XCTUnwrap(reader)
            let header = try await reader.readExact(size: UInt32(TerminalStreamWire.headerBytes))
            let length = try TerminalStreamWire.bodyLength(header)
            return try TerminalStreamWire.decode(try await reader.readExact(size: UInt32(length)))
        }

        func read(until text: String) async throws {
            while !shown.hasSuffix(text) {
                guard let frame = try await nextFrame() else { continue }
                for action in receiver.apply(frame) {
                    switch action {
                    case .reset: shown = ""
                    case let .feed(bytes): shown += String(decoding: bytes, as: UTF8.self)
                    case .hold, .end, .restart: throw CocoaError(.coderReadCorrupt)
                    }
                }
            }
        }

        /// How the connection ended, once nothing more can be read from it.
        func farewell() async throws -> String {
            do {
                while true { _ = try await nextFrame() }
            } catch {
                return await connection.closed()
            }
        }
    }

    private func isInterruption(_ farewell: String) -> Bool { farewell.contains(TerminalStreamWire.interruptedReason) }

    /// A paired phone that shows what the terminal printed.
    @MainActor
    private func streaming() async throws -> (mac: Mac, terminal: Terminal, phone: Phone, endpoint: Endpoint) {
        let endpoint = try await endpoint()
        let terminal = Terminal()
        let mac = try await mac(pairedWith: endpoint.id().description, terminal: terminal)
        let phone = try await Phone(endpoint, to: mac)
        try await phone.openStream()
        try await phone.read(until: "screen")
        terminal.tap.print(" and output")
        try await phone.read(until: "output")
        XCTAssertEqual(phone.shown, "screen and output")
        return (mac, terminal, phone, endpoint)
    }

    private func until(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out")
    }

    @MainActor
    func testAnUnpairedPhoneGetsNothing() async throws {
        let terminal = Terminal()
        let mac = try await mac(pairedWith: nil, terminal: terminal)
        // The Mac may have closed the connection before the phone's side of the handshake returns.
        if let phone = try? await Phone(endpoint(), to: mac) {
            try? await phone.openStream()
            let farewell = await phone.connection.closed()
            XCTAssertTrue(MobileChatWire.saysAccessRemoved(farewell), farewell)
        }

        // While another phone may pair, a stranger's request is read, and refused.
        _ = try await mac.host.openInvitation()
        let stranger = try await Phone(endpoint(), to: mac)
        try? await stranger.openStream()
        let refusal = await stranger.connection.closed()
        XCTAssertTrue(MobileChatWire.saysAccessRemoved(refusal), refusal)
        XCTAssertEqual(terminal.attachments, 0)
    }

    @MainActor
    func testAPairedPhoneWithoutThePermissionHearsItIsOffAndNothingElse() async throws {
        let endpoint = try await endpoint()
        let mac = try await mac(pairedWith: endpoint.id().description, terminal: nil)
        let phone = try await Phone(endpoint, to: mac)
        try await phone.openStream()
        let frame = try await phone.nextFrame()
        XCTAssertEqual(frame, .end(.disabled))
        guard case let .snapshot(snapshot) = await mac.host.response(for: .list, peerID: endpoint.id().description) else {
            return XCTFail("no list")
        }
        XCTAssertNil(snapshot.supportsTerminalStream)
    }

    @MainActor
    func testTurningThePermissionOffCutsARunningStreamAndKeepsThePairing() async throws {
        let (mac, terminal, phone, _) = try await streaming()
        terminal.answer = .ended(.disabled)
        await mac.host.endTerminalStream()
        terminal.tap.print("late")
        let farewell = try await phone.farewell()
        XCTAssertTrue(isInterruption(farewell), farewell)
        XCTAssertFalse(MobileChatWire.saysAccessRemoved(farewell), farewell)
        await until { terminal.detachments == 1 }
        let device = await mac.host.pairedDevice()
        XCTAssertNotNil(device)
    }

    @MainActor
    func testRemovingThePhoneCutsARunningStream() async throws {
        let (mac, terminal, phone, _) = try await streaming()
        try await mac.host.revoke()
        let farewell = try await phone.farewell()
        XCTAssertTrue(MobileChatWire.saysAccessRemoved(farewell), farewell)
        await until { terminal.detachments == 1 }
    }

    @MainActor
    func testAHoldClosesTheConnectionAndTheNextOneHearsWhy() async throws {
        let (mac, terminal, phone, endpoint) = try await streaming()
        terminal.answer = .held(.passwordPrompt)
        terminal.tap.print("hidden")
        let farewell = try await phone.farewell()
        XCTAssertTrue(isInterruption(farewell), farewell)

        let again = try await Phone(endpoint, to: mac)
        try await again.openStream()
        let frame = try await again.nextFrame()
        XCTAssertEqual(frame, .hold(.passwordPrompt))
        terminal.answer = .open(.init(columns: 80, rows: 24, cursor: nil))
        try await again.read(until: "screen")
        XCTAssertEqual(again.shown, "screen")
    }

    @MainActor
    func testMalformedAndOversizedRequestsCloseTheConnectionAndTheMacGoesOn() async throws {
        let endpoint = try await endpoint()
        let terminal = Terminal()
        let mac = try await mac(pairedWith: endpoint.id().description, terminal: terminal)
        let request = try JSONEncoder().encode(
            MobileChatRequest.terminalStream(workspaceID: UUID(), surfaceID: UUID(), resume: nil)
        )
        for body in [
            Data(), Data([0xFF, 0, 0xFF]), request.dropLast(3),
            Data(#"{"terminalStream":{"workspaceID":"x","surfaceID":"y"}}"#.utf8),
            Data(repeating: UInt8(ascii: " "), count: MobileChatWire.maximumRequestBytes + 1) + request,
        ] {
            let phone = try await Phone(endpoint, to: mac)
            try? await phone.send(body)
            _ = await phone.connection.closed()
        }
        XCTAssertEqual(terminal.attachments, 0)

        let phone = try await Phone(endpoint, to: mac)
        try await phone.openStream()
        try await phone.read(until: "screen")
    }
}
