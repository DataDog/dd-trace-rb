#pragma once

#include <ruby.h>

#include "allocator.h"
#include "raw_events_queue.h"
#include "event.h"
#include "compressed_deltas.h"

// Index of an interned (cme, iseq) pair in the consumer's function array.
typedef struct {
  uint16_t value;
} miteruby_function_id_t;

// Index of an interned (function ID, bytecode position) pair in the consumer's location array.
typedef struct {
  uint20_t value;
} miteruby_location_id_t;

typedef struct {
  miteruby_allocator_alloc_t entries;
  size_t count;
} miteruby_mark_function_array_t;

static inline miteruby_function_t *function_entries(const miteruby_mark_function_array_t *array) {
  return array->entries.ptr;
}

typedef struct {
  miteruby_function_id_t function_id;
  miteruby_bytecode_pos_t bytecode_pos;
} miteruby_location_t;

typedef struct {
  miteruby_allocator_alloc_t entries;
  size_t count;
} miteruby_location_array_t;

static inline miteruby_location_t *location_entries(const miteruby_location_array_t *array) {
  return array->entries.ptr;
}

_Static_assert(sizeof(miteruby_function_id_t) == 2, "miteruby_function_id_t must be 2 bytes");
_Static_assert(sizeof(miteruby_location_id_t) == 4, "miteruby_location_id_t must be 4 bytes");
_Static_assert(sizeof(miteruby_location_t) == 4, "miteruby_location_t must be 4 bytes");

miteruby_raw_events_queue_t *miteruby_consumer_init(void);
void miteruby_consumer_reset(void);

// Requires the main ractor's GVL; snapshots under the consumer mutex before allocating Ruby objects.
void miteruby_consumer_stats(VALUE stats_as_hash);

// Requires the main ractor's GVL on entry and exclusive consumer access throughout the loop.
// Reads and copies without the GVL; Ruby interruption exits the loop and unblocks SIGPROF.
// Storage exhaustion raises after reacquiring the GVL.
void miteruby_consumer_consume_loop(miteruby_raw_events_queue_t *raw_events_queue);

// Requires the main ractor's GVL on entry; releases the consumer mutex before preparation and serialization.
void miteruby_consumer_prepare_serialize(VALUE serializer_instance);
