import Foundation

/// One lifetime of a surface's raw output journal (`terminal_stream_ring.h`), as a reader sees it.
///
/// `epoch` names the lifetime: a reader that resumes with another epoch gets a snapshot instead
/// (`TerminalStreamStart.decide`). `startOffset` is the ring's end when this lifetime began, so
/// bytes the ring held from an earlier lifetime, before a gap while it was disabled, are never
/// served as if they joined the new ones.
///
/// Reads are safe from any thread. The journal keeps `owner` (the object whose deinit frees the
/// ring) alive, so a read in flight never touches a freed ring.
final class TerminalStreamJournal: @unchecked Sendable {
    enum ReadResult: Equatable {
        /// `data` starts at the requested offset; `next` is the offset to read from next.
        case bytes(Data, next: UInt64)
        /// The reader is at the end of the journal.
        case caughtUp(end: UInt64)
        /// The requested offset is no longer held (or never was); resume needs a snapshot.
        case overrun(oldest: UInt64, end: UInt64)
    }

    let epoch: UUID
    let startOffset: UInt64
    private let ring: OpaquePointer
    private let owner: AnyObject

    init(ring: OpaquePointer, epoch: UUID, startOffset: UInt64, owner: AnyObject) {
        self.ring = ring
        self.epoch = epoch
        self.startOffset = startOffset
        self.owner = owner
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
        let window = Self.ringWindow(ring)
        return (max(window.oldest, startOffset), window.end)
    }

    /// The ring's own window, across every lifetime it has had.
    static func ringWindow(_ ring: OpaquePointer) -> (oldest: UInt64, end: UInt64) {
        var oldest: UInt64 = 0
        var end: UInt64 = 0
        _ = programa_stream_ring_read(ring, 0, nil, 0, &oldest, &end)
        return (oldest, end)
    }

    func read(from offset: UInt64, max: Int) -> ReadResult {
        var oldest: UInt64 = 0
        var end: UInt64 = 0
        var data = Data(count: Swift.max(max, 0))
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
        let windowOldest = Swift.max(oldest, startOffset)
        if copied < 0 || offset < windowOldest {
            return .overrun(oldest: Swift.min(windowOldest, end), end: end)
        }
        if copied == 0 {
            return .caughtUp(end: end)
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
