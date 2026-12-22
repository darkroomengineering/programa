#include "terminal_stream_ring.h"

#include <stdlib.h>
#include <string.h>

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "64-bit atomics must be lock-free");
_Static_assert(ATOMIC_POINTER_LOCK_FREE == 2, "pointer atomics must be lock-free");

struct programa_stream_ring {
    /// Offset one past the last byte whose copy has finished. Readers trust
    /// bytes below it.
    _Atomic uint64_t end;
    /// Offset one past the last byte the producer has started to copy. Moves
    /// before the copy; readers use it to detect a lap after their own copy.
    _Atomic uint64_t claimed;
    _Atomic bool enabled;
    size_t capacity;
    size_t mask;
    uint8_t data[];
};

programa_stream_ring *programa_stream_ring_create(size_t capacity_pow2) {
    if (capacity_pow2 == 0 || (capacity_pow2 & (capacity_pow2 - 1)) != 0) return NULL;
    programa_stream_ring *ring = malloc(sizeof(programa_stream_ring) + capacity_pow2);
    if (ring == NULL) return NULL;
    atomic_init(&ring->end, 0);
    atomic_init(&ring->claimed, 0);
    atomic_init(&ring->enabled, false);
    ring->capacity = capacity_pow2;
    ring->mask = capacity_pow2 - 1;
    return ring;
}

void programa_stream_ring_destroy(programa_stream_ring *ring) {
    free(ring);
}

void programa_stream_ring_set_enabled(programa_stream_ring *ring, bool enabled) {
    atomic_store_explicit(&ring->enabled, enabled, memory_order_release);
}

void programa_stream_slot_write(programa_stream_slot *slot, const uint8_t *bytes, size_t len) {
    if (slot == NULL) return;
    programa_stream_ring *ring = atomic_load_explicit(&slot->ring, memory_order_acquire);
    if (ring == NULL || len == 0) return;
    if (!atomic_load_explicit(&ring->enabled, memory_order_relaxed)) return;

    // Single producer: `end` only ever changes here, so this load reads our own store.
    uint64_t start = atomic_load_explicit(&ring->end, memory_order_relaxed);
    uint64_t next = start + (uint64_t)len;

    // Publish the claim before touching the bytes. The release fence orders this store
    // before the copy below, so a reader that sees any new byte also sees the claim.
    atomic_store_explicit(&ring->claimed, next, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);

    // A chunk larger than the ring keeps only its tail; `end` still advances by the whole
    // chunk, so a reader behind it sees an overrun instead of a silent hole.
    const uint8_t *src = bytes;
    size_t count = len;
    uint64_t at = start;
    if (count > ring->capacity) {
        src += count - ring->capacity;
        at = next - ring->capacity;
        count = ring->capacity;
    }
    size_t pos = (size_t)(at & ring->mask);
    size_t first = ring->capacity - pos;
    if (first > count) first = count;
    memcpy(ring->data + pos, src, first);
    if (first < count) memcpy(ring->data, src + first, count - first);

    atomic_store_explicit(&ring->end, next, memory_order_release);
}

static inline uint64_t oldest_for_end(const programa_stream_ring *ring, uint64_t end) {
    return end > ring->capacity ? end - ring->capacity : 0;
}

ptrdiff_t programa_stream_ring_read(programa_stream_ring *ring, uint64_t offset,
                                    uint8_t *out, size_t max, uint64_t *oldest, uint64_t *end) {
    uint64_t current_end = atomic_load_explicit(&ring->end, memory_order_acquire);
    *end = current_end;
    *oldest = oldest_for_end(ring, current_end);
    if (offset < *oldest || offset > current_end) return -1;
    if (offset == current_end || max == 0) return 0;

    uint64_t available = current_end - offset;
    size_t count = available < (uint64_t)max ? (size_t)available : max;
    size_t pos = (size_t)(offset & ring->mask);
    size_t first = ring->capacity - pos;
    if (first > count) first = count;
    memcpy(out, ring->data + pos, first);
    if (first < count) memcpy(out + first, ring->data, count - first);

    // Order the copy before re-reading the claim. Bytes at `offset` are overwritten once
    // the producer claims past `offset + capacity`.
    atomic_thread_fence(memory_order_acquire);
    uint64_t claimed = atomic_load_explicit(&ring->claimed, memory_order_relaxed);
    if (claimed > offset + ring->capacity) {
        uint64_t latest_end = atomic_load_explicit(&ring->end, memory_order_acquire);
        uint64_t claimed_oldest = claimed > ring->capacity ? claimed - ring->capacity : 0;
        uint64_t end_oldest = oldest_for_end(ring, latest_end);
        *end = latest_end;
        *oldest = claimed_oldest > end_oldest ? claimed_oldest : end_oldest;
        if (*oldest > latest_end) *oldest = latest_end;
        return -1;
    }
    return (ptrdiff_t)count;
}

programa_stream_slot *programa_stream_slot_create(void) {
    programa_stream_slot *slot = malloc(sizeof(programa_stream_slot));
    if (slot == NULL) return NULL;
    atomic_init(&slot->ring, NULL);
    return slot;
}

void programa_stream_slot_destroy(programa_stream_slot *slot) {
    if (slot == NULL) return;
    programa_stream_ring_destroy(atomic_load_explicit(&slot->ring, memory_order_acquire));
    free(slot);
}

programa_stream_ring *programa_stream_slot_ring(programa_stream_slot *slot) {
    if (slot == NULL) return NULL;
    return atomic_load_explicit(&slot->ring, memory_order_acquire);
}

bool programa_stream_slot_install(programa_stream_slot *slot, programa_stream_ring *ring) {
    if (slot == NULL) return false;
    programa_stream_ring *expected = NULL;
    return atomic_compare_exchange_strong_explicit(
        &slot->ring, &expected, ring, memory_order_acq_rel, memory_order_acquire);
}
