#pragma once

#include <ruby.h>

#include "raw_events_queue.h"
#include "event.h"
#include "compressed_deltas.h"
#include "interned_events_queue.h"

typedef struct {
  uint16_t size_bytes;
  uint16_t frame_count;
  uint8_t stack_truncated : 1;
  uint8_t kind;
  monotonic_time_t timestamp;
  cpu_time_t cpu_time;
} miteruby_interned_event_header_t;

// Index of an interned (cme, iseq) pair in the consumer's function array.
typedef struct {
  uint16_t value;
} miteruby_function_id_t;

// Index of an interned (function ID, bytecode position) pair in the consumer's location array.
typedef struct {
  uint20_t value;
} miteruby_location_id_t;

// Index of an interned thread in the consumer's thread array.
typedef struct {
  uint16_t value;
} miteruby_thread_id_t;

typedef struct {
  miteruby_interned_event_header_t header;
  miteruby_thread_id_t thread_id;
  long wall_duration_ns;
  long cpu_duration_ns;
  gc_profile_metadata metadata;
} miteruby_gc_step_t;

_Static_assert(sizeof(miteruby_gc_step_t) % 8 == 0, "Interned GC events must preserve queue alignment");

typedef struct {
  VALUE *entries;
  size_t count;
  size_t capacity;
} miteruby_interned_threads_array_t;

typedef struct {
  miteruby_function_t *entries;
  size_t count;
  size_t capacity;
} miteruby_interned_functions_array_t;

typedef struct {
  miteruby_function_id_t function_id;
  miteruby_bytecode_pos_t bytecode_pos;
} miteruby_location_t;

typedef struct {
  miteruby_location_t *entries;
  size_t count;
  size_t capacity;
} miteruby_interned_locations_array_t;

// The buffers a batch is collected into: the consumer fills them, and a handoff moves them to the serializer.
typedef struct {
  miteruby_interned_events_queue_t *events_queue;
  miteruby_interned_functions_array_t functions;
  miteruby_interned_locations_array_t locations;
  miteruby_interned_threads_array_t threads;
} miteruby_batch_storage_t;

_Static_assert(sizeof(miteruby_interned_event_header_t) == 24, "miteruby_interned_event_header_t must be 24 bytes");
_Static_assert(sizeof(miteruby_function_id_t) == 2, "miteruby_function_id_t must be 2 bytes");
_Static_assert(sizeof(miteruby_location_id_t) == 4, "miteruby_location_id_t must be 4 bytes");
_Static_assert(sizeof(miteruby_location_t) == 4, "miteruby_location_t must be 4 bytes");
_Static_assert(sizeof(miteruby_thread_id_t) == 2, "miteruby_thread_id_t must be 2 bytes");

static inline void miteruby_mark_threads(const miteruby_interned_threads_array_t *threads) {
  if (threads->count > 0) rb_gc_mark_locations(threads->entries, threads->entries + threads->count);
}

miteruby_raw_events_queue_t *miteruby_consumer_init(void);
void miteruby_consumer_reset(void);

// Requires the main ractor's GVL; snapshots under the consumer mutex before allocating Ruby objects.
void miteruby_consumer_stats(VALUE stats_as_hash);

// Requires the main ractor's GVL on entry and exclusive consumer access throughout the loop.
// Reads and copies without the GVL; Ruby interruption exits the loop and unblocks SIGPROF.
// Storage exhaustion raises after reacquiring the GVL.
void miteruby_consumer_consume_loop(miteruby_raw_events_queue_t *raw_events_queue);

// Requires the main ractor's GVL, which it releases while waiting. Waits until the consume loop has interned every event
// published before this call, so a batch handed off next includes them. Gives up when no consume loop is running,
// or after a second.
void miteruby_consumer_drain(void);

// Requires the main ractor's GVL on entry; releases the consumer mutex before preparation and serialization.
void miteruby_consumer_prepare_serialize(VALUE serializer_instance);

// Requires the main ractor's GVL. Interns into the current batch, skipping the raw events queue, so the event can't
// miss a batch that's about to be handed off. Returns false when the event was dropped.
MITERUBY_INTERNAL bool miteruby_consumer_intern_event_now(const miteruby_event_header_t *event);
