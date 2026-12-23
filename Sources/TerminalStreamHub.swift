import Foundation
import os

/// Attaches raw-output journals to terminal surfaces (`terminal_stream_ring.h`).
///
/// With nothing attached, the tee pays one atomic load and one atomic store per chunk. `attach`
/// creates the surface's ring on first use, installs it in the tap context's slot and enables it.
/// The last holder's `detach` disables the ring and never frees it: the context frees it with the
/// slot, after the tee is cleared.
///
/// A journal gets a new epoch whenever its ring was disabled before the attach or the surface's
/// tap context changed (the revive path re-registers the tee with a new context), because output
/// in between was not journaled. `renewEpoch` starts one while the ring stays on.
@MainActor
final class TerminalStreamHub {
    nonisolated static let shared = TerminalStreamHub()

    /// Per watched surface. Reaches `programa_stream_slot_write` on every PTY chunk, so it stays
    /// a power of two and bounded.
    nonisolated static let ringCapacityBytes = 1 << 20

    private struct Attachment {
        var journal: TerminalStreamJournal
        var holders: Set<UUID>
    }

    /// Attached journals by surface. Written on the main actor; read from any thread by
    /// `journal(for:)`, so readers never hop to main.
    private nonisolated let attachments = OSAllocatedUnfairLock(initialState: [UUID: Attachment]())

    private nonisolated init() {}

    /// Returns nil when the surface does not exist or its tee is not registered yet (a hidden
    /// tab at restore registers it when first shown), or when the ring cannot be allocated.
    /// Journaling stays on until every `holder` has detached.
    func attach(surfaceID: UUID, holder: UUID) -> TerminalStreamJournal? {
        let liveSurfaces = TerminalSurfaceRegistry.shared.allSurfaces()
        pruneJournals(keeping: Set(liveSurfaces.map(\.id)))
        guard let context = liveSurfaces.first(where: { $0.id == surfaceID })?.outputStreamContext,
              let slot = context.streamSlot,
              let ring = installedRing(in: slot) else {
            return nil
        }
        if let current = journal(for: surfaceID), current.uses(ring) {
            attachments.withLock { _ = $0[surfaceID]?.holders.insert(holder) }
            return current
        }
        let journal = TerminalStreamJournal.begin(slot: slot, ring: ring, owner: context)
        // A journal on the surface's previous tap context is replaced; that context's tee is gone.
        attachments.withLock {
            $0.updateValue(Attachment(journal: journal, holders: [holder]), forKey: surfaceID)
        }?.journal.disable()
        return journal
    }

    func detach(surfaceID: UUID, holder: UUID) {
        let unheld = attachments.withLock { attachments -> TerminalStreamJournal? in
            guard attachments[surfaceID]?.holders.remove(holder) != nil,
                  attachments[surfaceID]?.holders.isEmpty == true else { return nil }
            return attachments.removeValue(forKey: surfaceID)?.journal
        }
        unheld?.disable()
    }

    /// Starts a new epoch at `offset`, or at the end of the output, so nobody resumes across this
    /// point. Readers of the journal's earlier epoch keep reading. Nil when nothing is attached or
    /// the journal no longer holds the output from `offset` on.
    @discardableResult
    func renewEpoch(surfaceID: UUID, from offset: UInt64? = nil) -> TerminalStreamJournal? {
        guard let current = journal(for: surfaceID) else { return nil }
        let window = current.window()
        guard offset.map({ $0 >= window.oldest }) ?? true else { return nil }
        let renewed = current.renewed(from: offset ?? window.end)
        attachments.withLock { $0[surfaceID]?.journal = renewed }
        return renewed
    }

    nonisolated func journal(for surfaceID: UUID) -> TerminalStreamJournal? {
        attachments.withLock { $0[surfaceID]?.journal }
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
        let closed = attachments.withLock { attachments in
            let closedIDs = attachments.keys.filter { !liveIDs.contains($0) }
            return closedIDs.compactMap { attachments.removeValue(forKey: $0)?.journal }
        }
        closed.forEach { $0.disable() }
    }
}
