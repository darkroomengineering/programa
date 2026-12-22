import XCTest
import Foundation

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// Report-only timing of the write the PTY tee makes for every output chunk
/// (`programa_stream_slot_write`), with no ring attached and with an attached 1 MiB ring, in
/// 4 KiB chunks. No baseline or threshold: the numbers go in the PR and S2 measures typing
/// latency end to end.
final class TerminalStreamRingPerformanceTests: XCTestCase {
    private static let chunkBytes = 4 * 1024
    private static let chunksPerIteration = 10_000

    private func measureWrites(into slot: UnsafeMutablePointer<programa_stream_slot>) {
        let chunk = [UInt8](repeating: 0x61, count: Self.chunkBytes)
        var offset: UInt64 = 0
        measure(metrics: [XCTClockMetric()]) {
            chunk.withUnsafeBufferPointer { buffer in
                for _ in 0..<Self.chunksPerIteration {
                    programa_stream_slot_write(slot, offset, buffer.baseAddress, buffer.count)
                    offset += UInt64(buffer.count)
                }
            }
        }
    }

    func testWriteTimingWithNoRingAttached() throws {
        let slot = try XCTUnwrap(programa_stream_slot_create())
        defer { programa_stream_slot_destroy(slot) }
        measureWrites(into: slot)
    }

    func testWriteTimingWithAttachedRing() throws {
        let slot = try XCTUnwrap(programa_stream_slot_create())
        defer { programa_stream_slot_destroy(slot) }
        let ring = try XCTUnwrap(programa_stream_ring_create(TerminalStreamHub.ringCapacityBytes))
        XCTAssertTrue(programa_stream_slot_install(slot, ring))
        programa_stream_ring_set_enabled(ring, true)
        measureWrites(into: slot)
    }
}
