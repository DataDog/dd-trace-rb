#pragma once

#include <ruby.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "../helpers.h"
#include "allocator.h"
#include "consumer.h"
#include "interned_events_queue.h"

typedef enum {
  MITERUBY_SERIALIZER_OK = 0,
  MITERUBY_SERIALIZER_NOT_COMPLETED,
  MITERUBY_SERIALIZER_ALREADY_WORKING,
  MITERUBY_SERIALIZER_COMPRESSED_BUFFER_FULL,
  MITERUBY_SERIALIZER_COMPRESSION_ERROR,
  MITERUBY_SERIALIZER_COMPRESSION_INIT_ERROR,
  MITERUBY_SERIALIZER_COMPRESSION_CONTEXT_INIT_ERROR,
  MITERUBY_SERIALIZER_THREAD_CONTEXTS_FULL,
  MITERUBY_SERIALIZER_THREAD_CONTEXT_MISSING,
  MITERUBY_SERIALIZER_THREAD_CONTEXTS_BY_ID_ALLOCATION_ERROR,
  MITERUBY_SERIALIZER_INVALID_COMPRESSED_STACK,
  MITERUBY_SERIALIZER_STRING_TABLE_ENCODING_ERROR,
  MITERUBY_SERIALIZER_LOCATION_ENCODING_ERROR,
  MITERUBY_SERIALIZER_SAMPLE_TYPE_ENCODING_ERROR,
  MITERUBY_SERIALIZER_FUNCTION_ENCODING_ERROR,
  MITERUBY_SERIALIZER_PROFILE_ENCODING_ERROR,
  MITERUBY_SERIALIZER_SAMPLE_SIZING_ERROR,
  MITERUBY_SERIALIZER_SAMPLE_ENCODING_ERROR,
} miteruby_serializer_exit_reason_t;

void miteruby_serializer_init(VALUE profiling_module);
MITERUBY_INTERNAL void miteruby_serializer_check_available(VALUE serializer);
// Requires the GVL and consumer mutex. On success, takes ownership of the queue and empties the metadata arguments.
// Does not allocate Ruby objects or invoke Ruby callbacks during the transfer.
MITERUBY_INTERNAL miteruby_serializer_exit_reason_t serializer_step1_serialize_with_gvl_with_consumer_lock(
  VALUE serializer, miteruby_interned_events_queue_t *interned_events_queue,
  miteruby_interned_functions_array_t *interned_functions, miteruby_interned_locations_array_t *interned_locations,
  miteruby_interned_threads_array_t *interned_threads
);
// Requires the GVL and an owned batch; the consumer mutex must be released.
MITERUBY_INTERNAL miteruby_serializer_exit_reason_t serializer_step2_serialize_with_gvl_no_consumer_lock(VALUE serializer);
// Called with the GVL after successful preparation and after releasing the consumer mutex.
MITERUBY_INTERNAL miteruby_serializer_exit_reason_t serializer_step3_serialize_no_gvl_no_consumer_lock(VALUE serializer);
MITERUBY_INTERNAL void miteruby_serializer_raise_if_failed(miteruby_serializer_exit_reason_t reason);
