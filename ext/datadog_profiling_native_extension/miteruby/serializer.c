#include "serializer.h"
#include "allocator.h"
#include "stack_dedup.h"
#include "compressed_deltas.h"
#include "pprof/pb_encode.h"
#include "pprof/pprof_fragments.pb.h"
#include "../datadog_ruby_common.h"
#include "../encoded_profile.h"
#include "../helpers.h"
#include "../libdatadog_helpers.h"
#include "../collectors_stack.h"
#include "../private_vm_api_access.h"
#include "../native_filenames.h"
#include "../ruby_helpers.h"
#include "../time_helpers.h"

#include <ruby/thread.h>
#include <string.h>
#include <stdio.h>

enum { COMPRESSION_LEVEL = 1 };

// This is more than enough to contain any individual fragment, and allows us to accumulate a bit before feeding
// to zstd, to avoid overhead here.
#define MAX_UNCOMPRESSED_BUFFER_BYTES KiB_AS_BYTES(256)
#define UNCOMPRESSED_BUFFER_FLUSH_AFTER_BYTES KiB_AS_BYTES(128)

// Matches profiling-backend's 10 MiB limit for compressed profiles (search "Limits in profile size" in the wiki).
#define MAX_COMPRESSED_BUFFER_BYTES MiB_AS_BYTES(10)

// This limit is arbitrary, yet set to large enough that even when representing paths
// with lots of complex unicode characters it should be ample space.
#define MAX_STRING_TABLE_ENTRY_BYTES 1000

typedef struct {
  int64_t cpu_time;
  uint32_t cpu_or_wall_samples;
  int64_t wall_time;
  uint32_t alloc_samples;
  uint32_t alloc_samples_unscaled;
  int64_t timeline_wall_time;
} miteruby_sample_values;

typedef struct {
  uint32_t thread_name_string_id;
  uint32_t thread_id_string_id;
  // Last preparation whose batch had samples for this thread; see batch_generation.
  uint64_t last_batch_generation;
  bool has_previous_sample;
  cpu_time_t cpu_time_at_previous_sample;
  long pending_gc_cpu;
  // CPU from before a GVL period, which the next stack sample reports: SUSPENDED always lands on a blocking call,
  // so reporting it on the period's stack would move CPU onto sleep, IO and other blocking calls.
  long pending_running_cpu;
  monotonic_time_t monotonic_time_at_previous_sample;
} serializer_thread_context;

static void *thread_contexts_alloc(size_t size) {
  if (size > MiB_AS_BYTES(16)) return NULL;
  return miteruby_allocator_alloc(size, "serializer_thread_contexts");
}

#define NAME verstable_serializer_thread_contexts_map
#define KEY_TY VALUE
#define VAL_TY serializer_thread_context
#define HASH_FN vt_hash_integer
#define CMPR_FN vt_cmpr_integer
#define MALLOC_FN thread_contexts_alloc
#define FREE_FN miteruby_allocator_free_sized
#include "hashtable/verstable.h"

enum fixed_strings {
  PPROF_STRING_EMPTY = 0,
  PPROF_STRING_CPU_TIME,
  PPROF_STRING_NANOSECONDS,
  PPROF_STRING_CPU_SAMPLES,
  PPROF_STRING_COUNT,
  PPROF_STRING_WALL_TIME,
  PPROF_STRING_ALLOC_SAMPLES,
  PPROF_STRING_ALLOC_SAMPLES_UNSCALED,
  PPROF_STRING_TIMELINE,
  PPROF_STRING_THREAD_ID,
  PPROF_STRING_THREAD_NAME,
  PPROF_STRING_STATE,
  PPROF_STRING_HAD_CPU,
  PPROF_STRING_MITERUBY,
  PPROF_STRING_END_TIMESTAMP_NS,
  PPROF_STRING_IN_NATIVE_CODE,
  PPROF_STRING_TRUNCATED_FRAMES,
  PPROF_STRING_MAIN_THREAD,
  PPROF_STRING_UNNAMED_NATIVE_THREAD,
  PPROF_STRING_UNNAMED_THREAD,
  PPROF_STRING_UNKNOWN,
  PPROF_STRING_WAITING_FOR_GVL,
  PPROF_STRING_SLEEPING,
  PPROF_STRING_WAITING,
  PPROF_STRING_BLOCKED,
  PPROF_STRING_NETWORK,
  PPROF_STRING_GC_ID,
  PPROF_STRING_GC_NAME,
  PPROF_STRING_EVENT,
  PPROF_STRING_GC_EVENT,
  PPROF_STRING_GC_CAUSE,
  PPROF_STRING_GC_TYPE,
  PPROF_STRING_GC_REASON,
  PPROF_STRING_GC_METADATA,
  PPROF_STRING_FIRST_DYNAMIC = PPROF_STRING_GC_METADATA + GC_PROFILE_STRING_COUNT,
};

static const char *const fixed_string_values[] = {
  [PPROF_STRING_GC_ID] = "GC",
  [PPROF_STRING_GC_NAME] = "Garbage Collection",
  [PPROF_STRING_EVENT] = "event",
  [PPROF_STRING_GC_EVENT] = "gc",
  [PPROF_STRING_GC_CAUSE] = "gc cause",
  [PPROF_STRING_GC_TYPE] = "gc type",
  [PPROF_STRING_GC_REASON] = "gc reason",
  [PPROF_STRING_EMPTY] = "",
  [PPROF_STRING_CPU_TIME] = "cpu-time",
  [PPROF_STRING_NANOSECONDS] = "nanoseconds",
  [PPROF_STRING_CPU_SAMPLES] = "cpu-samples",
  [PPROF_STRING_COUNT] = "count",
  [PPROF_STRING_WALL_TIME] = "wall-time",
  [PPROF_STRING_ALLOC_SAMPLES] = "alloc-samples",
  [PPROF_STRING_ALLOC_SAMPLES_UNSCALED] = "alloc-samples-unscaled",
  [PPROF_STRING_TIMELINE] = "timeline",
  [PPROF_STRING_THREAD_ID] = "thread id",
  [PPROF_STRING_THREAD_NAME] = "thread name",
  [PPROF_STRING_STATE] = "state",
  [PPROF_STRING_HAD_CPU] = "had cpu",
  [PPROF_STRING_MITERUBY] = "miteruby",
  [PPROF_STRING_END_TIMESTAMP_NS] = "end_timestamp_ns",
  [PPROF_STRING_IN_NATIVE_CODE] = "In native code",
  [PPROF_STRING_TRUNCATED_FRAMES] = "Truncated Frames",
  [PPROF_STRING_MAIN_THREAD] = "main",
  [PPROF_STRING_UNNAMED_NATIVE_THREAD] = "(Unnamed thread from native code)",
  [PPROF_STRING_UNNAMED_THREAD] = "(Unnamed thread)",
  [PPROF_STRING_UNKNOWN] = "unknown",
  [PPROF_STRING_WAITING_FOR_GVL] = "waiting for gvl",
  [PPROF_STRING_SLEEPING] = "sleeping",
  [PPROF_STRING_WAITING] = "waiting",
  [PPROF_STRING_BLOCKED] = "blocked",
  [PPROF_STRING_NETWORK] = "network",
};

static const uint32_t sample_state_string_ids[] = {
  [SAMPLE_STATE_UNKNOWN] = PPROF_STRING_UNKNOWN,
  [SAMPLE_STATE_SLEEPING] = PPROF_STRING_SLEEPING,
  [SAMPLE_STATE_WAITING] = PPROF_STRING_WAITING,
  [SAMPLE_STATE_BLOCKED] = PPROF_STRING_BLOCKED,
  [SAMPLE_STATE_NETWORK] = PPROF_STRING_NETWORK,
};

enum fixed_functions {
  PPROF_FUNCTION_NATIVE = 1,
  PPROF_FUNCTION_TRUNCATED,
  PPROF_FUNCTION_GC,
  PPROF_FUNCTION_FIRST_DYNAMIC,
};

static const miteruby_pprof_fragment_function_function_t fixed_function_values[] = {
  [PPROF_FUNCTION_GC] = {.id = PPROF_FUNCTION_GC, .filename = PPROF_STRING_GC_NAME},
  [PPROF_FUNCTION_NATIVE] = {.id = PPROF_FUNCTION_NATIVE, .name = PPROF_STRING_EMPTY, .filename = PPROF_STRING_IN_NATIVE_CODE},
  [PPROF_FUNCTION_TRUNCATED] = {.id = PPROF_FUNCTION_TRUNCATED, .name = PPROF_STRING_TRUNCATED_FRAMES, .filename = PPROF_STRING_EMPTY},
};

enum fixed_locations {
  PPROF_LOCATION_NATIVE = 1,
  PPROF_LOCATION_TRUNCATED,
  PPROF_LOCATION_GC,
  PPROF_LOCATION_FIRST_DYNAMIC,
};

static const miteruby_pprof_fragment_location_location_t fixed_location_values[] = {
  [PPROF_LOCATION_GC] = {.id = PPROF_LOCATION_GC, .has_line = true, .line = {.function_id = PPROF_FUNCTION_GC}},
  [PPROF_LOCATION_NATIVE] = {.id = PPROF_LOCATION_NATIVE, .has_line = true, .line = {.function_id = PPROF_FUNCTION_NATIVE}},
  [PPROF_LOCATION_TRUNCATED] = {.id = PPROF_LOCATION_TRUNCATED, .has_line = true, .line = {.function_id = PPROF_FUNCTION_TRUNCATED}},
};

static const miteruby_pprof_fragment_sample_type_value_type_t sample_types[] = {
  {.type = PPROF_STRING_CPU_TIME, .unit = PPROF_STRING_NANOSECONDS},
  {.type = PPROF_STRING_CPU_SAMPLES, .unit = PPROF_STRING_COUNT},
  {.type = PPROF_STRING_WALL_TIME, .unit = PPROF_STRING_NANOSECONDS},
  {.type = PPROF_STRING_ALLOC_SAMPLES, .unit = PPROF_STRING_COUNT},
  {.type = PPROF_STRING_ALLOC_SAMPLES_UNSCALED, .unit = PPROF_STRING_COUNT},
  {.type = PPROF_STRING_TIMELINE, .unit = PPROF_STRING_NANOSECONDS},
};

typedef enum {
  SERIALIZER_EMPTY = 0,
  SERIALIZER_PREPARE,
  SERIALIZER_NO_GVL,
  SERIALIZER_FINISHED,
} serializer_status;

// Serialization failures are show-stoppers; we do not need to recover the failed serialization.
// Leftover state is acceptable as long as it is reset for the next serialization and remains owned
// by the serializer so Ruby GC can clean it up when the instance is discarded. Failures must not leak memory.

typedef struct {
  // Storage and bookkeeping retained across serialization cycles.
  uint8_t *uncompressed_serialization_buffer; // Up to 256 KiB
  uint8_t *compressed_serialization_buffer; // Up to 10 MiB; replaced with an empty buffer after serialization
  void *compression_workspace; // From zstd setup, ~1.3 MiB
  verstable_serializer_thread_contexts_map thread_contexts;
  native_filenames_cache native_filenames_cache;

  serializer_status status; // Always updated/accessed using GVL, serves to ensure no clobbering across threads
  long start_time;
  // Incremented by each preparation, starting from 1, so contexts can tell whether the current batch has their thread.
  uint64_t batch_generation;

  // Per-profile state; interned_functions/locations/threads are released after preparation.
  miteruby_interned_events_queue_t *interned_events_queue;
  miteruby_interned_functions_array_t interned_functions;
  miteruby_interned_locations_array_t interned_locations;
  miteruby_interned_threads_array_t interned_threads;
  // Indexed by miteruby_thread_id_t. Filled once preparation stops changing thread_contexts, whose entries can move.
  serializer_thread_context **thread_contexts_by_id;
  // Indexed by location index: the sample_state of the location's function, computed with the GVL during preparation.
  uint8_t *location_states;
  size_t location_count;
  size_t function_count;
  uint32_t thread_count;
  ZSTD_CCtx *compression_context; // Backed by compression_workspace
  pb_ostream_t stream; // Backed by uncompressed_serialization_buffer

  // Result metadata retained after serialize_no_gvl until native_serialize consumes it.
  size_t compressed_serialization_size;
  long finish_time;
} miteruby_serializer_persistent_state_t;

typedef struct {
  miteruby_serializer_persistent_state_t *state;
  miteruby_serializer_exit_reason_t exit_reason;
} serialization_args;

static VALUE prepare_serialize_body(VALUE args);
static VALUE prepare_serialize_ensure(VALUE args);
static VALUE release_gvl_and_serialize(VALUE args);
static VALUE serialize_no_gvl_ensure(VALUE args);
static void *call_serialize_no_gvl(void *args);
static miteruby_serializer_exit_reason_t serialize_no_gvl(
  miteruby_serializer_persistent_state_t *state
);
static miteruby_serializer_exit_reason_t prepare_serialize_with_gvl(
  miteruby_serializer_persistent_state_t *state, const miteruby_interned_functions_array_t *interned_functions,
  const miteruby_interned_locations_array_t *interned_locations, const miteruby_interned_threads_array_t *interned_threads
);

#define RETURN_IF_ERROR(expression) do { \
  miteruby_serializer_exit_reason_t exit_reason_ = (expression); \
  if (exit_reason_ != MITERUBY_SERIALIZER_OK) return exit_reason_; \
} while (0)

static void serializer_mark(void *data) {
  miteruby_serializer_persistent_state_t *state = data;
  const miteruby_interned_functions_array_t *functions = &state->interned_functions;
  miteruby_mark_functions(functions->entries, functions->count);
  miteruby_mark_threads(&state->interned_threads);

  // Keep threads valid for is_thread_alive and prevent VALUE reuse from assigning old contexts to new threads.
  // Non-movable marking also keeps the map's VALUE keys stable during compaction.
  for (
    verstable_serializer_thread_contexts_map_itr entry = verstable_serializer_thread_contexts_map_first(&state->thread_contexts);
    !verstable_serializer_thread_contexts_map_is_end(entry);
    entry = verstable_serializer_thread_contexts_map_next(entry)
  ) {
    rb_gc_mark(entry.data->key);
  }
}

static void release_preparation_metadata(miteruby_serializer_persistent_state_t *state) {
  miteruby_allocator_free(state->interned_functions.entries);
  state->interned_functions = (miteruby_interned_functions_array_t) {0};
  miteruby_allocator_free(state->interned_locations.entries);
  state->interned_locations = (miteruby_interned_locations_array_t) {0};
  miteruby_allocator_free(state->interned_threads.entries);
  state->interned_threads = (miteruby_interned_threads_array_t) {0};
}

// Releases what serialize_no_gvl reads, which outlives the preparation metadata.
static void release_batch(miteruby_serializer_persistent_state_t *state) {
  miteruby_allocator_free(state->interned_events_queue);
  state->interned_events_queue = NULL;
  miteruby_allocator_free(state->thread_contexts_by_id);
  state->thread_contexts_by_id = NULL;
  miteruby_allocator_free(state->location_states);
  state->location_states = NULL;
  state->location_count = 0;
}

static void serializer_free(void *data) {
  miteruby_serializer_persistent_state_t *state = data;
  release_preparation_metadata(state);
  miteruby_allocator_free(state->uncompressed_serialization_buffer);
  miteruby_allocator_free(state->compressed_serialization_buffer);
  release_batch(state);
  miteruby_allocator_free(state->compression_workspace);
  verstable_serializer_thread_contexts_map_cleanup(&state->thread_contexts);
  native_filenames_cache_cleanup(&state->native_filenames_cache);
  ruby_xfree(state);
}

static size_t serializer_size(const void *data) {
  const miteruby_serializer_persistent_state_t *state = data;
  return state ? sizeof(miteruby_serializer_persistent_state_t) + miteruby_allocator_alloc_size(state->uncompressed_serialization_buffer) +
    miteruby_allocator_alloc_size(state->compressed_serialization_buffer) +
    miteruby_allocator_alloc_size(state->interned_events_queue) +
    miteruby_allocator_alloc_size(state->interned_functions.entries) +
    miteruby_allocator_alloc_size(state->interned_locations.entries) +
    miteruby_allocator_alloc_size(state->interned_threads.entries) +
    miteruby_allocator_alloc_size(state->thread_contexts_by_id) +
    miteruby_allocator_alloc_size(state->location_states) +
    miteruby_allocator_alloc_size(state->compression_workspace) +
    miteruby_allocator_alloc_size(state->thread_contexts.buckets) : 0;
}

static const rb_data_type_t serializer_type = {
  .wrap_struct_name = "Datadog::Profiling::Miteruby::Serializer",
  .function = {.dmark = serializer_mark, .dfree = serializer_free, .dsize = serializer_size},
  .flags = RUBY_TYPED_FREE_IMMEDIATELY,
};

static inline miteruby_serializer_persistent_state_t *get_state(VALUE serializer) {
  miteruby_serializer_persistent_state_t *state;
  TypedData_Get_Struct(serializer, miteruby_serializer_persistent_state_t, &serializer_type, state);
  return state;
}

MITERUBY_INTERNAL void miteruby_serializer_check_available(VALUE serializer) {
  serializer_status status = get_state(serializer)->status;
  if (status == SERIALIZER_PREPARE || status == SERIALIZER_NO_GVL)
    miteruby_serializer_raise_if_failed(MITERUBY_SERIALIZER_ALREADY_WORKING);
}

MITERUBY_INTERNAL void miteruby_serializer_raise_if_failed(miteruby_serializer_exit_reason_t reason) {
  #ifdef __clang__
    #pragma clang diagnostic push
    // A new serializer exit reason should get its own error message.
    #pragma clang diagnostic ignored "-Wswitch-default"
  #endif
  switch (reason) {
    case MITERUBY_SERIALIZER_OK: return;
    case MITERUBY_SERIALIZER_NOT_COMPLETED: rb_raise(rb_eRuntimeError, "Streaming profile serialization did not complete");
    case MITERUBY_SERIALIZER_ALREADY_WORKING: rb_raise(rb_eRuntimeError, "Streaming profile preparation is already in progress");
    case MITERUBY_SERIALIZER_COMPRESSED_BUFFER_FULL: rb_raise(rb_eRuntimeError, "Compressed streaming profile buffer is full");
    case MITERUBY_SERIALIZER_COMPRESSION_ERROR: rb_raise(rb_eRuntimeError, "Failed to compress streaming profile");
    case MITERUBY_SERIALIZER_COMPRESSION_CONTEXT_INIT_ERROR: rb_raise(rb_eRuntimeError, "Failed to initialize static zstd context");
    case MITERUBY_SERIALIZER_COMPRESSION_INIT_ERROR: rb_raise(rb_eRuntimeError, "Failed to initialize zstd stream");
    case MITERUBY_SERIALIZER_THREAD_CONTEXTS_FULL: rb_raise(rb_eRuntimeError, "Miteruby streaming thread contexts map is full");
    case MITERUBY_SERIALIZER_THREAD_CONTEXT_MISSING: rb_raise(rb_eRuntimeError, "Miteruby streaming sample has no prepared thread context");
    case MITERUBY_SERIALIZER_THREAD_CONTEXTS_BY_ID_ALLOCATION_ERROR: rb_raise(rb_eRuntimeError, "Failed to allocate miteruby.serializer_thread_contexts_by_id");
    case MITERUBY_SERIALIZER_LOCATION_STATES_ALLOCATION_ERROR: rb_raise(rb_eRuntimeError, "Failed to allocate miteruby.serializer_location_states");
    case MITERUBY_SERIALIZER_INVALID_COMPRESSED_STACK: rb_raise(rb_eRuntimeError, "Miteruby invalid compressed stack");
    case MITERUBY_SERIALIZER_STRING_TABLE_ENCODING_ERROR: rb_raise(rb_eRuntimeError, "Failed to encode streaming string table");
    case MITERUBY_SERIALIZER_LOCATION_ENCODING_ERROR: rb_raise(rb_eRuntimeError, "Failed to encode streaming location");
    case MITERUBY_SERIALIZER_SAMPLE_TYPE_ENCODING_ERROR: rb_raise(rb_eRuntimeError, "Failed to encode streaming sample type");
    case MITERUBY_SERIALIZER_FUNCTION_ENCODING_ERROR: rb_raise(rb_eRuntimeError, "Failed to encode streaming function");
    case MITERUBY_SERIALIZER_PROFILE_ENCODING_ERROR: rb_raise(rb_eRuntimeError, "Failed to encode streaming profile metadata");
    case MITERUBY_SERIALIZER_SAMPLE_SIZING_ERROR: rb_raise(rb_eRuntimeError, "Failed to size streaming sample");
    case MITERUBY_SERIALIZER_SAMPLE_ENCODING_ERROR: rb_raise(rb_eRuntimeError, "Failed to encode streaming sample");
  }
  #ifdef __clang__
    #pragma clang diagnostic pop
  #endif
  rb_raise(rb_eRuntimeError, "Unknown miteruby serializer exit reason: %u", (unsigned int) reason);
}

static miteruby_serializer_exit_reason_t initialize_compression(miteruby_serializer_persistent_state_t *state) {
  state->compression_context = ZSTD_initStaticCCtx(
    state->compression_workspace, miteruby_allocator_alloc_size(state->compression_workspace)
  );
  if (state->compression_context == NULL) return MITERUBY_SERIALIZER_COMPRESSION_CONTEXT_INIT_ERROR;
  size_t result = ZSTD_initCStream(state->compression_context, COMPRESSION_LEVEL);
  if (ZSTD_isError(result)) return MITERUBY_SERIALIZER_COMPRESSION_INIT_ERROR;
  return MITERUBY_SERIALIZER_OK;
}

static miteruby_serializer_exit_reason_t compress_buffer(miteruby_serializer_persistent_state_t *state, ZSTD_EndDirective end_op) {
  ZSTD_inBuffer input = {.src = state->uncompressed_serialization_buffer, .size = state->stream.bytes_written};
  ZSTD_outBuffer output = {
    .dst = state->compressed_serialization_buffer,
    .size = miteruby_allocator_alloc_size(state->compressed_serialization_buffer),
    .pos = state->compressed_serialization_size,
  };
  size_t result;
  do {
    if (output.pos == output.size) return MITERUBY_SERIALIZER_COMPRESSED_BUFFER_FULL;
    result = ZSTD_compressStream2(state->compression_context, &output, &input, end_op);
    state->compressed_serialization_size = output.pos;
    if (ZSTD_isError(result)) return MITERUBY_SERIALIZER_COMPRESSION_ERROR;
  } while (input.pos < input.size || (end_op == ZSTD_e_end && result != 0));
  return MITERUBY_SERIALIZER_OK;
}

static miteruby_serializer_exit_reason_t flush_buffer(miteruby_serializer_persistent_state_t *state) {
  RETURN_IF_ERROR(compress_buffer(state, ZSTD_e_continue));
  uint8_t *buffer = state->uncompressed_serialization_buffer;
  state->stream = pb_ostream_from_buffer(buffer, miteruby_allocator_alloc_size(buffer));
  return MITERUBY_SERIALIZER_OK;
}

static miteruby_serializer_exit_reason_t flush_if_needed(miteruby_serializer_persistent_state_t *state) {
  if (RB_LIKELY(state->stream.bytes_written <= UNCOMPRESSED_BUFFER_FLUSH_AFTER_BYTES)) return MITERUBY_SERIALIZER_OK;
  return flush_buffer(state);
}

static void reset_compressed_buffer(miteruby_serializer_persistent_state_t *state) {
  state->compressed_serialization_size = 0;
  uint8_t *buffer = miteruby_allocator_alloc(MAX_COMPRESSED_BUFFER_BYTES, "compressed_serialization_buffer");
  if (buffer == NULL) rb_raise(rb_eRuntimeError, "Failed to allocate miteruby.compressed_serialization_buffer");
  miteruby_allocator_free(state->compressed_serialization_buffer);
  state->compressed_serialization_buffer = buffer;
}

static VALUE serializer_new(VALUE klass) {
  miteruby_serializer_persistent_state_t *state;
  VALUE serializer = TypedData_Make_Struct(klass, miteruby_serializer_persistent_state_t, &serializer_type, state);
  verstable_serializer_thread_contexts_map_init(&state->thread_contexts);
  native_filenames_cache_init(&state->native_filenames_cache);

  state->uncompressed_serialization_buffer = miteruby_allocator_alloc(MAX_UNCOMPRESSED_BUFFER_BYTES, "uncompressed_serialization_buffer");
  if (state->uncompressed_serialization_buffer == NULL) {
    rb_raise(rb_eRuntimeError, "Failed to allocate miteruby.uncompressed_serialization_buffer");
  }

  reset_compressed_buffer(state);

  size_t workspace_size = ZSTD_estimateCStreamSize(COMPRESSION_LEVEL);
  if (ZSTD_isError(workspace_size)) rb_raise(rb_eRuntimeError, "Failed to size zstd workspace");
  state->compression_workspace = miteruby_allocator_alloc(workspace_size, "serializer_zstd");
  if (state->compression_workspace == NULL) rb_memerror();

  state->start_time = system_epoch_time_now_ns();
  state->finish_time = state->start_time;
  return serializer;
}

// Called without the GVL with allow_insert=false: all entries must already exist, and the map's structure and
// storage must remain unchanged during that phase. Per-thread sample values can still be updated.
static miteruby_serializer_exit_reason_t thread_context_for(
  verstable_serializer_thread_contexts_map *thread_contexts, VALUE thread, bool allow_insert,
  serializer_thread_context **context
) {
  verstable_serializer_thread_contexts_map_itr entry;
  if (allow_insert) {
    entry = verstable_serializer_thread_contexts_map_get_or_insert(
      thread_contexts, thread, (serializer_thread_context) {0}
    );
    if (verstable_serializer_thread_contexts_map_is_end(entry)) return MITERUBY_SERIALIZER_THREAD_CONTEXTS_FULL;
  } else {
    entry = verstable_serializer_thread_contexts_map_get(thread_contexts, thread);
    if (verstable_serializer_thread_contexts_map_is_end(entry)) return MITERUBY_SERIALIZER_THREAD_CONTEXT_MISSING;
  }
  *context = &entry.data->val;
  return MITERUBY_SERIALIZER_OK;
}

// Requires a previous sample.
static miteruby_sample_values values_since_previous_sample(
  serializer_thread_context *context, cpu_time_t cpu_time, monotonic_time_t monotonic_time
) {
  // Interned out of order: the export reported a GVL period of this thread before the consumer reached this event.
  if (monotonic_time < context->monotonic_time_at_previous_sample) return (miteruby_sample_values) {.cpu_or_wall_samples = 1};

  miteruby_sample_values values = {
    .wall_time = monotonic_time - context->monotonic_time_at_previous_sample,
    .cpu_or_wall_samples = 1,
  };
  if (cpu_time != INVALID_CPU_TIME) {
    values.cpu_time = context->cpu_time_at_previous_sample == INVALID_CPU_TIME ?
      0 : cpu_time - context->cpu_time_at_previous_sample;
    values.cpu_time -= long_min_of(context->pending_gc_cpu, long_max_of(0, values.cpu_time));
    context->pending_gc_cpu = 0;
    values.cpu_time += context->pending_running_cpu;
    context->pending_running_cpu = 0;
    context->cpu_time_at_previous_sample = cpu_time;
  }
  context->monotonic_time_at_previous_sample = monotonic_time;
  return values;
}

static miteruby_sample_values sample_values_for(
  serializer_thread_context *context, const miteruby_event_deduped_sample_t *event
) {
  cpu_time_t cpu_time = event->header.cpu_time;
  monotonic_time_t monotonic_time = event->header.timestamp;
  if (!context->has_previous_sample) {
    context->cpu_time_at_previous_sample = cpu_time;
    context->monotonic_time_at_previous_sample = monotonic_time;
    context->has_previous_sample = true;
    // Without a previous sample, duration is unknown; we've picked 1 ms as an approximation that avoids zero-duration events
    return (miteruby_sample_values) {
      .cpu_time = MILLIS_AS_NS(1),
      .wall_time = MILLIS_AS_NS(1),
      .cpu_or_wall_samples = 1,
    };
  }
  return values_since_previous_sample(context, cpu_time, monotonic_time);
}

// Fixed strings are followed by thread name/ID pairs in set order, then function name/filename
// pairs in CME/ISEQ array order. Every thread reserves two strings, including fallback names.
static uint32_t string_table_id_for(uint32_t function_index, uint32_t thread_count) {
  return PPROF_STRING_FIRST_DYNAMIC + thread_count * 2 + function_index * 2;
}

static uint64_t function_id_for(uint64_t function_index) {
  return PPROF_FUNCTION_FIRST_DYNAMIC + function_index;
}

static uint64_t location_id_for(uint64_t location_index) {
  return PPROF_LOCATION_FIRST_DYNAMIC + location_index;
}

static miteruby_serializer_exit_reason_t read_location_ids(miteruby_stack_t stack, uint64_t *location_ids) {
  const uint8_t *cursor = stack.ids;
  uint20_t previous_value = {0};
  for (uint16_t i = 0; i < stack.frame_count; i++) {
    miteruby_location_id_t location_id;

    if (!miteruby_compressed_deltas_read(previous_value, &location_id.value, &cursor, stack.end))
      return MITERUBY_SERIALIZER_INVALID_COMPRESSED_STACK;

    previous_value = location_id.value;
    // Interned stacks are root-first; pprof samples are leaf-first.
    location_ids[stack.frame_count - 1 - i] = location_id_for(location_id.value.value);
  }
  if (cursor != stack.end) return MITERUBY_SERIALIZER_INVALID_COMPRESSED_STACK;
  return MITERUBY_SERIALIZER_OK;
}

static miteruby_serializer_exit_reason_t emit_string_table_entry(pb_ostream_t *stream, const char *string, size_t length) {
  if (length > MAX_STRING_TABLE_ENTRY_BYTES) length = MAX_STRING_TABLE_ENTRY_BYTES;

  if (!pb_encode_tag(stream, PB_WT_STRING, MITERUBY_PPROF_FRAGMENT_STRING_TABLE_STRING_TABLE_TAG) ||
      !pb_encode_string(stream, (const pb_byte_t *) string, length))
    return MITERUBY_SERIALIZER_STRING_TABLE_ENCODING_ERROR;

  return MITERUBY_SERIALIZER_OK;
}

static miteruby_serializer_exit_reason_t emit_ruby_string_table_entry(pb_ostream_t *stream, VALUE string) {
  return emit_string_table_entry(stream, RSTRING_PTR(string), (size_t) RSTRING_LEN(string));
}

static miteruby_serializer_exit_reason_t emit_thread_name(pb_ostream_t *stream, VALUE thread) {
  VALUE name = thread_name_for(thread);
  if (name != Qnil) {
    return emit_ruby_string_table_entry(stream, name);
  }

  const char *fallback;
  char invoke_location[512];
  if (thread == rb_thread_main()) {
    fallback = fixed_string_values[PPROF_STRING_MAIN_THREAD];
  } else {
    uint32_t line;
    VALUE filename = invoke_location_for(thread, &line);
    if (filename == Qnil) {
      fallback = fixed_string_values[PPROF_STRING_UNNAMED_NATIVE_THREAD];
    } else {
      const char *path = StringValueCStr(filename);
      if (is_logging_gem_monkey_patch(path)) {
        fallback = fixed_string_values[PPROF_STRING_UNNAMED_THREAD];
      } else {
        snprintf(invoke_location, sizeof(invoke_location), "%s:%"PRIu32, path, line);
        fallback = invoke_location;
      }
    }
  }
  return emit_string_table_entry(stream, fallback, strlen(fallback));
}

static miteruby_serializer_exit_reason_t emit_thread_id(pb_ostream_t *stream, VALUE thread) {
  // We don't use native thread ids since for M:N Ruby they will go away
  char thread_id[21];
  snprintf(thread_id, sizeof(thread_id), "%llu", NUM2ULL(rb_obj_id(thread)));
  return emit_string_table_entry(stream, thread_id, strlen(thread_id));
}

// In-place equivalent of pb_encode_varint. Returns the next free byte.
// Writing directly into the caller's pre-sized buffer avoids per-varint stream checks
// and reduced export CPU in benchmarks with both GCC and Clang.
static uint8_t *encode_varint_inplace(uint8_t dest[static 10] DDTRACE_LIFETIMEBOUND, uint64_t value) {
  while (RB_UNLIKELY(value >= 0x80)) {
    *dest++ = (uint8_t) (value | 0x80);
    value >>= 7;
  }
  *dest++ = (uint8_t) value;
  return dest;
}

static uint8_t *encode_varint_field(uint8_t *dest DDTRACE_LIFETIMEBOUND, uint32_t tag, uint64_t value) {
  if (value == 0) return dest;
  dest = encode_varint_inplace(dest, ((uint64_t) tag << 3) | PB_WT_VARINT);
  return encode_varint_inplace(dest, value);
}

static uint8_t *encode_int64_field(uint8_t *dest DDTRACE_LIFETIMEBOUND, uint32_t tag, int64_t value) {
  return encode_varint_field(dest, tag, (uint64_t) value);
}

static miteruby_serializer_exit_reason_t emit_function_fragment(
  pb_ostream_t *stream, miteruby_pprof_fragment_function_function_t function
) {
  uint8_t bytes[MITERUBY_PPROF_FRAGMENT_FUNCTION_FUNCTION_SIZE];
  uint8_t *end = encode_varint_field(bytes, MITERUBY_PPROF_FRAGMENT_FUNCTION_FUNCTION_ID_TAG, function.id);
  end = encode_int64_field(end, MITERUBY_PPROF_FRAGMENT_FUNCTION_FUNCTION_NAME_TAG, function.name);
  end = encode_int64_field(end, MITERUBY_PPROF_FRAGMENT_FUNCTION_FUNCTION_FILENAME_TAG, function.filename);
  if (!pb_encode_tag(stream, PB_WT_STRING, MITERUBY_PPROF_FRAGMENT_FUNCTION_FUNCTION_TAG) ||
      !pb_encode_string(stream, bytes, (size_t) (end - bytes))) return MITERUBY_SERIALIZER_FUNCTION_ENCODING_ERROR;
  return MITERUBY_SERIALIZER_OK;
}

static miteruby_serializer_exit_reason_t emit_location_fragment(
  pb_ostream_t *stream, uint64_t location_id, uint64_t function_id, int64_t line
) {
  uint8_t line_bytes[MITERUBY_PPROF_FRAGMENT_LOCATION_LOCATION_LINE_SIZE];
  uint8_t *line_end = encode_varint_field(line_bytes, MITERUBY_PPROF_FRAGMENT_LOCATION_LOCATION_LINE_FUNCTION_ID_TAG, function_id);
  line_end = encode_int64_field(line_end, MITERUBY_PPROF_FRAGMENT_LOCATION_LOCATION_LINE_LINE_TAG, line);

  uint8_t location_bytes[MITERUBY_PPROF_FRAGMENT_LOCATION_LOCATION_SIZE];
  uint8_t *after_id = encode_varint_field(location_bytes, MITERUBY_PPROF_FRAGMENT_LOCATION_LOCATION_ID_TAG, location_id);
  size_t id_size = (size_t) (after_id - location_bytes);
  pb_ostream_t location = pb_ostream_from_buffer(after_id, sizeof(location_bytes) - id_size);
  if (!pb_encode_tag(&location, PB_WT_STRING, MITERUBY_PPROF_FRAGMENT_LOCATION_LOCATION_LINE_TAG) ||
      !pb_encode_string(&location, line_bytes, (size_t) (line_end - line_bytes)) ||
      !pb_encode_tag(stream, PB_WT_STRING, MITERUBY_PPROF_FRAGMENT_LOCATION_LOCATION_TAG) ||
      !pb_encode_string(stream, location_bytes, id_size + location.bytes_written)) return MITERUBY_SERIALIZER_LOCATION_ENCODING_ERROR;
  return MITERUBY_SERIALIZER_OK;
}

static bool __attribute__((flatten)) encode_values(pb_ostream_t *stream, uint32_t tag, const uint64_t *values, size_t count) {
  uint8_t bytes[10 * count + 1];
  uint8_t *next = bytes;
  for (size_t i = 0; i < count; i++) {
    next = encode_varint_inplace(next, values[i]);
  }
  return pb_encode_tag(stream, PB_WT_STRING, tag) && pb_encode_string(stream, bytes, (size_t) (next - bytes));
}

static bool encode_sample(
  pb_ostream_t *stream, const uint64_t *location_ids, size_t location_count, const uint64_t *values, size_t value_count,
  const miteruby_pprof_fragment_sample_sample_label_t *labels, size_t label_count
) {
  if (!encode_values(stream, MITERUBY_PPROF_FRAGMENT_SAMPLE_SAMPLE_LOCATION_ID_TAG, location_ids, location_count) ||
      !encode_values(stream, MITERUBY_PPROF_FRAGMENT_SAMPLE_SAMPLE_VALUE_TAG, values, value_count)) return false;
  for (size_t i = 0; i < label_count; i++) {
    const miteruby_pprof_fragment_sample_sample_label_t *label = &labels[i];
    uint8_t bytes[MITERUBY_PPROF_FRAGMENT_SAMPLE_SAMPLE_LABEL_SIZE];
    uint8_t *end = encode_int64_field(bytes, MITERUBY_PPROF_FRAGMENT_SAMPLE_SAMPLE_LABEL_KEY_TAG, label->key);
    end = encode_int64_field(end, MITERUBY_PPROF_FRAGMENT_SAMPLE_SAMPLE_LABEL_STR_TAG, label->str);
    end = encode_int64_field(end, MITERUBY_PPROF_FRAGMENT_SAMPLE_SAMPLE_LABEL_NUM_TAG, label->num);
    if (!pb_encode_tag(stream, PB_WT_STRING, MITERUBY_PPROF_FRAGMENT_SAMPLE_SAMPLE_LABEL_TAG) ||
        !pb_encode_string(stream, bytes, (size_t) (end - bytes))) return false;
  }
  return true;
}

static miteruby_serializer_exit_reason_t emit_sample_fragment(
  pb_ostream_t *stream, const uint64_t *location_ids, size_t location_count, miteruby_sample_values values,
  const miteruby_pprof_fragment_sample_sample_label_t *labels, size_t label_count
) {
  uint64_t pprof_values[] = {
    (uint64_t) values.cpu_time, values.cpu_or_wall_samples, (uint64_t) values.wall_time,
    values.alloc_samples, values.alloc_samples_unscaled, (uint64_t) values.timeline_wall_time,
  };
  size_t value_count = sizeof(pprof_values) / sizeof(pprof_values[0]);
  uint8_t bytes[10 * (location_count + value_count) + 2 * 11 + label_count * (2 + MITERUBY_PPROF_FRAGMENT_SAMPLE_SAMPLE_LABEL_SIZE)];
  pb_ostream_t body = pb_ostream_from_buffer(bytes, sizeof(bytes));
  if (!encode_sample(&body, location_ids, location_count, pprof_values, value_count, labels, label_count) ||
      !pb_encode_tag(stream, PB_WT_STRING, MITERUBY_PPROF_FRAGMENT_SAMPLE_SAMPLE_TAG) ||
      !pb_encode_string(stream, bytes, body.bytes_written))
    return MITERUBY_SERIALIZER_SAMPLE_ENCODING_ERROR;
  return MITERUBY_SERIALIZER_OK;
}

static miteruby_serializer_exit_reason_t emit_stack_sample(
  pb_ostream_t *stream, const uint64_t *location_ids, size_t location_count, miteruby_sample_values values,
  const serializer_thread_context *context, uint32_t state, int64_t end_timestamp
) {
  miteruby_pprof_fragment_sample_sample_label_t labels[] = {
    {.key = PPROF_STRING_THREAD_ID, .str = context->thread_id_string_id},
    {.key = PPROF_STRING_THREAD_NAME, .str = context->thread_name_string_id},
    {.key = PPROF_STRING_STATE, .str = state},
    {.key = PPROF_STRING_MITERUBY, .num = 1},
    {.key = PPROF_STRING_END_TIMESTAMP_NS, .num = end_timestamp},
  };
  return emit_sample_fragment(stream, location_ids, location_count, values, labels, sizeof(labels) / sizeof(labels[0]));
}

// The state for time a thread spent without the GVL, from its top frame; placeholders like truncated frames have none.
static uint32_t blocked_state_for(const miteruby_serializer_persistent_state_t *state, uint64_t top_location_id) {
  if (top_location_id < PPROF_LOCATION_FIRST_DYNAMIC) return PPROF_STRING_UNKNOWN;
  uint64_t index = top_location_id - PPROF_LOCATION_FIRST_DYNAMIC;
  return index < state->location_count ? sample_state_string_ids[state->location_states[index]] : PPROF_STRING_UNKNOWN;
}

// Splits the period into: running since the previous sample until SUSPENDED, without the GVL until READY, then
// waiting for the GVL. All use the period's stack. The running part's CPU goes to pending_running_cpu instead.
static miteruby_serializer_exit_reason_t emit_gvl_period(
  pb_ostream_t *stream, const uint64_t *location_ids, size_t location_count, serializer_thread_context *context,
  const miteruby_event_deduped_gvl_period_t *event, uint32_t blocked_state, monotonic_to_system_epoch_state *time_converter
) {
  const miteruby_gvl_period_t *period = &event->period;
  monotonic_time_t suspended_at = period->suspended_at;
  monotonic_time_t end = long_max_of(event->header.timestamp, suspended_at);
  monotonic_time_t wait_start = period->ready_at == 0 ? end : long_min_of(long_max_of(period->ready_at, suspended_at), end);
  // suspended_cpu_time includes CPU from earlier, shorter periods, which a stack sample since then already reported.
  cpu_time_t start_cpu = period->suspended_cpu_time;
  if (
    context->has_previous_sample && start_cpu != INVALID_CPU_TIME &&
    context->cpu_time_at_previous_sample != INVALID_CPU_TIME && context->cpu_time_at_previous_sample > start_cpu
  ) {
    start_cpu = context->cpu_time_at_previous_sample;
  }

  if (context->has_previous_sample && suspended_at > context->monotonic_time_at_previous_sample) {
    miteruby_sample_values running = values_since_previous_sample(context, start_cpu, period->suspended_at);
    context->pending_running_cpu += long_max_of(0, running.cpu_time);
    running.cpu_time = 0;
    RETURN_IF_ERROR(emit_stack_sample(
      stream, location_ids, location_count, running, context, PPROF_STRING_HAD_CPU, monotonic_to_system_epoch_ns(time_converter, suspended_at)
    ));
  }

  cpu_time_t end_cpu = event->header.cpu_time;
  miteruby_sample_values blocked = {
    .wall_time = wait_start - suspended_at,
    .cpu_time = start_cpu != INVALID_CPU_TIME && end_cpu > start_cpu ? end_cpu - start_cpu : 0,
    .cpu_or_wall_samples = 1,
  };
  if (blocked.wall_time > 0 || blocked.cpu_time > 0) {
    RETURN_IF_ERROR(emit_stack_sample(
      stream, location_ids, location_count, blocked, context, blocked_state, monotonic_to_system_epoch_ns(time_converter, wait_start)
    ));
  }

  if (end > wait_start) {
    miteruby_sample_values waiting = {.wall_time = end - wait_start, .cpu_or_wall_samples = 1};
    RETURN_IF_ERROR(emit_stack_sample(
      stream, location_ids, location_count, waiting, context, PPROF_STRING_WAITING_FOR_GVL, monotonic_to_system_epoch_ns(time_converter, end)
    ));
  }

  if (!context->has_previous_sample || event->header.cpu_time != INVALID_CPU_TIME) {
    context->cpu_time_at_previous_sample = event->header.cpu_time;
  }
  context->has_previous_sample = true;
  context->monotonic_time_at_previous_sample = end;
  return MITERUBY_SERIALIZER_OK;
}

typedef struct {
  miteruby_sample_values values;
  monotonic_time_t end;
  gc_profile_metadata metadata;
} gc_sample_batch;

static miteruby_serializer_exit_reason_t emit_gc_sample(pb_ostream_t *stream, const gc_sample_batch *batch, int64_t end_timestamp) {
  uint64_t location = PPROF_LOCATION_GC;
  miteruby_pprof_fragment_sample_sample_label_t labels[] = {
    {.key = PPROF_STRING_THREAD_ID, .str = PPROF_STRING_GC_ID},
    {.key = PPROF_STRING_THREAD_NAME, .str = PPROF_STRING_GC_NAME},
    {.key = PPROF_STRING_STATE, .str = PPROF_STRING_HAD_CPU},
    {.key = PPROF_STRING_MITERUBY, .num = 1},
    {.key = PPROF_STRING_END_TIMESTAMP_NS, .num = end_timestamp},
    {.key = PPROF_STRING_EVENT, .str = PPROF_STRING_GC_EVENT},
    {.key = PPROF_STRING_GC_CAUSE, .str = PPROF_STRING_GC_METADATA + batch->metadata.cause},
    {.key = PPROF_STRING_GC_TYPE, .str = PPROF_STRING_GC_METADATA + batch->metadata.type},
    {.key = PPROF_STRING_GC_REASON, .str = PPROF_STRING_GC_METADATA + batch->metadata.reason},
  };
  size_t count = sizeof(labels) / sizeof(labels[0]);
  if (batch->metadata.type == GC_PROFILE_MINOR) count--;
  return emit_sample_fragment(stream, &location, 1, batch->values, labels, count);
}

static void account_gc_step(serializer_thread_context *context, gc_sample_batch *batch, const miteruby_gc_step_t *step) {
  if (context->has_previous_sample && context->cpu_time_at_previous_sample != INVALID_CPU_TIME) {
    context->pending_gc_cpu += step->cpu_duration;
  }
  batch->values.cpu_time += step->cpu_duration;
  batch->values.wall_time += step->wall_duration;
  batch->values.timeline_wall_time = batch->values.wall_time;
  batch->values.cpu_or_wall_samples = 1;
  batch->metadata = step->metadata;
  batch->end = step->header.timestamp;
}

MITERUBY_INTERNAL miteruby_serializer_exit_reason_t serializer_step1_serialize_with_gvl_with_consumer_lock(
  VALUE serializer, miteruby_batch_storage_t *batch
) {
  miteruby_serializer_persistent_state_t *state = get_state(serializer);
  if (state->status == SERIALIZER_PREPARE || state->status == SERIALIZER_NO_GVL) return MITERUBY_SERIALIZER_ALREADY_WORKING;

  miteruby_allocator_free(state->interned_events_queue);
  state->interned_events_queue = batch->events_queue;
  state->interned_functions = batch->functions;
  state->interned_locations = batch->locations;
  state->interned_threads = batch->threads;
  *batch = (miteruby_batch_storage_t) {0};
  state->status = SERIALIZER_PREPARE;
  return MITERUBY_SERIALIZER_OK;
}

MITERUBY_INTERNAL miteruby_serializer_exit_reason_t serializer_step2_serialize_with_gvl_no_consumer_lock(VALUE serializer) {
  serialization_args args = {.state = get_state(serializer), .exit_reason = MITERUBY_SERIALIZER_NOT_COMPLETED};
  rb_ensure(prepare_serialize_body, (VALUE) &args, prepare_serialize_ensure, (VALUE) &args);
  return args.exit_reason;
}

static VALUE prepare_serialize_body(VALUE args_pointer) {
  serialization_args *args = (serialization_args *) args_pointer;
  miteruby_serializer_persistent_state_t *state = args->state;
  state->compressed_serialization_size = 0;
  state->stream = pb_ostream_from_buffer(
    state->uncompressed_serialization_buffer, miteruby_allocator_alloc_size(state->uncompressed_serialization_buffer)
  );
  args->exit_reason = prepare_serialize_with_gvl(state, &state->interned_functions, &state->interned_locations, &state->interned_threads);
  return Qnil;
}

static VALUE prepare_serialize_ensure(VALUE args_pointer) {
  serialization_args *args = (serialization_args *) args_pointer;
  miteruby_serializer_persistent_state_t *state = args->state;
  release_preparation_metadata(state);
  state->status = args->exit_reason == MITERUBY_SERIALIZER_OK ? SERIALIZER_NO_GVL : SERIALIZER_EMPTY;
  if (state->status == SERIALIZER_EMPTY) release_batch(state);
  return Qnil;
}

static miteruby_serializer_exit_reason_t prepare_serialize_with_gvl(
  miteruby_serializer_persistent_state_t *state, const miteruby_interned_functions_array_t *interned_functions,
  const miteruby_interned_locations_array_t *interned_locations, const miteruby_interned_threads_array_t *interned_threads
) {
  state->finish_time = system_epoch_time_now_ns();
  RETURN_IF_ERROR(initialize_compression(state));
  pb_ostream_t *stream = &state->stream;

  // Design note - Currently we need the GVL to:
  //
  // * Build thread contexts + emitting thread name/id
  // * Compute line numbers
  // * Emit function names && filenames
  //
  // Yet, if we wanted to fully release the GVL during serialization, we could cache all of those across multiple
  // serializations, and reuse their results. Thus, on every serialization, we'd just need to make sure our caches
  // have everything (possibly by checking ahead of time, again without GVL, and only requiring GVL during a brief period
  // to get whatever's new/missing).
  //
  // The trade-off of enabling such "no-GVL" serialization is increased memory usage: we'd be copying a lot of
  // strings that already live inside the Ruby heap.
  //
  // For now, we do something slightly simpler below: we make sure to serialize all the things that require GVL +
  // their prerequisite steps first; and then we release the GVL for the rest of the work.

  // 1. Emit FragmentStringTable: Fixed strings (Does not require GVL)
  for (size_t i = 0; i < sizeof(fixed_string_values) / sizeof(fixed_string_values[0]); i++) {
    const char *string = fixed_string_values[i];
    RETURN_IF_ERROR(emit_string_table_entry(stream, string, strlen(string)));
    RETURN_IF_ERROR(flush_if_needed(state));
  }

  for (size_t i = 0; i < GC_PROFILE_STRING_COUNT; i++) {
    RETURN_IF_ERROR(emit_string_table_entry(stream, gc_profile_strings[i].ptr, gc_profile_strings[i].len));
  }

  // 2. Emit FragmentStringTable: From profile data - threads (Requires GVL, depends: 1)
  uint32_t thread_string_id = PPROF_STRING_FIRST_DYNAMIC;
  uint64_t batch_generation = ++state->batch_generation;
  for (size_t i = 0; i < interned_threads->count; i++) {
    VALUE thread = interned_threads->entries[i];
    serializer_thread_context *context;
    RETURN_IF_ERROR(thread_context_for(&state->thread_contexts, thread, true, &context));
    context->last_batch_generation = batch_generation;
    context->thread_name_string_id = thread_string_id++;
    context->thread_id_string_id = thread_string_id++;
    // Upcall into Ruby: Thread metadata (name, id, etc)
    RETURN_IF_ERROR(emit_thread_name(stream, thread));
    RETURN_IF_ERROR(emit_thread_id(stream, thread));
    RETURN_IF_ERROR(flush_if_needed(state));
  }
  size_t thread_count = interned_threads->count;
  state->thread_count = thread_count > UINT32_MAX ? UINT32_MAX : (uint32_t) thread_count;

  for (
    verstable_serializer_thread_contexts_map_itr entry = verstable_serializer_thread_contexts_map_first(&state->thread_contexts);
    !verstable_serializer_thread_contexts_map_is_end(entry);
  ) {
    VALUE thread = entry.data->key;
    // Once a thread dies + we have no more samples for it, we can clear it up
    if (entry.data->val.last_batch_generation != batch_generation && !is_thread_alive(thread)) {
      entry = verstable_serializer_thread_contexts_map_erase_itr(&state->thread_contexts, entry);
    } else {
      entry = verstable_serializer_thread_contexts_map_next(entry);
    }
  }

  // thread_contexts doesn't change after this, so pointers into it stay valid until serialization finishes.
  miteruby_allocator_free(state->thread_contexts_by_id);
  state->thread_contexts_by_id = NULL;
  if (thread_count > 0) {
    state->thread_contexts_by_id = miteruby_allocator_alloc(thread_count * sizeof(serializer_thread_context *), "serializer_thread_contexts_by_id");
    if (state->thread_contexts_by_id == NULL) return MITERUBY_SERIALIZER_THREAD_CONTEXTS_BY_ID_ALLOCATION_ERROR;
    for (size_t i = 0; i < thread_count; i++) {
      RETURN_IF_ERROR(thread_context_for(&state->thread_contexts, interned_threads->entries[i], false, &state->thread_contexts_by_id[i]));
    }
  }

  // 3. Emit FragmentStringTable: From profile data - function names and filenames (Requires GVL, depends: 2)
  // TODO: Trim method name suffixes like stack collector
  char qualified_name[4096];
  for (size_t i = 0; i < interned_functions->count; i++) {
    miteruby_function_t function = interned_functions->entries[i];
    // Upcall into Ruby: Class names, method names, method metadata
    ssize_t written = ddtrace_location_label(function.cme, function.iseq, qualified_name, sizeof(qualified_name), true);
    if (written > 0) {
      RETURN_IF_ERROR(emit_string_table_entry(stream, qualified_name, (size_t) written));
    } else {
      VALUE name = ddtrace_location_base_label(function.cme, function.iseq, true);
      RETURN_IF_ERROR(name == Qfalse
        ? emit_string_table_entry(stream, "", 0)
        : emit_ruby_string_table_entry(stream, name));
    }
    RETURN_IF_ERROR(flush_if_needed(state));

    // Upcall into Ruby: Method metadata, filenames
    if (function.iseq != NULL) {
      VALUE filename = ddtrace_iseq_path(function.iseq);
      RETURN_IF_ERROR(emit_ruby_string_table_entry(stream, filename));
    } else {
      native_filename filename = native_filenames_lookup(&state->native_filenames_cache, ddtrace_cme_cfunc_func(function.cme));
      RETURN_IF_ERROR(emit_string_table_entry(stream, filename.path, strlen(filename.path)));
    }
    RETURN_IF_ERROR(flush_if_needed(state));
  }

  // 4. Emit FragmentLocation: Fixed placeholders (Does not require GVL)
  for (size_t i = 1; i < sizeof(fixed_location_values) / sizeof(fixed_location_values[0]); i++) {
    const miteruby_pprof_fragment_location_location_t *location = &fixed_location_values[i];
    RETURN_IF_ERROR(emit_location_fragment(stream, location->id, location->line.function_id, location->line.line));
    RETURN_IF_ERROR(flush_if_needed(state));
  }

  // 5. Emit FragmentLocation: From profile data (Requires GVL)
  miteruby_allocator_free(state->location_states);
  state->location_states = NULL;
  state->location_count = 0;
  if (interned_locations->count > 0) {
    state->location_states = miteruby_allocator_alloc(interned_locations->count, "serializer_location_states");
    if (state->location_states == NULL) return MITERUBY_SERIALIZER_LOCATION_STATES_ALLOCATION_ERROR;
    state->location_count = interned_locations->count;
  }
  for (size_t i = 0; i < interned_locations->count; i++) {
    miteruby_location_t location = interned_locations->entries[i];
    miteruby_function_t function = interned_functions->entries[location.function_id.value];
    const rb_iseq_t *iseq = function.iseq;
    state->location_states[i] = (uint8_t) sample_state_for_frame(iseq, iseq == NULL ? ddtrace_cme_cfunc_func(function.cme) : NULL);
    // Upcall into Ruby: safe_rb_iseq_line_no -> Calculate line number
    uint32_t line = location.bytecode_pos.value != UINT16_MAX ? safe_rb_iseq_line_no(iseq, location.bytecode_pos.value) : 0;
    RETURN_IF_ERROR(emit_location_fragment(stream, location_id_for(i), function_id_for(location.function_id.value), line));
    RETURN_IF_ERROR(flush_if_needed(state));
  }

  state->function_count = interned_functions->count;

  return MITERUBY_SERIALIZER_OK;
}

MITERUBY_INTERNAL miteruby_serializer_exit_reason_t serializer_step3_serialize_no_gvl_no_consumer_lock(VALUE serializer) {
  miteruby_serializer_persistent_state_t *state = get_state(serializer);
  serialization_args args = {.state = state, .exit_reason = MITERUBY_SERIALIZER_NOT_COMPLETED};

  rb_ensure(release_gvl_and_serialize, (VALUE) &args, serialize_no_gvl_ensure, (VALUE) &args);

  // Free and clear under the GVL so the size callback and fork cannot observe dangling pointers.
  release_batch(state);

  return args.exit_reason;
}

static VALUE serialize_no_gvl_ensure(VALUE args_pointer) {
  serialization_args *args = (serialization_args *) args_pointer;
  miteruby_serializer_persistent_state_t *state = args->state;

  // A completed profile remains usable even if Ruby raises an interruption while reacquiring the GVL.
  state->status = args->exit_reason == MITERUBY_SERIALIZER_OK ? SERIALIZER_FINISHED : SERIALIZER_EMPTY;

  return Qnil;
}

static VALUE release_gvl_and_serialize(VALUE args) {
  rb_thread_call_without_gvl(call_serialize_no_gvl, (void *) args, NULL, NULL);
  return Qnil;
}

static void *call_serialize_no_gvl(void *args_pointer) {
  serialization_args *args = args_pointer;
  args->exit_reason = serialize_no_gvl(args->state);
  return NULL;
}

static miteruby_serializer_exit_reason_t serialize_no_gvl(miteruby_serializer_persistent_state_t *state) {
  pb_ostream_t *stream = &state->stream;
  miteruby_interned_events_queue_t *interned_events_queue = state->interned_events_queue;
  // NULL when the consumer handed off before ever allocating a queue.
  size_t interned_events_pos = interned_events_queue != NULL ? interned_events_queue->pos : 0;
  size_t function_count = state->function_count;
  uint32_t thread_count = state->thread_count;
  long finish_time = state->finish_time;
  monotonic_to_system_epoch_state time_converter = MONOTONIC_TO_SYSTEM_EPOCH_INITIALIZER;

  // 6. Emit FragmentSampleType (Does not require GVL)
  for (size_t i = 0; i < sizeof(sample_types) / sizeof(sample_types[0]); i++) {
    miteruby_pprof_fragment_sample_type_t fragment = {.has_sample_type = true, .sample_type = sample_types[i]};
    if (!pb_encode(stream, MITERUBY_PPROF_FRAGMENT_SAMPLE_TYPE_FIELDS, &fragment))
      return MITERUBY_SERIALIZER_SAMPLE_TYPE_ENCODING_ERROR;
    RETURN_IF_ERROR(flush_if_needed(state));
  }

  // 7. Emit FragmentFunction: Fixed placeholders (Does not require GVL)
  for (size_t i = 1; i < sizeof(fixed_function_values) / sizeof(fixed_function_values[0]); i++) {
    RETURN_IF_ERROR(emit_function_fragment(stream, fixed_function_values[i]));
    RETURN_IF_ERROR(flush_if_needed(state));
  }

  // 8. Emit FragmentFunction: From profile data (Does not require GVL)
  for (uint32_t i = 0; i < function_count; i++) {
    uint32_t name_id = string_table_id_for(i, thread_count);
    miteruby_pprof_fragment_function_function_t function = {.id = function_id_for(i), .name = name_id, .filename = name_id + 1};
    RETURN_IF_ERROR(emit_function_fragment(stream, function));
    RETURN_IF_ERROR(flush_if_needed(state));
  }

  // 9. Emit FragmentProfile (Does not require GVL)
  int64_t duration = finish_time - state->start_time;
  miteruby_pprof_fragment_profile_t profile = {
    .time_nanos = state->start_time,
    .duration_nanos = duration > 0 ? duration : 0,
  };
  if (!pb_encode(stream, MITERUBY_PPROF_FRAGMENT_PROFILE_FIELDS, &profile))
    return MITERUBY_SERIALIZER_PROFILE_ENCODING_ERROR;
  RETURN_IF_ERROR(flush_if_needed(state));

  // 10. Emit FragmentSample (Does not require GVL, depends: 2)
  gc_sample_batch batch = {0};
  monotonic_time_t last_gc_end = 0;
  for (size_t pos = 0; pos < interned_events_pos;) {
    const miteruby_interned_event_header_t *header = (const miteruby_interned_event_header_t *)(interned_events_queue->data + pos);
    pos += header->size_bytes;
    if (header->kind == MITERUBY_KIND_GC_STEP) {
      const miteruby_gc_step_t *step = (const miteruby_gc_step_t *)header;
      if (step->thread_id.value >= thread_count) return MITERUBY_SERIALIZER_THREAD_CONTEXT_MISSING;
      serializer_thread_context *context = state->thread_contexts_by_id[step->thread_id.value];
      account_gc_step(context, &batch, step);
      if (batch.end - last_gc_end >= TIME_BETWEEN_GC_EVENTS_NS || step->metadata.major_finished) {
        RETURN_IF_ERROR(emit_gc_sample(stream, &batch, monotonic_to_system_epoch_ns(&time_converter, batch.end)));
        RETURN_IF_ERROR(flush_if_needed(state));
        last_gc_end = batch.end;
        batch = (gc_sample_batch) {0};
      }
      continue;
    }
    const miteruby_event_deduped_sample_t *event = (const miteruby_event_deduped_sample_t *)header;
    miteruby_stack_t stack = miteruby_stack_dedup_get(interned_events_queue, event->stack_offset);
    bool unavailable = stack.frame_count == 0;
    size_t location_count = unavailable ? 1 : stack.frame_count;
    uint64_t location_ids[location_count];
    if (unavailable) {
      location_ids[0] = PPROF_LOCATION_NATIVE;
    } else {
      RETURN_IF_ERROR(read_location_ids(stack, location_ids));
      if (event->header.stack_truncated) location_ids[0] = PPROF_LOCATION_TRUNCATED;
    }
    if (event->thread_id.value >= thread_count) return MITERUBY_SERIALIZER_THREAD_CONTEXT_MISSING;
    serializer_thread_context *context = state->thread_contexts_by_id[event->thread_id.value];
    if (header->kind == MITERUBY_KIND_GVL_PERIOD) {
      // The three segments fit in the space flush_if_needed leaves.
      RETURN_IF_ERROR(emit_gvl_period(
        stream, location_ids, location_count, context, (const miteruby_event_deduped_gvl_period_t *)header,
        blocked_state_for(state, location_ids[0]), &time_converter
      ));
    } else {
      miteruby_sample_values values = sample_values_for(context, event);
      int64_t end_timestamp = monotonic_to_system_epoch_ns(&time_converter, event->header.timestamp);
      // TODO: Port thread state categorization to miteruby once we support pure wall-time samples; see https://github.com/DataDog/dd-trace-rb/pull/new/ivoanjo/research-thread-state for how to do this with miteruby
      RETURN_IF_ERROR(emit_stack_sample(stream, location_ids, location_count, values, context, PPROF_STRING_HAD_CPU, end_timestamp));
    }
    RETURN_IF_ERROR(flush_if_needed(state));
  }
  if (batch.values.cpu_or_wall_samples) {
    RETURN_IF_ERROR(emit_gc_sample(stream, &batch, monotonic_to_system_epoch_ns(&time_converter, batch.end)));
  }
  return compress_buffer(state, ZSTD_e_end);
}

static VALUE native_serialize(DDTRACE_UNUSED VALUE klass, VALUE serializer) {
  miteruby_serializer_persistent_state_t *state = get_state(serializer);
  if (state->status != SERIALIZER_FINISHED) rb_raise(rb_eRuntimeError, "Streaming profile must be prepared before serialization");
  state->status = SERIALIZER_EMPTY;
  int64_t start_time = state->start_time;
  int64_t finish_time = state->finish_time;
  state->start_time = finish_time;
  ddog_Timespec profile_start = ddog_timespec_from_epoch_ns(start_time);
  ddog_Timespec profile_end = ddog_timespec_from_epoch_ns(finish_time);

  ddog_ByteSlice bytes = {.ptr = state->compressed_serialization_buffer, .len = state->compressed_serialization_size};
  ddog_prof_EncodedProfile_Result encoded = ddog_prof_EncodedProfile_from_bytes(bytes, profile_start, profile_end);
  if (encoded.tag == DDOG_PROF_ENCODED_PROFILE_RESULT_ERR_HANDLE_ENCODED_PROFILE) {
    raise_error(rb_eRuntimeError, "Failed to create encoded profile: %"PRIsVALUE, get_error_details_and_drop(&encoded.err));
  }
  VALUE profile = from_ddog_prof_EncodedProfile(encoded.ok);
  reset_compressed_buffer(state);
  VALUE start = rb_time_nano_new(profile_start.seconds, profile_start.nanoseconds);
  VALUE finish = rb_time_nano_new(profile_end.seconds, profile_end.nanoseconds);
  VALUE result = rb_ary_new_from_args(4, start, finish, profile, rb_hash_new());
  RB_GC_GUARD(serializer);
  return result;
}

static VALUE native_reset_after_fork(DDTRACE_UNUSED VALUE klass, VALUE serializer) {
  miteruby_serializer_persistent_state_t *state = get_state(serializer);
  state->status = SERIALIZER_EMPTY;
  release_preparation_metadata(state);
  verstable_serializer_thread_contexts_map_clear(&state->thread_contexts);
  release_batch(state);
  reset_compressed_buffer(state);
  state->start_time = system_epoch_time_now_ns();
  state->finish_time = state->start_time;
  return Qtrue;
}

static VALUE native_stats(DDTRACE_UNUSED VALUE klass, DDTRACE_UNUSED VALUE serializer) {
  return rb_hash_new();
}

void miteruby_serializer_init(VALUE profiling_module) {
  VALUE miteruby = rb_define_module_under(profiling_module, "Miteruby");
  VALUE klass = rb_define_class_under(miteruby, "Serializer", rb_cObject);
  rb_define_alloc_func(klass, serializer_new);
  rb_define_singleton_method(klass, "_native_serialize", native_serialize, 1);
  rb_define_singleton_method(klass, "_native_reset_after_fork", native_reset_after_fork, 1);
  rb_define_singleton_method(klass, "_native_stats", native_stats, 1);
}
