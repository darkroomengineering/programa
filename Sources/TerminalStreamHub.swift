import Foundation
import os

/// Attaches raw-output journals to terminal surfaces (`terminal_stream_ring.h`).
///
/// With nothing attached, the tee pays one atomic load and one atomic store per chunk. `attach`
/// creates the surface's ring on first use, installs it in the tap context's slot and enables it.
/// `detach` disables the ring and never frees it: the context frees it with the slot, after the
/// tee is cleared.
///
/// A journal gets a new epoch whenever its ring was disabled before the attach or the surface's
/// tap context changed (the revive path re-registers the tee with a new context), because output
/// in between was not journaled.
@MainActor
final class TerminalStreamHub {
    nonisolated static let shared = TerminalStreamHub()

    /// Per watched surface. Reaches `programa_stream_slot_write` on every PTY chunk, so it stays
    /// a power of two and bounded.
    nonisolated static let ringCapacityBytes = 1 << 20

    /// Attached journals by surface. Written on the main actor; read from any thread by
    /// `journal(for:)`, so readers never hop to main.
    private nonisolated let journals = OSAllocatedUnfairLock(initialState: [UUID: TerminalStreamJournal]())

    private nonisolated init() {}

    /// Returns nil when the surface does not exist or its tee is not registered yet (a hidden
    /// tab at restore registers it when first shown), or when the ring cannot be allocated.
    func attach(surfaceID: UUID) -> TerminalStreamJournal? {
        let liveSurfaces = TerminalSurfaceRegistry.shared.allSurfaces()
        pruneJournals(keeping: Set(liveSurfaces.map(\.id)))
        guard let context = liveSurfaces.first(where: { $0.id == surfaceID })?.outputStreamContext,
              let slot = context.streamSlot,
              let ring = installedRing(in: slot) else {
            return nil
        }
        if let current = journal(for: surfaceID), current.uses(ring) {
            return current
        }
        // Read the end while the ring is still disabled: nothing is written until it is
        // enabled, so every byte this journal serves comes after `startOffset`.
        let start = programa_stream_slot_end(slot)
        let journal = TerminalStreamJournal(ring: ring, epoch: UUID(), startOffset: start, owner: context)
        programa_stream_ring_set_enabled(ring, true)
        // A journal on the surface's previous tap context is replaced; that context's tee is gone.
        journals.withLock { $0.updateValue(journal, forKey: surfaceID) }?.disable()
        return journal
    }

    func detach(surfaceID: UUID) {
        guard let journal = journals.withLock({ $0.removeValue(forKey: surfaceID) }) else { return }
        journal.disable()
    }

    nonisolated func journal(for surfaceID: UUID) -> TerminalStreamJournal? {
        journals.withLock { $0[surfaceID] }
    }

    private func installedRing(in slot: UnsafeMutablePointer<programa_stream_slot>) -> OpaquePointer? {
        if let ring = programa_stream_slot_ring(slot) { return ring }
        guard let ring = programa_stream_ring_create(Self.ringCapacityBytes) else { return nil }
        if programa_stream_slot_install(slot, ring) { return ring }
        // Only the main actor installs, so this is unreachable; keep the slot's ring if it is not.
        programa_stream_ring_destroy(ring)
        return programa_stream_slot_ring(slot)
    }

    /// Drops journals of closed surfaces, so their tap contexts (and rings) can be freed.
    private func pruneJournals(keeping liveIDs: Set<UUID>) {
        let closed = journals.withLock { journals in
            let closedIDs = journals.keys.filter { !liveIDs.contains($0) }
            return closedIDs.compactMap { journals.removeValue(forKey: $0) }
        }
        closed.forEach { $0.disable() }
    }
}
