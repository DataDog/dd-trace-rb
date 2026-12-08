#pragma once

#include <ruby.h>

#include "consumer.h"
#include "event.h"
#include "interned_events_queue.h"

// Deduped stack storage for the miteruby consumer
//
// None of this code is thread-safe, caller is expected to take care of that

// Byte offset of the first sample with this stack in interned_events_queue; zero is valid. Invalidated on drain or reset.
typedef struct {
  uint32_t offset;
} miteruby_stack_dedup_offset_t;

// Inline stack encoded as deltas between location IDs, starting from zero.
typedef struct __attribute__((packed)) {
  uint16_t frame_count;
  uint16_t ids_size;
  uint8_t ids[];
} miteruby_stored_stack_t;

// Interned sample: new stacks inline their IDs; repeats refer back via stack_offset.
// Embedding a stack that ends in a flexible array (ids[]) is a GNU extension.
// __extension__ suppresses the warning for this declaration so we can keep the IDs inline.
__extension__ typedef struct {
  miteruby_interned_event_header_t header;
  miteruby_thread_id_t thread_id;
  miteruby_stack_dedup_offset_t stack_offset;
  miteruby_stored_stack_t stack;
} miteruby_event_deduped_sample_t;

_Static_assert(sizeof(miteruby_stack_dedup_offset_t) == 4, "miteruby_stack_dedup_offset_t must be 4 bytes");
_Static_assert(offsetof(miteruby_stored_stack_t, ids) == 4, "miteruby_stored_stack_t IDs must start after a 4-byte prefix");
_Static_assert(offsetof(miteruby_event_deduped_sample_t, stack.ids) == 36, "miteruby_event_deduped_sample_t IDs must start after a 36-byte prefix");
_Static_assert(8 % _Alignof(miteruby_event_deduped_sample_t) == 0, "Queue offsets must preserve event alignment");
_Static_assert(sizeof(miteruby_event_deduped_sample_t) == 40, "miteruby_event_deduped_sample_t must be 40 bytes");

// Interned GVL period: a deduped sample with the period before its inline stack.
__extension__ typedef struct {
  miteruby_interned_event_header_t header;
  miteruby_thread_id_t thread_id;
  miteruby_stack_dedup_offset_t stack_offset;
  miteruby_gvl_period_t period;
  miteruby_stored_stack_t stack;
} miteruby_event_deduped_gvl_period_t;

_Static_assert(
  offsetof(miteruby_event_deduped_gvl_period_t, thread_id) == offsetof(miteruby_event_deduped_sample_t, thread_id) &&
    offsetof(miteruby_event_deduped_gvl_period_t, stack_offset) == offsetof(miteruby_event_deduped_sample_t, stack_offset),
  "GVL periods must share the deduped sample prefix"
);
_Static_assert(offsetof(miteruby_event_deduped_gvl_period_t, stack) == 56, "miteruby_event_deduped_gvl_period_t stack must start after a 56-byte prefix");

static inline miteruby_event_deduped_sample_t *miteruby_deduped_event_at(miteruby_interned_events_queue_t *queue, size_t offset) {
  return (miteruby_event_deduped_sample_t *)(queue->data + offset);
}

// Offset of the inline stack in an interned event of this kind (MITERUBY_KIND_STACK_SAMPLE or MITERUBY_KIND_GVL_PERIOD).
static inline size_t miteruby_deduped_stack_at(uint8_t kind) {
  return kind == MITERUBY_KIND_GVL_PERIOD ?
    offsetof(miteruby_event_deduped_gvl_period_t, stack) : offsetof(miteruby_event_deduped_sample_t, stack);
}

// When deduplicating stacks, we treat stacks with the same hash as identical.
//
// This allows us to save CPU and memory:
// * We store delta-encoded location IDs, saving memory.
// * Converting every incoming stack to those indexes requires O(frames) lookups in the CME/ISEQ and location maps.
//   Hash-only identity avoids those lookups for already-seen stacks; new stacks still need conversion.
//   Hashing itself remains O(frames).
//
// Rapidhash V3's collision study reports results close to the ideal 64-bit model:
// https://github.com/Nicoshev/rapidhash/tree/rapidhash_v3#collision-based-hash-quality-study
// Using that model, P(any collision) ~= n*(n-1)/(2*2^64), or about 1 in 3.69 billion for
// 100,000 distinct stacks between serializations. This is an estimate, not a measured bound for our stack inputs.
// (We use rapidhash and not verstable's wyhash here as it's expected to both be better performing and have fewer collisions)
//
// A collision assigns samples of the later stack to the first stack with that hash,
// including subsequent occurrences until serialization or reset.
//
// Design note: If we're worried about collisions, we can use more bits for hash (see for instance
// https://www.mckusick.com/bookrefs/zfs_dedup.html on how zfs uses sha256 to dedup on-disk storage)
typedef struct __attribute__((packed)) {
  uint64_t hash;
} miteruby_stack_hash_t;

typedef struct {
  uint16_t frame_count;
  uint8_t *ids;
  const uint8_t *end;
} miteruby_stack_t;

typedef struct {
  bool error_storage_full;

  // Valid only when error_storage_full is false; an offset of zero is a successful result.
  struct {
    miteruby_stack_dedup_offset_t stack_offset;
    bool reserved;
    // Empty for an existing stack. A reservation borrows worst-case storage until the next reservation or reset.
    miteruby_stack_t stack;
  } ok;
} miteruby_stack_dedup_result_t;

MITERUBY_INTERNAL void miteruby_stack_dedup_init(void);
MITERUBY_INTERNAL void miteruby_stack_dedup_reset(void);
MITERUBY_INTERNAL size_t miteruby_stack_dedup_size(void);

typedef struct {
  size_t map_entries;
} miteruby_stack_dedup_stats_t;

MITERUBY_INTERNAL miteruby_stack_dedup_stats_t miteruby_stack_dedup_stats(void);

// Returned views borrow storage until the queue is drained or reset; callers must not modify stored stacks.
MITERUBY_INTERNAL miteruby_stack_t miteruby_stack_dedup_get(miteruby_interned_events_queue_t *queue, miteruby_stack_dedup_offset_t stack_offset);
// Hashes the frames and the bytecode positions that follow them.
MITERUBY_INTERNAL miteruby_stack_hash_t miteruby_stack_hash_frames(const miteruby_function_t *frames, uint16_t frame_count);

static inline miteruby_stack_hash_t miteruby_stack_hash(const miteruby_event_stack_sample_t *event) {
  return miteruby_stack_hash_frames(event->frames, event->header.frame_count);
}

// Starts an interned event of `kind` at the queue position; see miteruby_deduped_stack_at.
MITERUBY_INTERNAL miteruby_stack_dedup_result_t miteruby_stack_dedup_get_or_reserve(
  uint8_t kind, uint16_t frame_count, miteruby_stack_hash_t stack_hash, miteruby_interned_events_queue_t *queue
);

// Hold the consumer mutex from reservation through filling and commit. Commit only the latest reservation, once.
// Failure leaves the map and storage position unchanged; abandoned reservations need no cleanup.
// ids_end is the cursor after writing all frame IDs, within the reservation.
// Commit sets the sample size; the caller advances its queue position only after the whole sample succeeds.
MITERUBY_INTERNAL bool miteruby_stack_dedup_commit(
  miteruby_interned_events_queue_t *queue, miteruby_stack_dedup_offset_t stack_offset, miteruby_stack_hash_t stack_hash, const uint8_t *ids_end
);
