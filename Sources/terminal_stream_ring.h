#ifndef terminal_stream_ring_h
#define terminal_stream_ring_h

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// Journal of raw terminal output for one surface, addressed by absolute byte
/// offsets (`Sources/TerminalStreamJournal.swift` wraps it for Swift).
///
/// One producer, any number of readers, no locks:
/// - The producer is the PTY tee on Ghostty's io-reader thread
///   (`sessionWALPTYTeeCallback` in `Sources/SessionWALStore.swift`). It
///   writes through a `programa_stream_slot`, which holds no ring until the
///   first attach, so the unattached cost is one atomic load.
/// - The end offset counts every byte ever written, including the head of a
///   chunk larger than the ring that never fit. A gap is therefore always
///   visible as an overrun, never silent.
/// - Readers copy by offset, then re-check how far the producer has claimed.
///   If the producer lapped the copied region during the copy, the read
///   reports an overrun and the copied bytes are discarded.
///
/// The reader's copy races the producer's memcpy by design; the race is
/// detected after the fact (seqlock style: the producer publishes its claim
/// before copying, and the reader checks the claim after copying, with
/// fences on both sides). A thread sanitizer run flags that copy; it is
/// expected and not a bug.
///
/// Lifetime: a ring is installed in a slot once and freed only with the slot
/// (`programa_stream_slot_destroy`), after the tee that writes through the
/// slot has been cleared. Detach clears `enabled`; it never frees, so a write
/// in flight on the reader thread can never touch freed memory.

typedef struct programa_stream_ring programa_stream_ring;
typedef struct { _Atomic(programa_stream_ring *) ring; } programa_stream_slot;

/// Returns NULL when `capacity_pow2` is not a power of two or allocation fails.
/// The ring starts disabled.
programa_stream_ring *programa_stream_ring_create(size_t capacity_pow2);
void programa_stream_ring_destroy(programa_stream_ring *ring);
void programa_stream_ring_set_enabled(programa_stream_ring *ring, bool enabled);

/// Reader thread only. A NULL slot (its allocation failed) is ignored.
/// Wait-free: one atomic load; with a ring attached and
/// enabled, a bounded memcpy, an atomic store of the claimed end before the
/// copy and an atomic store of the new end after it.
void programa_stream_slot_write(programa_stream_slot *slot, const uint8_t *bytes, size_t len);

/// Any thread. Returns bytes copied, 0 when caught up (or `max` is 0), -1 on
/// overrun (`offset` is before the oldest byte still held, past the end, or
/// was lapped during the copy). Always fills `*oldest` and `*end`.
ptrdiff_t programa_stream_ring_read(programa_stream_ring *ring, uint64_t offset,
                                    uint8_t *out, size_t max, uint64_t *oldest, uint64_t *end);

/// Slot lifetime. `create` returns an empty slot (NULL on allocation failure);
/// `destroy` frees the slot and any ring installed in it. Call `destroy` only
/// after the tee writing through the slot has been cleared.
programa_stream_slot *programa_stream_slot_create(void);
void programa_stream_slot_destroy(programa_stream_slot *slot);

/// The ring installed in `slot`, or NULL. Any thread.
programa_stream_ring *programa_stream_slot_ring(programa_stream_slot *slot);

/// Installs `ring` in an empty slot and returns true; returns false and
/// installs nothing when the slot already holds a ring. The slot owns the
/// installed ring from then on.
bool programa_stream_slot_install(programa_stream_slot *slot, programa_stream_ring *ring);

#endif /* terminal_stream_ring_h */
