import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// Frames survive the wire byte for byte, and bytes that are not a frame are refused before anything is allocated for
/// them.
final class TerminalStreamWireTests: XCTestCase {
    private func roundTrip(_ frame: TerminalStreamFrame) throws -> TerminalStreamFrame? {
        let framed = TerminalStreamWire.encode(frame)
        let length = try TerminalStreamWire.bodyLength(framed.prefix(TerminalStreamWire.headerBytes))
        XCTAssertEqual(length, framed.count - TerminalStreamWire.headerBytes)
        // A slice, so decoding can't depend on indices that start at 0.
        return try TerminalStreamWire.decode(framed.dropFirst(TerminalStreamWire.headerBytes))
    }

    func testEveryFrameRoundTrips() throws {
        let full = Data((0..<TerminalStreamWire.maximumContentBytes).map { UInt8(truncatingIfNeeded: $0) })
        let frames: [TerminalStreamFrame] = [
            .hello(version: 1, epoch: UUID()),
            .resumed(offset: 0), .resumed(offset: .max),
            .snapshot(offset: 1 << 40, columns: 200, rows: 50, seedBytes: 0),
            .snapshot(offset: .max, columns: 1, rows: 1, seedBytes: UInt32(TerminalStreamWire.maximumSeedBytes)),
            .seed(Data([0x1B])), .seed(full),
            .data(offset: 0, Data([0])), .data(offset: 0x0102_0304_0506_0708, full),
            .hold(.authPrompt), .hold(.passwordPrompt), .hold(.resizing), .heartbeat,
            .end(.unavailable), .end(.disabled), .end(.closed),
        ]
        for frame in frames {
            XCTAssertEqual(try roundTrip(frame), frame)
        }
    }

    func testLengthsOutsideTheLimitsAreRefused() throws {
        func header(_ length: UInt32) -> Data { withUnsafeBytes(of: length.bigEndian) { Data($0) } }
        for length in [0, UInt32(TerminalStreamWire.maximumBodyBytes) + 1, .max] {
            XCTAssertThrowsError(try TerminalStreamWire.bodyLength(header(length)))
        }
        XCTAssertThrowsError(try TerminalStreamWire.bodyLength(Data([0, 0, 1])))
        XCTAssertThrowsError(try TerminalStreamWire.bodyLength(Data()))
        XCTAssertEqual(
            try TerminalStreamWire.bodyLength(header(UInt32(TerminalStreamWire.maximumBodyBytes))),
            TerminalStreamWire.maximumBodyBytes
        )
        XCTAssertThrowsError(try TerminalStreamWire.decode(Data()))
        XCTAssertThrowsError(try TerminalStreamWire.decode(Data(repeating: 5, count: TerminalStreamWire.maximumBodyBytes + 1)))
    }

    func testEveryTruncationOfAFixedFrameIsRefused() {
        let frames: [TerminalStreamFrame] = [
            .hello(version: 1, epoch: UUID()), .resumed(offset: 7),
            .snapshot(offset: 7, columns: 80, rows: 24, seedBytes: 9), .data(offset: 7, Data([1])), .seed(Data([1])),
            .hold(.resizing), .end(.closed),
        ]
        for frame in frames {
            let body = TerminalStreamWire.encode(frame).dropFirst(TerminalStreamWire.headerBytes)
            for count in 1..<body.count {
                XCTAssertThrowsError(try TerminalStreamWire.decode(body.prefix(count)), "\(frame) cut to \(count)")
            }
        }
    }

    func testTrailingBytesAreRefused() {
        for frame in [TerminalStreamFrame.resumed(offset: 7), .hold(.resizing), .heartbeat, .end(.closed)] {
            let body = TerminalStreamWire.encode(frame).dropFirst(TerminalStreamWire.headerBytes) + [0]
            XCTAssertThrowsError(try TerminalStreamWire.decode(body), "\(frame)")
        }
    }

    func testImpossibleValuesAreRefused() {
        let frames: [TerminalStreamFrame] = [
            .snapshot(offset: 0, columns: 0, rows: 24, seedBytes: 1),
            .snapshot(offset: 0, columns: 80, rows: 0, seedBytes: 1),
            .snapshot(offset: 0, columns: .max, rows: .max, seedBytes: 1),
            .snapshot(offset: 0, columns: 80, rows: 24, seedBytes: UInt32(TerminalStreamWire.maximumSeedBytes) + 1),
            .data(offset: .max, Data([1])),
        ]
        for frame in frames {
            let body = TerminalStreamWire.encode(frame).dropFirst(TerminalStreamWire.headerBytes)
            XCTAssertThrowsError(try TerminalStreamWire.decode(body), "\(frame)")
        }
    }

    func testANewerMacsFramesAndReasonsAreTolerated() throws {
        XCTAssertNil(try TerminalStreamWire.decode(Data([200, 1, 2, 3])))
        let hold = TerminalStreamWire.encode(.hold(.resizing)).dropFirst(TerminalStreamWire.headerBytes)
        XCTAssertEqual(try TerminalStreamWire.decode(hold.dropLast() + [99]), .hold(.other))
        let end = TerminalStreamWire.encode(.end(.closed)).dropFirst(TerminalStreamWire.headerBytes)
        XCTAssertEqual(try TerminalStreamWire.decode(end.dropLast() + [99]), .end(.other))
        let epoch = UUID()
        let hello = TerminalStreamWire.encode(.hello(version: 2, epoch: epoch)).dropFirst(TerminalStreamWire.headerBytes)
        XCTAssertEqual(try TerminalStreamWire.decode(hello + [1, 2, 3]), .hello(version: 2, epoch: epoch))
    }

    /// The Mac decodes the request from a phone it doesn't trust, and an older peer's snapshot lacks the capability.
    func testRequestDecodingRefusesNonsenseAndCapabilityIsOptional() throws {
        let workspace = UUID(), surface = UUID(), epoch = UUID()
        func request(_ offset: String) -> Data {
            Data("""
            {"terminalStream":{"workspaceID":"\(workspace)","surfaceID":"\(surface)",
            "resume":{"epoch":"\(epoch)","offset":\(offset)}}}
            """.utf8)
        }
        guard case let .terminalStream(_, _, resume) = try JSONDecoder().decode(
            MobileChatRequest.self, from: request("18446744073709551615")
        ) else { return XCTFail("not a stream request") }
        XCTAssertEqual(resume, TerminalStreamResume(epoch: epoch, offset: .max))
        for offset in ["-1", "1e40", "18446744073709551616", "\"7\"", "1.5", "[]"] {
            XCTAssertThrowsError(try JSONDecoder().decode(MobileChatRequest.self, from: request(offset)), offset)
        }

        let older = try JSONDecoder().decode(MobileChatSnapshot.self, from: Data(#"{"repositories":[],"jobs":[]}"#.utf8))
        XCTAssertNil(older.supportsTerminalStream)
        let off = String(decoding: try JSONEncoder().encode(WorkspaceCapabilities.none), as: UTF8.self)
        XCTAssertFalse(off.contains("supportsTerminalStream"))
    }
}
