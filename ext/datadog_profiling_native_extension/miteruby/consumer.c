#include <ruby.h>

#include "allocator.h"
#include "raw_events_queue_marking.h"
#include "consumer.h"
#include "serializer.h"
#include "stack_dedup.h"
#include "compressed_deltas.h"

#include "../datadog_ruby_common.h"
#include "../helpers.h"
#include "../ruby_helpers.h"
#include "../setup_signal_handler.h"

#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <ruby/thread.h>

// All 65,535 array entries fit in 131,072 set buckets; 2-byte IDs plus metadata need just over 512 KiB.
#define INTERNED_FUNCTIONS_INDEX_MAX_SIZE MiB_AS_BYTES(1)
#define INTERNED_FUNCTIONS_ARRAY_CAPACITY UINT16_MAX // ~1 MiB total
// All 1,048,575 array entries fit in 2,097,152 set buckets; 4-byte IDs plus metadata need just over 12 MiB.
#define INTERNED_LOCATIONS_INDEX_MAX_SIZE MiB_AS_BYTES(13)
#define INTERNED_LOCATIONS_ARRAY_CAPACITY UINT20_MAX // ~4 MiB total
// All 8,192 array entries fit in 16,384 set buckets; 2-byte IDs plus metadata need just over 64 KiB.
#define INTERNED_THREADS_INDEX_MAX_SIZE KiB_AS_BYTES(100)
#define INTERNED_THREADS_ARRAY_CAPACITY 8192 // 64 KiB total

static uint64_t function_hash(miteruby_function_t function);
static bool function_equal(miteruby_function_t left, miteruby_function_t right);
static uint64_t location_hash(miteruby_location_t location);
static bool location_equal(miteruby_location_t left, miteruby_location_t right);
static uint64_t thread_hash(VALUE thread);
static bool thread_equal(VALUE left, VALUE right);

#define INTERNING_SET_NAME interned_functions_set
#define INTERNING_SET_ELEMENT_TY miteruby_function_t
#define INTERNING_SET_ARRAY_TY miteruby_interned_functions_array_t
#define INTERNING_SET_ID_TY miteruby_function_id_t
#define INTERNING_SET_ID_FROM_INDEX(index) ((miteruby_function_id_t) {.value = (uint16_t) (index)})
#define INTERNING_SET_ID_TO_INDEX(id) ((id).value)
#define INTERNING_SET_HASH_FN function_hash
#define INTERNING_SET_CMPR_FN function_equal
#define INTERNING_SET_INDEX_MAX_SIZE INTERNED_FUNCTIONS_INDEX_MAX_SIZE
#define INTERNING_SET_INDEX_ALLOC_NAME "interned_functions.index"
#include "interning_set.h"

#define INTERNING_SET_NAME interned_locations_set
#define INTERNING_SET_ELEMENT_TY miteruby_location_t
#define INTERNING_SET_ARRAY_TY miteruby_interned_locations_array_t
#define INTERNING_SET_ID_TY miteruby_location_id_t
#define INTERNING_SET_ID_FROM_INDEX(index) ((miteruby_location_id_t) {.value = {.value = (unsigned int) (index)}})
#define INTERNING_SET_ID_TO_INDEX(id) ((id).value.value)
#define INTERNING_SET_HASH_FN location_hash
#define INTERNING_SET_CMPR_FN location_equal
#define INTERNING_SET_INDEX_MAX_SIZE INTERNED_LOCATIONS_INDEX_MAX_SIZE
#define INTERNING_SET_INDEX_ALLOC_NAME "interned_locations.index"
#include "interning_set.h"

#define INTERNING_SET_NAME interned_threads_set
#define INTERNING_SET_ELEMENT_TY VALUE
#define INTERNING_SET_ARRAY_TY miteruby_interned_threads_array_t
#define INTERNING_SET_ID_TY miteruby_thread_id_t
#define INTERNING_SET_ID_FROM_INDEX(index) ((miteruby_thread_id_t) {.value = (uint16_t) (index)})
#define INTERNING_SET_ID_TO_INDEX(id) ((id).value)
#define INTERNING_SET_HASH_FN thread_hash
#define INTERNING_SET_CMPR_FN thread_equal
#define INTERNING_SET_INDEX_MAX_SIZE INTERNED_THREADS_INDEX_MAX_SIZE
#define INTERNING_SET_INDEX_ALLOC_NAME "interned_threads.index"
#include "interning_set.h"

#define INTERNED_EVENTS_QUEUE_MAX_SIZE MiB_AS_BYTES(16)
_Static_assert(INTERNED_EVENTS_QUEUE_MAX_SIZE <= UINT32_MAX, "Stack offsets must fit in uint32_t");

// Everything but raw_events_queue is guarded by `mutex` and describes the current batch: what was consumed since the
// last handoff to the serializer, which takes over the batch storage and leaves fresh, empty storage behind.
typedef struct {
  // Filled by the SIGPROF handler and drained by the consume loop; has its own synchronization. Lives as long as the
  // process, and protects the references in its events from GC until the consumer reads past them.
  miteruby_raw_events_queue_t *raw_events_queue;
  // Threads of the batch's samples, marked and pinned by consumer_mark; deduped samples store these IDs.
  interned_threads_set interned_threads;
  // <cme, iseq> pairs of the batch's stacks, marked and pinned by consumer_mark; IDs are referenced by interned_locations.
  interned_functions_set interned_functions;
  // (function ID, bytecode position) pairs; deduped stacks in interned_events_queue store these IDs, delta-encoded.
  interned_locations_set interned_locations;

  // Ruby exceptions during reset or handoff can re-enter marking and memory accounting, so this must be recursive.
  pthread_mutex_t mutex;

  // Allocated by miteruby_consumer_reset, so NULL until the profiler first starts; moved to the serializer on handoff.
  miteruby_interned_events_queue_t *interned_events_queue;

  // The queue a consume loop is reading, or NULL when none is running.
  miteruby_raw_events_queue_t *consuming_queue;
  // Position in consuming_queue right after the last event the loop interned.
  uint32_t consumed_position;
  // Set while miteruby_consumer_drain waits on `consumed`, which is signaled when consumed_position advances or the loop stops.
  bool drain_waiting;
  pthread_cond_t consumed;
} miteruby_consumer_state_t;

static miteruby_consumer_state_t consumer_state = {
  #ifdef __APPLE__
    .mutex = PTHREAD_RECURSIVE_MUTEX_INITIALIZER,
  #else
    .mutex = PTHREAD_RECURSIVE_MUTEX_INITIALIZER_NP,
  #endif
  .consumed = PTHREAD_COND_INITIALIZER,
};

typedef struct {
  miteruby_raw_events_queue_t *raw_events_queue;
  atomic_bool interrupted;
} consumer_consume_loop_args;

typedef enum {
  MITERUBY_CONSUMER_OK = 0,
  MITERUBY_CONSUMER_INTERRUPTED,
  MITERUBY_CONSUMER_END_OF_STREAM,
  MITERUBY_CONSUMER_RAW_EVENTS_QUEUE_INTERNAL_ERROR,
  MITERUBY_CONSUMER_DEDUP_STORAGE_FULL,
  MITERUBY_CONSUMER_INTERNED_EVENTS_QUEUE_FULL,
  MITERUBY_CONSUMER_INTERNED_THREADS_FULL,
  MITERUBY_CONSUMER_INTERNED_FUNCTIONS_FULL,
  MITERUBY_CONSUMER_INTERNED_LOCATIONS_FULL,
  MITERUBY_CONSUMER_INVALID_FUNCTION,
} miteruby_consumer_exit_reason_t;

typedef struct {
  VALUE serializer;
  // Each is empty once its new owner has it; otherwise the handoff's ensure frees it.
  miteruby_batch_storage_t fresh; // Installed in the consumer
  miteruby_batch_storage_t taken; // Taken by the serializer
} batch_handoff_args;

static VALUE consume_loop_body(VALUE args);
static VALUE consume_loop_ensure(VALUE args);
static void *consume_without_gvl(void *args);
static miteruby_consumer_exit_reason_t consume_without_gvl_internal(consumer_consume_loop_args *args);
static void consume_unblock(void *args);
static VALUE handoff_batch_locked(VALUE args);
static VALUE handoff_batch_ensure(VALUE args);
static void reset_serialization_metadata(void);
static const char *batch_storage_alloc(miteruby_batch_storage_t *storage);
static void batch_storage_free(miteruby_batch_storage_t *storage);
static miteruby_batch_storage_t take_batch_storage(void);
static void install_batch_storage(miteruby_batch_storage_t *storage);
static miteruby_consumer_exit_reason_t intern_event(const miteruby_event_header_t *input_header);

static uint64_t function_hash(miteruby_function_t function) {
  return vt_wyhash(&function, sizeof(miteruby_function_t));
}

static bool function_equal(miteruby_function_t left, miteruby_function_t right) {
  return left.cme == right.cme && left.iseq == right.iseq;
}

static uint64_t location_hash(miteruby_location_t location) {
  return vt_hash_integer(((uint32_t) location.function_id.value << 16) | location.bytecode_pos.value);
}

static bool location_equal(miteruby_location_t left, miteruby_location_t right) {
  return left.function_id.value == right.function_id.value && left.bytecode_pos.value == right.bytecode_pos.value;
}

static uint64_t thread_hash(VALUE thread) {
  return vt_hash_integer(thread);
}

static bool thread_equal(VALUE left, VALUE right) {
  return left == right;
}

#define INTERNED_EVENTS_QUEUE_ALLOC_SIZE (offsetof(miteruby_interned_events_queue_t, data) + INTERNED_EVENTS_QUEUE_MAX_SIZE)

static miteruby_interned_events_queue_t *interned_events_queue_alloc(void) {
  miteruby_interned_events_queue_t *queue = miteruby_allocator_alloc(INTERNED_EVENTS_QUEUE_ALLOC_SIZE, "interned_events_queue");
  if (queue == NULL) return NULL;
  queue->pos = 0;
  queue->capacity = INTERNED_EVENTS_QUEUE_MAX_SIZE;
  return queue;
}

static void mutex_lock(pthread_mutex_t *mutex) {
  if (pthread_mutex_lock(mutex) != 0) rb_bug("Failed to lock miteruby consumer mutex");
}

static void mutex_unlock(pthread_mutex_t *mutex) {
  if (pthread_mutex_unlock(mutex) != 0) rb_bug("Failed to unlock miteruby consumer mutex");
}

static void consumer_mark(void *data) {
  miteruby_consumer_state_t *state = data;

  // We need to block the background consumer thread from consuming events so we have a consistent view...
  mutex_lock(&consumer_state.mutex);

  // ...and `miteruby_raw_events_queue_mark` marks while blocking production of any new events.
  //
  // (Holding the consumer mutex while blocking production is safe: publishers never acquire it, and queue marking
  // masks SIGPROF before taking the producer lock.)
  miteruby_raw_events_queue_mark(state->raw_events_queue);

  // Mark with pinning functions, not rb_gc_mark_movable: references held elsewhere are neither marked nor updated
  // there, so these objects must stay pinned at their current addresses.
  //
  // Like for interned_functions below, only entries[0..count) are owned by the set, see interning_set.h.
  miteruby_mark_threads(&state->interned_threads.array);

  // Mark the interned_functions array
  //
  // Note: Because `interned_functions` holds pairs of <cme, iseq>, we could be marking the same cme or iseq
  // more than once if it shows up in more than one pair. This is a bit of a classic space/time trade-off: we could
  // introduce another set just for marking, which would be less work at GC time but more memory for us to keep.
  // Something to keep in mind if Ruby's GC marking shows up as a hotspot?
  //
  // Note 2: While it would be tempting to consider marking only the cme when we know the iseq is the one the cme
  // points to, remember that we're marking **and pinning** so we really need to tell Ruby here to mark && pin both to
  // make sure Ruby doesn't move the iseq.
  //
  // Note 3: Only entries[0..count) are owned by the set, see interning_set.h.
  const miteruby_interned_functions_array_t *array = &state->interned_functions.array;
  miteruby_mark_functions(array->entries, array->count);

  mutex_unlock(&consumer_state.mutex);
}

static size_t consumer_size(const void *data) {
  const miteruby_consumer_state_t *state = data;

  mutex_lock(&consumer_state.mutex);

  size_t size = sizeof(miteruby_consumer_state_t) + sizeof(miteruby_raw_events_queue_t) +
    miteruby_allocator_alloc_size(state->interned_events_queue) +
    miteruby_allocator_alloc_size(state->interned_threads.index.buckets) +
    miteruby_allocator_alloc_size(state->interned_threads.array.entries) +
    miteruby_allocator_alloc_size(state->interned_functions.index.buckets) +
    miteruby_allocator_alloc_size(state->interned_functions.array.entries) +
    miteruby_allocator_alloc_size(state->interned_locations.index.buckets) +
    miteruby_allocator_alloc_size(state->interned_locations.array.entries) +
    miteruby_stack_dedup_size();

  mutex_unlock(&consumer_state.mutex);

  return size;
}

static const rb_data_type_t consumer_typed_data = {
  .wrap_struct_name = "Datadog::Profiling::Miteruby::Consumer",
  .function = {
    .dmark = consumer_mark,
    .dfree = NULL, // TODO: The state has static storage and its wrapper is permanently rooted.
    .dsize = consumer_size,
  },
};

void miteruby_consumer_stats(VALUE stats_as_hash) {
  mutex_lock(&consumer_state.mutex);
  size_t allocator_currently_allocated_bytes_stat = miteruby_allocator_currently_allocated_bytes_stat();
  size_t interned_events_used_size = consumer_state.interned_events_queue != NULL ? consumer_state.interned_events_queue->pos : 0;
  size_t interned_threads_entries = consumer_state.interned_threads.array.count;
  size_t interned_functions_entries = consumer_state.interned_functions.array.count;
  size_t interned_locations_entries = consumer_state.interned_locations.array.count;
  miteruby_stack_dedup_stats_t stack_dedup = miteruby_stack_dedup_stats();
  mutex_unlock(&consumer_state.mutex);

  VALUE arguments[] = {
    ID2SYM(rb_intern("miteruby_allocator_currently_allocated_bytes_stat")), SIZET2NUM(allocator_currently_allocated_bytes_stat),
    ID2SYM(rb_intern("miteruby_interned_events_queue_used_size_bytes")), SIZET2NUM(interned_events_used_size),
    ID2SYM(rb_intern("miteruby_interned_threads_entries")), SIZET2NUM(interned_threads_entries),
    ID2SYM(rb_intern("miteruby_interned_functions_entries")), SIZET2NUM(interned_functions_entries),
    ID2SYM(rb_intern("miteruby_interned_locations_entries")), SIZET2NUM(interned_locations_entries),
    ID2SYM(rb_intern("miteruby_unique_stacks_map_entries")), SIZET2NUM(stack_dedup.map_entries),
  };
  rb_hash_bulk_insert(VALUE_COUNT(arguments), arguments, stats_as_hash);
}

miteruby_raw_events_queue_t *miteruby_consumer_init(void) {
  miteruby_raw_events_queue_t *raw_events_queue = miteruby_allocator_alloc(sizeof(miteruby_raw_events_queue_t), "raw_events_queue");
  if (raw_events_queue == NULL) raise_syserr(errno, "Failed to allocate miteruby raw events queue");
  if (miteruby_raw_events_queue_init(raw_events_queue) != 0) {
    int error = errno;
    miteruby_allocator_free(raw_events_queue);
    raise_syserr(error, "Failed to initialize miteruby raw events queue");
  }

  consumer_state.raw_events_queue = raw_events_queue;
  interned_threads_set_init(&consumer_state.interned_threads);
  interned_functions_set_init(&consumer_state.interned_functions);
  interned_locations_set_init(&consumer_state.interned_locations);

  miteruby_stack_dedup_init();

  VALUE wrapper = TypedData_Wrap_Struct(rb_cObject, &consumer_typed_data, &consumer_state);

  // TODO: Let all this actually be garbage collected if it's not needed, now it's pinned forever
  rb_gc_register_mark_object(wrapper);

  return raw_events_queue;
}

void miteruby_consumer_reset(void) {
  miteruby_batch_storage_t fresh;
  const char *failed = batch_storage_alloc(&fresh);
  if (failed != NULL) rb_raise(rb_eRuntimeError, "Failed to allocate miteruby.%s", failed);

  mutex_lock(&consumer_state.mutex);
  miteruby_stack_dedup_reset();
  miteruby_batch_storage_t old = take_batch_storage();
  install_batch_storage(&fresh);
  reset_serialization_metadata();
  mutex_unlock(&consumer_state.mutex);

  batch_storage_free(&old);
}

// Allocates all of a batch's buffers, or none: returns the name of the allocation that failed, or NULL.
static const char *batch_storage_alloc(miteruby_batch_storage_t *storage) {
  *storage = (miteruby_batch_storage_t) {
    .events_queue = interned_events_queue_alloc(),
    .functions = {
      .entries = miteruby_allocator_alloc(INTERNED_FUNCTIONS_ARRAY_CAPACITY * sizeof(miteruby_function_t), "interned_functions.array"),
      .capacity = INTERNED_FUNCTIONS_ARRAY_CAPACITY,
    },
    .locations = {
      .entries = miteruby_allocator_alloc(INTERNED_LOCATIONS_ARRAY_CAPACITY * sizeof(miteruby_location_t), "interned_locations.array"),
      .capacity = INTERNED_LOCATIONS_ARRAY_CAPACITY,
    },
    .threads = {
      .entries = miteruby_allocator_alloc(INTERNED_THREADS_ARRAY_CAPACITY * sizeof(VALUE), "interned_threads.array"),
      .capacity = INTERNED_THREADS_ARRAY_CAPACITY,
    },
  };

  const char *failed =
    storage->events_queue == NULL ? "interned_events_queue" :
    storage->functions.entries == NULL ? "interned_functions.array" :
    storage->locations.entries == NULL ? "interned_locations.array" :
    storage->threads.entries == NULL ? "interned_threads.array" :
    NULL;
  if (failed != NULL) batch_storage_free(storage);
  return failed;
}

static void batch_storage_free(miteruby_batch_storage_t *storage) {
  miteruby_allocator_free(storage->events_queue);
  miteruby_allocator_free(storage->functions.entries);
  miteruby_allocator_free(storage->locations.entries);
  miteruby_allocator_free(storage->threads.entries);
  *storage = (miteruby_batch_storage_t) {0};
}

// Requires the consumer mutex.
static miteruby_batch_storage_t take_batch_storage(void) {
  miteruby_batch_storage_t storage = {
    .events_queue = consumer_state.interned_events_queue,
    .functions = consumer_state.interned_functions.array,
    .locations = consumer_state.interned_locations.array,
    .threads = consumer_state.interned_threads.array,
  };
  consumer_state.interned_events_queue = NULL;
  consumer_state.interned_functions.array = (miteruby_interned_functions_array_t) {0};
  consumer_state.interned_locations.array = (miteruby_interned_locations_array_t) {0};
  consumer_state.interned_threads.array = (miteruby_interned_threads_array_t) {0};
  return storage;
}

// Requires the consumer mutex, and that the consumer doesn't own any buffers (taken or handed off).
// The interning sets' indexes still need clearing afterwards.
static void install_batch_storage(miteruby_batch_storage_t *storage) {
  consumer_state.interned_events_queue = storage->events_queue;
  consumer_state.interned_functions.array = storage->functions;
  consumer_state.interned_locations.array = storage->locations;
  consumer_state.interned_threads.array = storage->threads;
  *storage = (miteruby_batch_storage_t) {0};
}

void miteruby_consumer_consume_loop(miteruby_raw_events_queue_t *raw_events_queue) {
  consumer_consume_loop_args args = {
    .raw_events_queue = raw_events_queue,
  };
  atomic_init(&args.interrupted, false);
  rb_ensure(consume_loop_body, (VALUE) &args, consume_loop_ensure, Qnil);
}

static VALUE consume_loop_body(VALUE args_ptr) {
  consumer_consume_loop_args *args = (consumer_consume_loop_args *) args_ptr;

  void *result = rb_thread_call_without_gvl(consume_without_gvl, args, consume_unblock, args);
  miteruby_consumer_exit_reason_t reason = (miteruby_consumer_exit_reason_t) (uintptr_t) result;

  // TODO: Maybe in the future we want to more gracefully recover, e.g. maybe clear all the state and start accumulating again?
  if (reason == MITERUBY_CONSUMER_RAW_EVENTS_QUEUE_INTERNAL_ERROR) rb_raise(rb_eRuntimeError, "Miteruby raw events queue internal error");
  if (reason == MITERUBY_CONSUMER_DEDUP_STORAGE_FULL) rb_raise(rb_eRuntimeError, "Miteruby stack dedup storage is full");
  if (reason == MITERUBY_CONSUMER_INTERNED_EVENTS_QUEUE_FULL) rb_raise(rb_eRuntimeError, "Miteruby interned events queue is full");
  if (reason == MITERUBY_CONSUMER_INTERNED_THREADS_FULL) rb_raise(rb_eRuntimeError, "Miteruby interned_threads set is full");
  if (reason == MITERUBY_CONSUMER_INTERNED_FUNCTIONS_FULL) rb_raise(rb_eRuntimeError, "Miteruby interned_functions storage is full");
  if (reason == MITERUBY_CONSUMER_INTERNED_LOCATIONS_FULL) rb_raise(rb_eRuntimeError, "Miteruby interned_locations storage is full");

  if (reason == MITERUBY_CONSUMER_INVALID_FUNCTION) rb_raise(rb_eRuntimeError, "Miteruby invalid function: both CME and ISEQ are NULL");

  return Qnil;
}

static void consume_unblock(void *args_ptr) {
  consumer_consume_loop_args *args = args_ptr;
  atomic_store(&args->interrupted, true);
  miteruby_raw_events_queue_wake_consumer(args->raw_events_queue);
}

static void *consume_without_gvl(void *args_ptr) {
  consumer_consume_loop_args *args = args_ptr;
  mutex_lock(&consumer_state.mutex);
  consumer_state.consuming_queue = args->raw_events_queue;
  consumer_state.consumed_position = args->raw_events_queue->next_read_position;
  mutex_unlock(&consumer_state.mutex);

  miteruby_consumer_exit_reason_t reason = consume_without_gvl_internal(args);

  mutex_lock(&consumer_state.mutex);
  consumer_state.consuming_queue = NULL;
  pthread_cond_broadcast(&consumer_state.consumed);
  mutex_unlock(&consumer_state.mutex);
  return (void *) (uintptr_t) reason;
}

static miteruby_consumer_exit_reason_t consume_without_gvl_internal(consumer_consume_loop_args *args) {
  // TODO: We toggle this here directly as existing helper assumes GVL
  if (pthread_sigmask(SIG_BLOCK, sigprof_signal_mask, NULL) != 0) rb_bug("Failed to block SIGPROF in miteruby consumer");

  for (;;) {
    miteruby_raw_events_queue_record_t record = miteruby_raw_events_queue_read(args->raw_events_queue, &args->interrupted);

    if (record.internal_error) return MITERUBY_CONSUMER_RAW_EVENTS_QUEUE_INTERNAL_ERROR;
    if (record.interrupted) return MITERUBY_CONSUMER_INTERRUPTED;
    if (record.end_of_stream) return MITERUBY_CONSUMER_END_OF_STREAM;
    // TODO: Report sample loss from record.rejected_count; the queue supplies no timestamp for rejected writes.
    if (record.data == NULL) continue;

    // The borrowed event stays in queue marking until the next read, after this transfer completes.
    mutex_lock(&consumer_state.mutex);
    miteruby_consumer_exit_reason_t reason = intern_event((const miteruby_event_header_t *)record.data);
    consumer_state.consumed_position = args->raw_events_queue->next_read_position;
    if (consumer_state.drain_waiting) pthread_cond_broadcast(&consumer_state.consumed);
    mutex_unlock(&consumer_state.mutex);

    if (reason != MITERUBY_CONSUMER_OK) return reason;
  }
}

MITERUBY_INTERNAL bool miteruby_consumer_intern_event_now(const miteruby_event_header_t *event) {
  mutex_lock(&consumer_state.mutex);
  bool interned = consumer_state.interned_events_queue != NULL && intern_event(event) == MITERUBY_CONSUMER_OK;
  mutex_unlock(&consumer_state.mutex);
  return interned;
}

static VALUE consume_loop_ensure(DDTRACE_UNUSED VALUE unused) {
  unblock_sigprof_signal_handler_from_running_in_current_thread();
  return Qnil;
}

typedef struct {
  bool interrupted;
} drain_args;

static void *drain_without_gvl(void *args_ptr) {
  drain_args *args = args_ptr;
  struct timespec deadline;
  if (clock_gettime(CLOCK_REALTIME, &deadline) != 0) return NULL;
  deadline.tv_sec += 1;

  mutex_lock(&consumer_state.mutex);
  miteruby_raw_events_queue_t *queue = consumer_state.consuming_queue;
  if (queue != NULL) {
    uint32_t target = miteruby_raw_events_queue_write_position(queue);
    consumer_state.drain_waiting = true;
    miteruby_raw_events_queue_wake_consumer(queue);
    // Positions wrap around, so compare their distance rather than the positions themselves.
    while (
      !args->interrupted && consumer_state.consuming_queue == queue && (int32_t) (target - consumer_state.consumed_position) > 0 &&
      pthread_cond_timedwait(&consumer_state.consumed, &consumer_state.mutex, &deadline) != ETIMEDOUT
    ) {}
    consumer_state.drain_waiting = false;
  }
  mutex_unlock(&consumer_state.mutex);
  return NULL;
}

static void drain_unblock(void *args_ptr) {
  drain_args *args = args_ptr;
  mutex_lock(&consumer_state.mutex);
  args->interrupted = true;
  pthread_cond_broadcast(&consumer_state.consumed);
  mutex_unlock(&consumer_state.mutex);
}

void miteruby_consumer_drain(void) {
  drain_args args = {.interrupted = false};
  rb_thread_call_without_gvl(drain_without_gvl, &args, drain_unblock, &args);
}

void miteruby_consumer_prepare_serialize(VALUE serializer_instance) {
  batch_handoff_args args = {.serializer = serializer_instance};
  // Allocating before taking the batch means a failure here keeps it for the next attempt.
  const char *failed = batch_storage_alloc(&args.fresh);
  if (failed != NULL) rb_raise(rb_eRuntimeError, "Failed to allocate miteruby.%s", failed);

  mutex_lock(&consumer_state.mutex);
  rb_ensure(handoff_batch_locked, (VALUE) &args, handoff_batch_ensure, (VALUE) &args);

  auto reason = serializer_step2_serialize_with_gvl_no_consumer_lock(serializer_instance);
  miteruby_serializer_raise_if_failed(reason);

  reason = serializer_step3_serialize_no_gvl_no_consumer_lock(serializer_instance);
  miteruby_serializer_raise_if_failed(reason);

  RB_GC_GUARD(serializer_instance);
}

static VALUE handoff_batch_locked(VALUE args_pointer) {
  batch_handoff_args *args = (batch_handoff_args *) args_pointer;

  // Reset all of these: they're only used for quick lookups during consumption. The data itself lives in the queue
  // and arrays we're handing off to the serializer below.
  //
  // This does mean that any failure from here on, during handoff or serialization, discards this batch. That's OK because we don't
  // expect failures during serialization, and we can't recover the failed batch. The consumer can still collect a new
  // batch after the handoff; a serialization failure won't discard those new samples.
  miteruby_stack_dedup_reset();
  miteruby_serializer_check_available(args->serializer);

  args->taken = take_batch_storage();
  install_batch_storage(&args->fresh);

  // Until step 1 succeeds, nothing marks the taken batch's references, so nothing in between may allocate Ruby objects.
  auto reason = serializer_step1_serialize_with_gvl_with_consumer_lock(args->serializer, &args->taken);
  miteruby_serializer_raise_if_failed(reason);

  return Qnil;
}

static VALUE handoff_batch_ensure(VALUE args_pointer) {
  batch_handoff_args *args = (batch_handoff_args *) args_pointer;
  reset_serialization_metadata();
  mutex_unlock(&consumer_state.mutex);
  batch_storage_free(&args->fresh);
  batch_storage_free(&args->taken); // On failure, this discards the batch
  return Qnil;
}

static void reset_serialization_metadata(void) {
  // After a successful handoff this is the new, empty queue; after a failed one, this discards the batch.
  if (consumer_state.interned_events_queue != NULL) consumer_state.interned_events_queue->pos = 0;
  interned_threads_set_clear(&consumer_state.interned_threads);
  interned_functions_set_clear(&consumer_state.interned_functions);
  interned_locations_set_clear(&consumer_state.interned_locations);
}

static miteruby_consumer_exit_reason_t retain_thread(VALUE thread, miteruby_thread_id_t *id) {
  if (interned_threads_set_intern(&consumer_state.interned_threads, thread, id) == MITERUBY_INTERNING_SET_FULL) {
    return MITERUBY_CONSUMER_INTERNED_THREADS_FULL;
  }
  return MITERUBY_CONSUMER_OK;
}

static miteruby_consumer_exit_reason_t retain_function(miteruby_function_t function, miteruby_function_id_t *id, bool *known_function) {
  if (function.cme == NULL && function.iseq == NULL) return MITERUBY_CONSUMER_INVALID_FUNCTION;

  miteruby_interning_set_result_t result = interned_functions_set_intern(&consumer_state.interned_functions, function, id);
  if (result == MITERUBY_INTERNING_SET_FULL) return MITERUBY_CONSUMER_INTERNED_FUNCTIONS_FULL;
  *known_function = result == MITERUBY_INTERNING_SET_EXISTING;
  return MITERUBY_CONSUMER_OK;
}

static miteruby_consumer_exit_reason_t insert_location(miteruby_location_t location, miteruby_location_id_t *id) {
  if (interned_locations_set_intern(&consumer_state.interned_locations, location, id) == MITERUBY_INTERNING_SET_FULL) {
    return MITERUBY_CONSUMER_INTERNED_LOCATIONS_FULL;
  }
  return MITERUBY_CONSUMER_OK;
}

static miteruby_consumer_exit_reason_t intern_location(miteruby_location_t location, bool known_function, miteruby_location_id_t *id) {
  if (known_function && interned_locations_set_find(&consumer_state.interned_locations, location, id)) return MITERUBY_CONSUMER_OK;
  // Keeping insertion separate makes the common lookup path small enough to inline.
  // A new function can skip that lookup because its ID is part of every location key.
  return insert_location(location, id);
}

static miteruby_consumer_exit_reason_t intern_gc_event(const miteruby_gc_event_t *event) {
  miteruby_interned_events_queue_t *queue = consumer_state.interned_events_queue;
  if (sizeof(miteruby_gc_step_t) > queue->capacity - queue->pos) return MITERUBY_CONSUMER_INTERNED_EVENTS_QUEUE_FULL;
  miteruby_thread_id_t thread_id;
  miteruby_consumer_exit_reason_t reason = retain_thread(event->header.thread.value, &thread_id);
  if (reason != MITERUBY_CONSUMER_OK) return reason;

  cpu_time_t cpu_start = event->start_cpu_time;
  cpu_time_t cpu_end = event->header.cpu_time;
  monotonic_time_t wall_start = event->start_wall_time;
  monotonic_time_t wall_end = event->header.timestamp;
  miteruby_gc_step_t step = {
    .header = {.kind = MITERUBY_KIND_GC_STEP, .size_bytes = sizeof(step), .timestamp = event->header.timestamp},
    .thread_id = thread_id,
    .wall_duration = wall_start >= 0 && wall_end > wall_start ? wall_end - wall_start : 0,
    .cpu_duration = cpu_start >= 0 && cpu_end > cpu_start ? cpu_end - cpu_start : 0,
    .metadata = event->metadata,
  };
  memcpy(queue->data + queue->pos, &step, sizeof(step));
  queue->pos += sizeof(step);
  return MITERUBY_CONSUMER_OK;
}

static miteruby_consumer_exit_reason_t intern_event(const miteruby_event_header_t *input_header) {
  if (input_header->kind == MITERUBY_KIND_GC_STEP) {
    return intern_gc_event((const miteruby_gc_event_t *)input_header);
  }

  const miteruby_function_t *frames = miteruby_event_frames(input_header);

  miteruby_stack_hash_t stack_hash = miteruby_stack_hash_frames(frames, input_header->frame_count);
  miteruby_stack_dedup_result_t result = miteruby_stack_dedup_get_or_reserve(
    input_header->kind, input_header->frame_count, stack_hash, consumer_state.interned_events_queue
  );
  if (result.error_storage_full) return MITERUBY_CONSUMER_INTERNED_EVENTS_QUEUE_FULL;
  bool new_stack = result.ok.reserved;

  // Retain references before the next queue read releases the record's GC protection.
  miteruby_thread_id_t thread_id;
  miteruby_consumer_exit_reason_t thread_reason = retain_thread(input_header->thread.value, &thread_id);
  if (thread_reason != MITERUBY_CONSUMER_OK) return thread_reason;

  if (new_stack) {
    miteruby_stack_t stack = result.ok.stack;
    uint8_t *cursor = stack.ids;
    uint20_t previous_value = {0};
    const miteruby_bytecode_pos_t *bytecode_positions = (const miteruby_bytecode_pos_t *)&frames[input_header->frame_count];
    for (uint16_t i = 0; i < input_header->frame_count; i++) {
      miteruby_function_id_t function_id;
      bool known_function;
      miteruby_consumer_exit_reason_t reason = retain_function(frames[i], &function_id, &known_function);
      if (reason != MITERUBY_CONSUMER_OK) return reason;
      miteruby_location_id_t location_id;
      reason = intern_location(
        (miteruby_location_t) {.function_id = function_id, .bytecode_pos = bytecode_positions[i]}, known_function, &location_id
      );
      if (reason != MITERUBY_CONSUMER_OK) return reason;
      // As we turn the (function_id, bytecode_pos), into an id, we write those ids into the deduped stack storage
      if (!miteruby_compressed_deltas_write(previous_value, location_id.value, &cursor, stack.end)) return MITERUBY_CONSUMER_DEDUP_STORAGE_FULL;
      previous_value = location_id.value;
    }
    if (!miteruby_stack_dedup_commit(consumer_state.interned_events_queue, result.ok.stack_offset, stack_hash, cursor)) return MITERUBY_CONSUMER_DEDUP_STORAGE_FULL;
  }

  miteruby_interned_events_queue_t *queue = consumer_state.interned_events_queue;
  miteruby_event_deduped_sample_t *deduped = miteruby_deduped_event_at(queue, queue->pos);
  uint16_t size_bytes = deduped->header.size_bytes;

  deduped->header = (miteruby_interned_event_header_t) {
    .size_bytes = size_bytes,
    .frame_count = input_header->frame_count,
    .stack_truncated = input_header->stack_truncated,
    .kind = input_header->kind,
    .timestamp = input_header->timestamp,
    .cpu_time = input_header->cpu_time,
  };
  deduped->thread_id = thread_id;
  deduped->stack_offset = result.ok.stack_offset;
  if (input_header->kind == MITERUBY_KIND_GVL_PERIOD) {
    const miteruby_event_gvl_period_t *event = (const miteruby_event_gvl_period_t *)input_header;
    ((miteruby_event_deduped_gvl_period_t *)deduped)->period = event->period;
  }
  queue->pos += size_bytes;

  return MITERUBY_CONSUMER_OK;
}
