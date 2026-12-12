import Darwin
import Foundation
import XCTest
import os

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

@MainActor
final class PortScannerBurstLifecycleTests: XCTestCase {
    func testListenersReportsLoopbackListenersOfLivePID() throws {
        // The app host can already own a listener for its event stream.
        let pid = Int(getpid())
        let baseline = PortScanner.listeners(pids: [pid])[pid]?.ports ?? []
        let v4 = try TestListener(family: AF_INET)
        let v6 = try TestListener(family: AF_INET6)
        defer {
            v4.close()
            v6.close()
        }

        let listeners = PortScanner.listeners(pids: [pid, 0, -1, 2_000_000_000])

        XCTAssertEqual(Set(listeners.keys), [pid])
        XCTAssertEqual(listeners[pid]?.ports, baseline.union([v4.port, v6.port]))
        XCTAssertFalse(listeners[pid]?.command.isEmpty ?? true)
    }

    func testListenersDropsClosedListener() throws {
        let listener = try TestListener(family: AF_INET)
        let closedPort = listener.port
        listener.close()

        let listeners = PortScanner.listeners(pids: [Int(getpid())])

        XCTAssertFalse(listeners[Int(getpid())]?.ports.contains(closedPort) ?? false)
    }

    func testProcessTableLinksThisProcessToItsParent() throws {
        let table = try XCTUnwrap(PortScanner.processTable())

        XCTAssertEqual(table[Int(getpid())]?.parentPid, Int(getppid()))
    }

    func testPidsByTTYMatchesControllingTerminalDevice() throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var slavePath = [CChar](repeating: 0, count: 128)
        try XCTSkipIf(openpty(&master, &slave, &slavePath, nil, nil) != 0, "no pty available")
        defer {
            Darwin.close(master)
            Darwin.close(slave)
        }
        var status = stat()
        XCTAssertEqual(stat(slavePath, &status), 0)
        let ttyName = String(cString: slavePath).replacingOccurrences(of: "/dev/", with: "")
        let device = UInt32(bitPattern: status.st_rdev)
        let table: [Int: PortScanner.ProcessEntry] = [
            100: .init(parentPid: 1, ttyDevice: device),
            101: .init(parentPid: 100, ttyDevice: device),
            102: .init(parentPid: 1, ttyDevice: UInt32.max),
            103: .init(parentPid: 1, ttyDevice: device &+ 1),
        ]

        XCTAssertEqual(
            PortScanner.pidsByTTY(processTable: table, ttyNames: [ttyName, "programa-test-missing"]),
            [100: ttyName, 101: ttyName]
        )
        XCTAssertEqual(PortScanner.pidsByTTY(processTable: table, ttyNames: ["programa-test-missing"]), [:])
        XCTAssertEqual(
            PortScanner.pidsByTTY(processTable: table, ttyNames: ["../../\(ttyName)", "/tmp/\(ttyName)"]),
            [:]
        )
    }

    func testAgentScanPublishesListenerPortsOfTrackedPID() async throws {
        let listener = try TestListener(family: AF_INET)
        defer { listener.close() }
        let workspaceID = UUID()
        let scanner = PortScanner(observesAppVisibility: false)
        let publication = expectation(description: "agent ports publish")
        var publishedPorts: [Int]?
        scanner.onAgentPortsUpdated = { callbackWorkspaceID, ports in
            guard callbackWorkspaceID == workspaceID, publishedPorts == nil else { return }
            publishedPorts = ports
            publication.fulfill()
        }
        defer { scanner.onAgentPortsUpdated = nil }

        scanner.refreshAgentPorts(workspaceId: workspaceID, agentPIDs: [Int(getpid())])
        await fulfillment(of: [publication], timeout: 10)

        XCTAssertEqual(publishedPorts?.contains(listener.port), true)
    }

    func testUnregisteringFinalPanelCancelsQueuedBurstBeforeReplacementPanelAppears() async {
        let scanner = PortScanner(observesAppVisibility: false)
        let workspaceID = UUID()
        let panelID = UUID()
        let firstPublication = expectation(description: "initial panel scan publishes")
        let staleBurstPublication = expectation(
            description: "cancelled burst does not scan a replacement panel without a kick"
        )
        staleBurstPublication.isInverted = true
        var receivedFirstPublication = false
        scanner.onPortsUpdated = { callbackWorkspaceID, callbackPanelID, _ in
            guard callbackWorkspaceID == workspaceID, callbackPanelID == panelID else { return }
            if receivedFirstPublication {
                staleBurstPublication.fulfill()
            } else {
                receivedFirstPublication = true
                firstPublication.fulfill()
            }
        }
        defer { scanner.onPortsUpdated = nil }

        scanner.registerTTY(workspaceId: workspaceID, panelId: panelID, ttyName: "programa-test-old")
        scanner.kick(workspaceId: workspaceID, panelId: panelID)
        await fulfillment(of: [firstPublication], timeout: 3)

        scanner.unregisterPanel(workspaceId: workspaceID, panelId: panelID)
        scanner.registerTTY(workspaceId: workspaceID, panelId: panelID, ttyName: "programa-test-new")

        await fulfillment(of: [staleBurstPublication], timeout: 2)
    }

    func testUnregisteringOnePanelPreservesBurstForRetainedPanel() async {
        let scanner = PortScanner(observesAppVisibility: false)
        let workspaceID = UUID()
        let removedPanelID = UUID()
        let retainedPanelID = UUID()
        let removedInitialPublication = expectation(description: "removed panel initially publishes")
        let retainedInitialPublication = expectation(description: "retained panel initially publishes")
        let retainedFollowupPublication = expectation(description: "retained panel receives next burst scan")
        let removedFollowupPublication = expectation(description: "removed panel receives no later result")
        removedFollowupPublication.isInverted = true
        var initialPanels: Set<UUID> = []
        var observingFollowup = false
        scanner.onPortsUpdated = { callbackWorkspaceID, callbackPanelID, _ in
            guard callbackWorkspaceID == workspaceID else { return }
            if observingFollowup {
                if callbackPanelID == retainedPanelID {
                    retainedFollowupPublication.fulfill()
                } else if callbackPanelID == removedPanelID {
                    removedFollowupPublication.fulfill()
                }
                return
            }
            guard initialPanels.insert(callbackPanelID).inserted else { return }
            if callbackPanelID == removedPanelID {
                removedInitialPublication.fulfill()
            } else if callbackPanelID == retainedPanelID {
                retainedInitialPublication.fulfill()
            }
        }
        defer { scanner.onPortsUpdated = nil }

        scanner.registerTTY(
            workspaceId: workspaceID,
            panelId: removedPanelID,
            ttyName: "programa-test-removed"
        )
        scanner.registerTTY(
            workspaceId: workspaceID,
            panelId: retainedPanelID,
            ttyName: "programa-test-retained"
        )
        scanner.kick(workspaceId: workspaceID, panelId: removedPanelID)
        scanner.kick(workspaceId: workspaceID, panelId: retainedPanelID)
        await fulfillment(
            of: [removedInitialPublication, retainedInitialPublication],
            timeout: 3
        )

        observingFollowup = true
        scanner.unregisterPanel(workspaceId: workspaceID, panelId: removedPanelID)

        await fulfillment(
            of: [retainedFollowupPublication, removedFollowupPublication],
            timeout: 2
        )
    }

    func testStalePanelCompletionIsDroppedWhileCurrentAgentResultSurvives() async {
        let scanner = PortScanner(observesAppVisibility: false)
        let workspaceID = UUID()
        let panelID = UUID()
        let agentPublication = expectation(description: "agent result survives panel generation change")
        let stalePanelPublication = expectation(description: "stale panel snapshot is not published")
        stalePanelPublication.isInverted = true
        var receivedAgentPublication = false
        scanner.onPortsUpdated = { callbackWorkspaceID, callbackPanelID, _ in
            guard callbackWorkspaceID == workspaceID, callbackPanelID == panelID else { return }
            stalePanelPublication.fulfill()
        }
        scanner.onAgentPortsUpdated = { callbackWorkspaceID, ports in
            guard callbackWorkspaceID == workspaceID, !receivedAgentPublication else { return }
            receivedAgentPublication = true
            XCTAssertTrue(ports.isEmpty)
            agentPublication.fulfill()
        }
        scanner.agentPIDsProvider = { callbackWorkspaceIDs in
            XCTAssertEqual(callbackWorkspaceIDs, [workspaceID])
            scanner.unregisterPanel(workspaceId: workspaceID, panelId: panelID)
            scanner.registerTTY(
                workspaceId: workspaceID,
                panelId: panelID,
                ttyName: "programa-test-replacement"
            )
            return [:]
        }
        defer {
            scanner.onPortsUpdated = nil
            scanner.onAgentPortsUpdated = nil
            scanner.agentPIDsProvider = nil
        }

        scanner.registerTTY(
            workspaceId: workspaceID,
            panelId: panelID,
            ttyName: "programa-test-snapshot"
        )
        scanner.kick(workspaceId: workspaceID, panelId: panelID)

        await fulfillment(of: [agentPublication, stalePanelPublication], timeout: 2)
    }
}

private final class TestListener {
    let port: Int
    private var descriptor: Int32

    init(family: Int32) throws {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var failure: Int32 = 0
        withUnsafeMutablePointer(to: &storage) { storagePointer in
            storagePointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                if family == AF_INET6 {
                    address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                        $0.pointee.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                        $0.pointee.sin6_family = sa_family_t(AF_INET6)
                        $0.pointee.sin6_addr = in6addr_loopback
                    }
                    length = socklen_t(MemoryLayout<sockaddr_in6>.size)
                } else {
                    address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        $0.pointee.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                        $0.pointee.sin_family = sa_family_t(AF_INET)
                        $0.pointee.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
                    }
                    length = socklen_t(MemoryLayout<sockaddr_in>.size)
                }
                if Darwin.bind(fd, address, length) != 0 || listen(fd, 1) != 0
                    || getsockname(fd, address, &length) != 0
                {
                    failure = errno
                }
            }
        }
        guard failure == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        // sin_port and sin6_port share an offset in both address layouts.
        let networkPort = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port }
        }
        port = Int(UInt16(bigEndian: networkPort))
        descriptor = fd
    }

    func close() {
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
    }
}
