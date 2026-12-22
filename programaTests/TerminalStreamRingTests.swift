import XCTest
import Foundation

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// The raw-output journal ring (`Sources/terminal_stream_ring.c`) and its Swift reader
/// (`TerminalStreamJournal`): absolute offsets, wrap, chunks larger than the ring, overruns that
/// are always reported, gaps between chunks, and a concurrent producer and reader that never
/// accept a wrong byte.
final class TerminalStreamRingTests: XCTestCase {
    private var slots: [UnsafeMutablePointer<programa_stream_slot>] = []

    override func tearDown() {
        slots.forEach { programa_stream_slot_destroy($0) }
        slots.removeAll()
        super.tearDown()
    }

    /// A slot holding an enabled ring of `capacity` bytes. The slot frees the ring in tearDown.
    private func makeSlot(capacity: Int, enabled: Bool = true) throws -> (UnsafeMutablePointer<programa_stream_slot>, OpaquePointer) {
        let slot = try XCTUnwrap(programa_stream_slot_create())
        slots.append(slot)
        let ring = try XCTUnwrap(programa_stream_ring_create(capacity))
        XCTAssertTrue(programa_stream_slot_install(slot, ring))
        programa_stream_ring_set_enabled(ring, enabled)
        return (slot, ring)
    }

    /// Writes the pattern bytes for `range` at the offset where the range starts.
    private func write(_ range: Range<Int>, to slot: UnsafeMutablePointer<programa_stream_slot>) {
        bytes(range).withUnsafeBufferPointer { buffer in
            programa_stream_slot_write(slot, UInt64(range.lowerBound), buffer.baseAddress, buffer.count)
        }
    }

    private struct RingRead {
        let result: Int
        let bytes: [UInt8]
        let oldest: UInt64
        let end: UInt64
    }

    private func read(_ ring: OpaquePointer, from offset: UInt64, max: Int = 1 << 16) -> RingRead {
        var out = [UInt8](repeating: 0, count: max)
        var oldest: UInt64 = 0
        var end: UInt64 = 0
        let result = out.withUnsafeMutableBufferPointer { buffer in
            programa_stream_ring_read(ring, offset, buffer.baseAddress, buffer.count, &oldest, &end)
        }
        return RingRead(result: result, bytes: Array(out.prefix(Swift.max(result, 0))), oldest: oldest, end: end)
    }

    private func bytes(_ range: Range<Int>) -> [UInt8] {
        range.map { UInt8(truncatingIfNeeded: $0) }
    }

    func testCreateRejectsCapacityThatIsNotAPowerOfTwo() {
        XCTAssertNil(programa_stream_ring_create(0))
        XCTAssertNil(programa_stream_ring_create(24))
        let ring = programa_stream_ring_create(32)
        XCTAssertNotNil(ring)
        programa_stream_ring_destroy(ring)
    }

    func testWrapKeepsAbsoluteOffsets() throws {
        let (slot, ring) = try makeSlot(capacity: 16)
        write(0..<10, to: slot)
        let first = read(ring, from: 0)
        XCTAssertEqual(first.result, 10)
        XCTAssertEqual(first.bytes, bytes(0..<10))

        write(10..<22, to: slot)
        let wrapped = read(ring, from: 10)
        XCTAssertEqual(wrapped.result, 12)
        XCTAssertEqual(wrapped.bytes, bytes(10..<22))
        XCTAssertEqual(wrapped.oldest, 6)
        XCTAssertEqual(wrapped.end, 22)

        let tail = read(ring, from: 6, max: 5)
        XCTAssertEqual(tail.result, 5)
        XCTAssertEqual(tail.bytes, bytes(6..<11))
    }

    func testReadAtEndIsCaughtUp() throws {
        let (slot, ring) = try makeSlot(capacity: 16)
        XCTAssertEqual(read(ring, from: 0).result, 0)
        write(0..<4, to: slot)
        let caughtUp = read(ring, from: 4)
        XCTAssertEqual(caughtUp.result, 0)
        XCTAssertEqual(caughtUp.oldest, 0)
        XCTAssertEqual(caughtUp.end, 4)
    }

    func testChunkLargerThanCapacityKeepsTailAndAdvancesEnd() throws {
        let (slot, ring) = try makeSlot(capacity: 16)
        write(0..<3, to: slot)
        write(3..<43, to: slot)

        let held = read(ring, from: 27)
        XCTAssertEqual(held.result, 16)
        XCTAssertEqual(held.bytes, bytes(27..<43))
        XCTAssertEqual(held.oldest, 27)
        XCTAssertEqual(held.end, 43)

        let lost = read(ring, from: 3)
        XCTAssertEqual(lost.result, -1)
        XCTAssertEqual(lost.oldest, 27)
        XCTAssertEqual(lost.end, 43)
    }

    func testOverrunIsReportedWithWindow() throws {
        let (slot, ring) = try makeSlot(capacity: 16)
        write(0..<10, to: slot)
        XCTAssertEqual(read(ring, from: 0).result, 10)
        write(10..<30, to: slot)

        let overrun = read(ring, from: 0)
        XCTAssertEqual(overrun.result, -1)
        XCTAssertEqual(overrun.oldest, 14)
        XCTAssertEqual(overrun.end, 30)
        XCTAssertEqual(read(ring, from: 13).result, -1)
        XCTAssertEqual(read(ring, from: 14).bytes, bytes(14..<30))
    }

    func testOffsetPastEndIsReportedAsOverrun() throws {
        let (slot, ring) = try makeSlot(capacity: 16)
        write(0..<4, to: slot)
        let ahead = read(ring, from: 9)
        XCTAssertEqual(ahead.result, -1)
        XCTAssertEqual(ahead.oldest, 0)
        XCTAssertEqual(ahead.end, 4)
    }

    func testDisabledRingIgnoresWrites() throws {
        let (slot, ring) = try makeSlot(capacity: 16, enabled: false)
        write(0..<8, to: slot)
        XCTAssertEqual(read(ring, from: 0).end, 0)

        programa_stream_ring_set_enabled(ring, true)
        write(0..<8, to: slot)
        programa_stream_ring_set_enabled(ring, false)
        write(8..<12, to: slot)
        let afterDisable = read(ring, from: 0)
        XCTAssertEqual(afterDisable.end, 8)
        XCTAssertEqual(afterDisable.bytes, bytes(0..<8))
    }

    func testEmptySlotIgnoresWritesAndInstallsOnce() throws {
        let slot = try XCTUnwrap(programa_stream_slot_create())
        slots.append(slot)
        write(0..<8, to: slot)
        XCTAssertNil(programa_stream_slot_ring(slot))

        let ring = try XCTUnwrap(programa_stream_ring_create(16))
        XCTAssertTrue(programa_stream_slot_install(slot, ring))
        XCTAssertEqual(programa_stream_slot_ring(slot), ring)

        let second = try XCTUnwrap(programa_stream_ring_create(16))
        XCTAssertFalse(programa_stream_slot_install(slot, second))
        XCTAssertEqual(programa_stream_slot_ring(slot), ring)
        programa_stream_ring_destroy(second)
    }

    func testSlotEndFollowsTheOutputWithoutARing() throws {
        let slot = try XCTUnwrap(programa_stream_slot_create())
        slots.append(slot)
        XCTAssertEqual(programa_stream_slot_end(slot), 0)
        write(100..<108, to: slot)
        XCTAssertEqual(programa_stream_slot_end(slot), 108)
    }

    func testGapStartsTheWindowAgainAndIsReportedToReadersBehindIt() throws {
        let (slot, ring) = try makeSlot(capacity: 16)
        write(0..<6, to: slot)
        write(9..<12, to: slot)

        // The six bytes from before the gap are still in memory, but serving them would leave
        // the reader at 6 with nothing to tell it that 6..<9 is missing.
        for offset: UInt64 in [0, 6, 8] {
            let behind = read(ring, from: offset)
            XCTAssertEqual(behind.result, -1, "offset \(offset)")
            XCTAssertEqual(behind.oldest, 9)
            XCTAssertEqual(behind.end, 12)
        }
        XCTAssertEqual(read(ring, from: 9).bytes, bytes(9..<12))

        // Once the ring wraps, the capacity bounds the window again.
        write(12..<40, to: slot)
        let wrapped = read(ring, from: 24)
        XCTAssertEqual(wrapped.bytes, bytes(24..<40))
        XCTAssertEqual(wrapped.oldest, 24)
    }

    func testFirstWriteCanStartAnywhere() throws {
        let (slot, ring) = try makeSlot(capacity: 16)
        write(1_000..<1_004, to: slot)
        XCTAssertEqual(read(ring, from: 0).result, -1)
        let first = read(ring, from: 1_000)
        XCTAssertEqual(first.bytes, bytes(1_000..<1_004))
        XCTAssertEqual(first.oldest, 1_000)
        XCTAssertEqual(first.end, 1_004)
    }

    func testOffsetThatGoesBackwardsClosesTheRing() throws {
        let (slot, ring) = try makeSlot(capacity: 16)
        write(0..<10, to: slot)
        write(4..<8, to: slot)
        write(10..<14, to: slot)
        for offset: UInt64 in [0, 4, 9, 10, 14] {
            XCTAssertEqual(read(ring, from: offset).result, -1, "offset \(offset)")
        }
    }

    /// Attach after output nobody journaled: the ring still ends where the last lifetime left it.
    func testJournalStartsAtTheOutputsEndAfterAGap() throws {
        let (slot, ring) = try makeSlot(capacity: 16)
        write(0..<6, to: slot)
        programa_stream_ring_set_enabled(ring, false)
        write(6..<20, to: slot)
        let start = programa_stream_slot_end(slot)
        XCTAssertEqual(start, 20)
        let journal = TerminalStreamJournal(ring: ring, epoch: UUID(), startOffset: start, owner: NSObject())
        programa_stream_ring_set_enabled(ring, true)

        XCTAssertEqual(journal.window().oldest, 20)
        XCTAssertEqual(journal.window().end, 20)
        XCTAssertEqual(journal.read(from: 20, max: 64), .caughtUp(end: 20))
        XCTAssertEqual(journal.read(from: 6, max: 64), .overrun(oldest: 20, end: 20))

        write(20..<24, to: slot)
        XCTAssertEqual(journal.read(from: 20, max: 64), .bytes(Data(bytes(20..<24)), next: 24))
        XCTAssertEqual(journal.read(from: 0, max: 64), .overrun(oldest: 20, end: 24))
    }

    /// A revived surface counts its replayed scrollback before the tap is registered, so its
    /// snapshot is ahead of a journal that has seen no output yet.
    func testJournalReaderAheadOfTheEndWaitsAndStillSeesGaps() throws {
        let (slot, ring) = try makeSlot(capacity: 16)
        let journal = TerminalStreamJournal(ring: ring, epoch: UUID(), startOffset: 0, owner: NSObject())
        XCTAssertEqual(journal.read(from: 50, max: 64), .caughtUp(end: 0))

        write(50..<54, to: slot)
        XCTAssertEqual(journal.read(from: 50, max: 64), .bytes(Data(bytes(50..<54)), next: 54))

        // This reader waits at 60, and the output continues past it.
        XCTAssertEqual(journal.read(from: 60, max: 64), .caughtUp(end: 54))
        write(62..<64, to: slot)
        XCTAssertEqual(journal.read(from: 60, max: 64), .overrun(oldest: 62, end: 64))
    }

    func testJournalReadsFromItsStartOffsetOnly() throws {
        let (slot, ring) = try makeSlot(capacity: 16)
        write(0..<6, to: slot)
        let owner = NSObject()
        let journal = TerminalStreamJournal(ring: ring, epoch: UUID(), startOffset: 6, owner: owner)
        XCTAssertEqual(journal.window().oldest, 6)
        XCTAssertEqual(journal.window().end, 6)
        XCTAssertEqual(journal.read(from: 6, max: 64), .caughtUp(end: 6))
        XCTAssertEqual(journal.read(from: 2, max: 64), .overrun(oldest: 6, end: 6))

        write(6..<10, to: slot)
        XCTAssertEqual(journal.read(from: 6, max: 64), .bytes(Data(bytes(6..<10)), next: 10))
        XCTAssertEqual(journal.read(from: 6, max: 3), .bytes(Data(bytes(6..<9)), next: 9))

        write(10..<40, to: slot)
        XCTAssertEqual(journal.read(from: 10, max: 64), .overrun(oldest: 24, end: 40))
    }

    /// One producer thread writes 64 MiB of a known pattern in uneven chunks, some larger than
    /// the ring, while this thread reads. Every byte the reader accepts must match the pattern at
    /// its absolute offset, and every byte it did not get must be accounted for by an overrun.
    func testConcurrentProducerAndReaderNeverAcceptWrongBytes() throws {
        let capacity = 1 << 16
        let total = 64 << 20
        let period = 251
        let maxChunk = capacity + 4096
        let pattern = (0..<(period + maxChunk)).map { UInt8(truncatingIfNeeded: ($0 % period) &* 37 &+ 11) }
        let (slot, ring) = try makeSlot(capacity: capacity)

        let producerDone = DispatchSemaphore(value: 0)
        let slotAddress = UInt(bitPattern: slot)
        let producer = Thread {
            let slot = UnsafeMutablePointer<programa_stream_slot>(bitPattern: slotAddress)
            var written = 0
            var step = 0
            pattern.withUnsafeBufferPointer { source in
                while written < total {
                    step += 1
                    // Mostly small chunks, like a PTY read; every 997th is larger than the ring.
                    let size = step % 997 == 0 ? maxChunk : 1 + (step &* 7919) % 8192
                    let count = Swift.min(size, total - written)
                    let start = source.baseAddress.map { $0 + written % period }
                    programa_stream_slot_write(slot, UInt64(written), start, count)
                    written += count
                }
            }
            producerDone.signal()
        }
        producer.start()

        var offset: UInt64 = 0
        var accepted: UInt64 = 0
        var lost: UInt64 = 0
        var overruns = 0
        var mismatches = 0
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        let deadline = Date().addingTimeInterval(60)
        while offset < UInt64(total) {
            guard Date() < deadline else {
                XCTFail("reader stalled at offset \(offset) of \(total)")
                break
            }
            var oldest: UInt64 = 0
            var end: UInt64 = 0
            let copied = buffer.withUnsafeMutableBufferPointer { out in
                programa_stream_ring_read(ring, offset, out.baseAddress, out.count, &oldest, &end)
            }
            if copied < 0 {
                XCTAssertGreaterThan(oldest, offset, "an overrun must move the reader forward")
                guard oldest > offset else { break }
                lost += oldest - offset
                offset = oldest
                overruns += 1
                continue
            }
            if copied == 0 {
                Thread.sleep(forTimeInterval: 0.0001)
                continue
            }
            let matches = buffer.withUnsafeBufferPointer { out in
                pattern.withUnsafeBufferPointer { expected in
                    memcmp(out.baseAddress, expected.baseAddress.map { $0 + Int(offset % UInt64(period)) }, copied) == 0
                }
            }
            if !matches { mismatches += 1 }
            accepted += UInt64(copied)
            offset += UInt64(copied)
        }
        guard producerDone.wait(timeout: .now() + 60) == .success else {
            // The producer may still be writing: leak the slot rather than free it under it.
            slots.removeAll { $0 == slot }
            XCTFail("producer did not finish")
            return
        }

        XCTAssertEqual(mismatches, 0, "the reader accepted bytes that do not match their offset")
        XCTAssertEqual(accepted + lost, UInt64(total), "every byte is either delivered or reported lost")
        XCTAssertGreaterThan(accepted, 0)
        XCTAssertEqual(read(ring, from: UInt64(total)).end, UInt64(total))
        // Overruns depend on scheduling; the count is informative, not asserted.
        print("TerminalStreamRingTests concurrent: accepted=\(accepted) lost=\(lost) overruns=\(overruns)")
    }
}
