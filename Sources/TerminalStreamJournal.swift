import Foundation
import os

/// One lifetime of a surface's raw output journal (`terminal_stream_ring.h`), as a reader sees it.
///
/// `epoch` names the lifetime: a reader that resumes with another epoch gets a snapshot instead
/// (`TerminalStreamStart.decide`). `startOffset` is where the surface's output ended when this
/// lifetime began, so bytes the ring held from an earlier lifetime, before a gap while it was
/// disabled, are never served as if they joined the new ones.
///
/// Offsets are Ghostty's own count of the surface's output. A new Ghostty surface counts from 0
/// again, and it always comes with a new tap context, ring and epoch, so an offset is only ever
/// compared with offsets of the same count.
///
/// Reads are safe from any thread. The journal keeps `owner` (the object whose deinit frees the
/// ring) alive, so a read in flight never touches a freed ring.
final class TerminalStreamJournal: @unchecked Sendable {
    enum ReadResult: Equatable {
        /// `data` starts at the requested offset; `next` is the offset to read from next.
        case bytes(Data, next: UInt64)
        /// The reader is at the end of the journal, or past it: a snapshot also reflects output
        /// from before the tap was registered, which this journal has not heard of when nothing
        /// was printed since. Output that skips the reader's offset is an overrun once it arrives.
        case caughtUp(end: UInt64)
        /// The requested offset is no longer held (or never was); resume needs a snapshot.
        case overrun(oldest: UInt64, end: UInt64)
    }

    let epoch: UUID
    let startOffset: UInt64
    private let hasPrimary = OSAllocatedUnfairLock(initialState: true)
    private let ring: OpaquePointer
    private let owner: AnyObject

    init(ring: OpaquePointer, epoch: UUID, startOffset: UInt64, owner: AnyObject) {
        self.ring = ring
        self.epoch = epoch
        self.startOffset = startOffset
        self.owner = owner
    }

    /// Enables the ring installed in `slot` and starts a new lifetime at the output's end.
    static func begin(
        slot: UnsafeMutablePointer<programa_stream_slot>,
        ring: OpaquePointer,
        owner: AnyObject
    ) -> TerminalStreamJournal {
        // Enable before reading the end. A chunk that arrives in between is then in the ring or
        // before `startOffset`; the other order can lose it without a trace
        // (`terminal_stream_ring.h`, "Attach order").
        programa_stream_ring_set_enabled(ring, true)
        let start = programa_stream_slot_end(slot)
        return TerminalStreamJournal(ring: ring, epoch: UUID(), startOffset: start, owner: owner)
    }

    /// Whether the snapshot this epoch started from has the primary screen's contents. Leaving the alternate screen
    /// without them starts another epoch, so the answer holds for every offset a reader can resume from.
    var hasPrimaryScreen: Bool {
        get { hasPrimary.withLock { $0 } }
        set { hasPrimary.withLock { $0 = newValue } }
    }

    /// A new lifetime of the same ring, which stays enabled.
    func renewed(from offset: UInt64) -> TerminalStreamJournal {
        TerminalStreamJournal(ring: ring, epoch: UUID(), startOffset: offset, owner: owner)
    }

    func uses(_ ring: OpaquePointer) -> Bool {
        self.ring == ring
    }

    /// Stops journaling; the ring keeps its offsets and is freed only with its owner.
    func disable() {
        programa_stream_ring_set_enabled(ring, false)
    }

    /// The offsets this lifetime still holds: `oldest ... end`.
    func window() -> (oldest: UInt64, end: UInt64) {
        var oldest: UInt64 = 0
        var end: UInt64 = 0
        _ = programa_stream_ring_read(ring, 0, nil, 0, &oldest, &end)
        return clamped(oldest: oldest, end: end)
    }

    /// The ring can end before this lifetime starts: until the first write it ends where an earlier
    /// lifetime left it, and a chunk that raced the attach may still be on its way into the ring.
    private func clamped(oldest: UInt64, end: UInt64) -> (oldest: UInt64, end: UInt64) {
        (max(oldest, startOffset), max(end, startOffset))
    }

    func read(from offset: UInt64, max: Int) -> ReadResult {
        let available = window()
        if offset < available.oldest {
            return .overrun(oldest: available.oldest, end: available.end)
        }
        guard offset < available.end, max > 0 else {
            return .caughtUp(end: available.end)
        }

        // Size the buffer from this snapshot. The producer can wrap before the copy,
        // so the read below still decides whether these bytes belong to this offset.
        var oldest: UInt64 = 0
        var end: UInt64 = 0
        var data = Data(count: Int(Swift.min(UInt64(max), available.end - offset)))
        let copied = data.withUnsafeMutableBytes { buffer in
            programa_stream_ring_read(
                ring,
                offset,
                buffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                buffer.count,
                &oldest,
                &end
            )
        }
        let window = clamped(oldest: oldest, end: end)
        if offset < window.oldest {
            return .overrun(oldest: window.oldest, end: window.end)
        }
        // At or past the window's oldest offset, the ring only refuses offsets past its end.
        if copied <= 0 {
            return .caughtUp(end: window.end)
        }
        data.count = copied
        return .bytes(data, next: offset + UInt64(copied))
    }
}

/// How a stream starts for a phone's request: resume from its offset, or send a fresh snapshot.
enum TerminalStreamStart: Equatable {
    case resume(from: UInt64)
    case snapshot

    /// The Mac's side of the resume table. A hold is decided before this and is not an input.
    static func decide(
        resume: (epoch: UUID, offset: UInt64)?,
        epoch: UUID,
        oldest: UInt64,
        end: UInt64
    ) -> TerminalStreamStart {
        guard let resume, resume.epoch == epoch else { return .snapshot }
        guard oldest <= resume.offset, resume.offset <= end else { return .snapshot }
        return .resume(from: resume.offset)
    }
}
