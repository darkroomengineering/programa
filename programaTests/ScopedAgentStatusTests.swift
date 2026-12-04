import Darwin
import Foundation
import XCTest
#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class ScopedAgentStatusTests: XCTestCase {
    func testSnapshotProjectsOnlyTypedStateAndSortsDeterministically() throws {
        let first = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let second = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let workspaces: [(UUID, [UUID: AgentActivityState])] = [
            (second, [first: .idle]),
            (first, [second: .working, first: .blocked]),
        ]

        let frame = try XCTUnwrap(ScopedAgentStatusSnapshot.encode(workspaces))
        XCTAssertEqual(frame, ScopedAgentStatusSnapshot.encode(workspaces.reversed()))
        XCTAssertEqual(frame.last, 0x0a)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["contract", "agents"])
        XCTAssertEqual(payload["contract"] as? Int, 1)
        let agents = try XCTUnwrap(payload["agents"] as? [[String: String]])
        XCTAssertEqual(agents, [
            ["workspace_id": first.uuidString, "surface_id": first.uuidString, "state": "blocked"],
            ["workspace_id": first.uuidString, "surface_id": second.uuidString, "state": "working"],
            ["workspace_id": second.uuidString, "surface_id": first.uuidString, "state": "idle"],
        ])
    }

    func testSnapshotDoesNotReportPartialOrDuplicateState() throws {
        let workspace = UUID()
        var agents: [UUID: AgentActivityState] = [:]
        for _ in 0..<ScopedAgentStatusSnapshot.maximumAgents { agents[UUID()] = .working }
        let complete = try XCTUnwrap(ScopedAgentStatusSnapshot.encode([(workspace, agents)]))
        XCTAssertLessThanOrEqual(complete.count, ScopedAgentStatusSnapshot.maximumLineBytes)
        XCTAssertNil(ScopedAgentStatusSnapshot.encode([(workspace, agents), (workspace, [:])]))
        agents[UUID()] = .idle
        XCTAssertNil(ScopedAgentStatusSnapshot.encode([(workspace, agents)]))
    }

    func testAuthorizedSubscriberGetsSnapshotAndRevocationClosesIdleConnection() async throws {
        let directory = fixtureDirectory()
        let transport = ScopedAgentStatusTransport(directory: directory) { _, _ in true }
        defer { transport.revoke() }
        let empty = await transport.hasSubscribers()
        XCTAssertFalse(empty)
        assertMode(0o700, at: directory)
        assertMode(0o600, at: directory + "/status.sock")

        let client = try connect(at: directory)
        defer { close(client) }
        let admitted = await transport.hasSubscribers()
        XCTAssertTrue(admitted)
        let snapshot = try XCTUnwrap(ScopedAgentStatusSnapshot.encode([]))
        await transport.publish(snapshot)
        try receive(snapshot, from: client)

        transport.revoke()
        try assertClosed(client)
        _ = await transport.hasSubscribers() // Wait for socket pathname cleanup.
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory + "/status.sock"))
        try FileManager.default.removeItem(atPath: directory)
    }

    func testUnverifiedSubscriberCannotReceiveAndInputClosesAValidPeer() async throws {
        let directory = fixtureDirectory()
        let unverified = ScopedAgentStatusTransport(directory: directory) { _, _ in false }
        defer { unverified.revoke() }
        _ = await unverified.hasSubscribers()
        let rejectedClient = try connect(at: directory)
        defer { close(rejectedClient) }
        let rejected = await unverified.hasSubscribers()
        XCTAssertFalse(rejected)
        try assertClosed(rejectedClient)
        unverified.revoke()
        _ = await unverified.hasSubscribers()

        let verified = ScopedAgentStatusTransport(directory: directory) { _, _ in true }
        defer { verified.revoke() }
        _ = await verified.hasSubscribers()
        let client = try connect(at: directory)
        defer { close(client) }
        let admitted = await verified.hasSubscribers()
        XCTAssertTrue(admitted)
        let request = Data("{\"method\":\"system.tree\"}\n".utf8)
        XCTAssertEqual(request.withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }, request.count)
        let snapshot = try XCTUnwrap(ScopedAgentStatusSnapshot.encode([]))
        await verified.publish(snapshot)
        try assertClosed(client) // No bytes were processed and no frame was sent.
        verified.revoke()
        _ = await verified.hasSubscribers()
        try FileManager.default.removeItem(atPath: directory)
    }

    private func fixtureDirectory() -> String {
        "/tmp/programa-status-test-\(UUID().uuidString)"
    }

    private func assertMode(_ mode: mode_t, at path: String) {
        var entry = stat()
        XCTAssertEqual(lstat(path, &entry), 0)
        XCTAssertEqual(entry.st_uid, geteuid())
        XCTAssertEqual(entry.st_mode & 0o7777, mode)
    }

    private func connect(at directory: String) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.ECONNREFUSED) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array((directory + "/status.sock").utf8CString)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            bytes.withUnsafeBytes { destination.copyBytes(from: $0) }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let failure = errno
            close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .ECONNREFUSED)
        }
        return descriptor
    }

    private func receive(_ expected: Data, from descriptor: Int32) throws {
        var bytes = [UInt8](repeating: 0, count: expected.count)
        var received = Data()
        while received.count < expected.count {
            try waitForInput(descriptor)
            let count = recv(descriptor, &bytes, expected.count - received.count, 0)
            guard count > 0 else { throw POSIXError(.ECONNRESET) }
            received.append(contentsOf: bytes.prefix(count))
        }
        XCTAssertEqual(received, expected)
    }

    private func assertClosed(_ descriptor: Int32) throws {
        try waitForInput(descriptor)
        var byte: UInt8 = 0
        let count = recv(descriptor, &byte, 1, 0)
        XCTAssertTrue(count == 0 || (count == -1 && errno == ECONNRESET))
    }

    private func waitForInput(_ descriptor: Int32) throws {
        var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&entry, 1, 1_000) > 0 else { throw POSIXError(.ETIMEDOUT) }
    }
}
